"""Read-only checkpoint artifact and handoff replay verification for Core."""

import json
import sys
from pathlib import Path

from files import VERSION, digest, read, regular, safe, verify
from published_files import MAX_BYTES, MAX_FILES, common
from store import resolve


def _workflow_references(value, *, application_json=False):
    if isinstance(value, list):
        for child in value:
            yield from _workflow_references(child, application_json=application_json)
    elif isinstance(value, dict):
        if value.get("version") == VERSION or value.get("type") in {
            "artifact_ref",
            "block_artifact_bundle",
        }:
            yield value
            return
        if not application_json and (
            set(value) == {"path", "sha256"}
            or (
                isinstance(value.get("kind"), str)
                and isinstance(value.get("path"), str)
            )
        ):
            raise ValueError("unsupported checkpoint artifact reference")
        for child in value.values():
            yield from _workflow_references(child, application_json=application_json)


def verify_workflow(workflow, run_roots, physical_run):
    checked = set()
    total = 0

    def handoff(ref):
        run = ref["producer"]["run_id"]
        if run not in run_roots:
            raise ValueError("cross-run artifact reference")
        return resolve(run_roots[run] / ".handoff", ref)

    def walk(value, transport, *, application_json=False):
        nonlocal total
        for ref in _workflow_references(value, application_json=application_json):
            if ref.get("type") == "block_artifact_bundle":
                if (
                    ref.get("version") != "mn.block_handoff/v1"
                    or not isinstance(ref.get("files"), list)
                    or len(ref["files"]) > MAX_FILES
                ):
                    raise ValueError("invalid block handoff")
                files = dict(transport)
                for item in ref["files"]:
                    committed, artifact = item["committed"], item["artifact"]
                    key = common(committed)
                    if any(
                        committed[k] != artifact[k] for k in ("sha256", "size_bytes")
                    ):
                        raise ValueError("transported artifact identity differs")
                    files[key] = handoff(artifact)
                walk([item["committed"] for item in ref["files"]], files)
                walk(
                    [ref.get("value"), ref.get("inherited")],
                    files,
                    application_json=True,
                )
                continue
            if ref.get("version") == VERSION:
                identity = digest(ref)
                if identity not in checked:
                    handoff(ref)
                    checked.add(identity)
                continue
            key = common(ref)
            path = transport.get(key)
            identity = (key, str(path) if path else physical_run)
            if identity in checked:
                continue
            total += ref["size_bytes"]
            if len(checked) >= MAX_FILES or total > MAX_BYTES:
                raise ValueError("checkpoint artifact quota exceeded")
            if path is None:
                path = verify(run_roots[physical_run], ref)
            checked.add(identity)
            if ref["version"] == "mn.committed_json/v1":
                walk(read(path), transport, application_json=True)

    walk(workflow, {})


def inspect(request):
    trusted = Path(request["trusted_root"]).absolute()
    submission = Path(request["submission_path"]).absolute()
    if (
        not submission.is_relative_to(trusted)
        or submission.parent.name != "submissions"
    ):
        raise ValueError("invalid retained submission path")

    def confined(path):
        path = path.absolute()
        if not path.is_relative_to(trusted):
            raise ValueError("artifact escapes retained storage")
        for part in [path, *path.parents]:
            if part == trusted:
                break
            if part.is_symlink():
                raise ValueError("unsupported retained storage symlink")
        return path

    confined(submission)
    run_roots = {
        run: submission / "outputs" / "runs" / run for run in request["run_ids"]
    }
    if any(
        not isinstance(run, str) or safe(run) != run or "/" in run for run in run_roots
    ):
        raise ValueError("invalid retained run identity")
    for root in run_roots.values():
        confined(root / ".handoff")
    inventory = request.get("artifacts", {}).get("inventory", [])
    for entry in inventory:
        verify(confined(run_roots[entry["run_id"]]), entry)
    captured = {(entry["run_id"], entry["path"]): entry for entry in inventory}

    verify_workflow(request["workflow"], run_roots, request["workflow_run_id"])

    safe_steps = []
    for step in request["handoff_steps"]:
        root = run_roots[request["workflow_run_id"]] / ".handoff"
        folder = (
            root
            / "transactions"
            / digest({"run_id": request["workflow_run_id"], "step_instance": step})
        )
        state_path = folder / "state.json"
        if not state_path.exists():
            continue
        state = read(regular(confined(folder), "state.json"))
        if (
            state["producer"]["run_id"] != request["workflow_run_id"]
            or state["producer"]["step_instance"] != step
        ):
            raise ValueError("handoff producer identity mismatch")
        if not state["request_hash"].startswith("mn.logical_request/v1:"):
            raise ValueError("handoff logical replay contract is unsupported")
        if state["phase"] == "prepared":
            safe_steps.append(step)
        else:
            receipt_path = confined(
                root / "commits" / safe(state["commit_id"]) / "receipt.json"
            )
            if receipt_path.exists():
                receipt = read(regular(receipt_path.parent, "receipt.json"))
                if (
                    receipt["producer"] != state["producer"]
                    or receipt["request_hash"] != state["request_hash"]
                ):
                    raise ValueError("handoff receipt identity mismatch")
                if receipt["execution"]["exit_code"] == 0:
                    for ref in receipt["references"]:
                        resolve(root, ref)
                    safe_steps.append(step)
    return {"safe_handoff_steps": safe_steps, "inventory": list(captured.values())}


if __name__ == "__main__":
    try:
        print(json.dumps({"ok": inspect(json.loads(Path(sys.argv[1]).read_text()))}))
    except Exception:
        # Do not expose source paths or file contents through retry diagnostics.
        print(
            json.dumps(
                {
                    "error": "Checkpoint artifacts or replay receipts are missing or invalid."
                }
            )
        )
        sys.exit(1)
