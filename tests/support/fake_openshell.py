#!/usr/bin/env python3
"""An OpenShell client that keeps sandboxes in a directory and runs their commands here.

`state` next to this file has a record of each call, the phase of each sandbox,
the files of `/mn/job`, and an optional `fail` record of `{operation: message}`.
"""

import json
import os
import shutil
import sys
from pathlib import Path

state = Path(__file__).resolve().parent / "state"
workspace = state / "job"
workspace.mkdir(parents=True, exist_ok=True)
args = sys.argv[1:]
with (state / "calls").open("a") as calls:
    calls.write(json.dumps(args) + "\n")


def local(text):
    return text.replace("/mn/job", str(workspace))


def fail(message, code=1):
    print(message, file=sys.stderr)
    sys.exit(code)


if (state / "gateway-down").exists():
    fail("Error: connect error: transport error")
assert os.environ["OPENSHELL_GATEWAY"] == "runtime"
assert "OPENSHELL_GATEWAY_ENDPOINT" not in os.environ
assert sys.stdin.read() == ""

group, operation = args[:2]
failures = state / "fail"
if failures.exists() and operation in (planned := json.loads(failures.read_text())):
    fail(planned[operation], 7)
name = args[args.index("--name") + 1] if "--name" in args else args[2]
if operation == "upload":
    name = args[3]
phase = state / f"phase-{name}"
if group == "sandbox" and not phase.exists():
    fail("Error: sandbox not found")
if operation == "get":
    print(json.dumps({"name": name, "phase": phase.read_text()}))
elif operation in ("start", "stop"):
    phase.write_text({"start": "Ready", "stop": "Stopped"}[operation])
elif operation == "upload":
    source, parent = Path(args[4]), Path(local(args[5]))
    target = parent / source.name
    shutil.copytree(source, target)
    request = target / ".mn-command.json"
    assert request.stat().st_mode & 0o777 == 0o600
    shutil.copy(request, state / "request.json")
    request.write_text(local(request.read_text()))
elif operation == "exec":
    if phase.read_text() != "Ready":
        fail("Error: sandbox is not ready (phase: Stopped)")
    command = [local(item) for item in args[args.index("--") + 1 :]]
    os.execvp(command[0], command)
else:
    fail(f"unexpected call {args}", 90)
