"""Fail-closed verification of the artifacts that a checkpoint refers to."""

import hashlib
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "priv/artifacts"))
from files import VERSION, write  # noqa: E402
from retry_verify import inspect  # noqa: E402


@pytest.fixture
def admission(tmp_path):
    submission = tmp_path / "submissions" / "source"
    root = submission / "outputs" / "runs" / "run" / ".handoff"
    producer = {
        "job_id": "job",
        "run_id": "run",
        "step_instance": "work:node",
        "attempt": 1,
        "lease_epoch": 1,
    }
    value = {
        "trusted_root": str(tmp_path),
        "submission_path": str(submission),
        "run_ids": ["run"],
        "workflow_run_id": "run",
        "workflow": {},
        "mode": "verify",
    }
    return value, producer, root


@pytest.fixture
def committed_report(admission):
    _, producer, root = admission
    folder = root / "commits" / "receipt"
    path = folder / "outputs" / "report.json"
    path.parent.mkdir(parents=True)
    content = b"saved"
    path.write_bytes(content)
    ref = {
        "type": "artifact_ref",
        "version": VERSION,
        "producer": producer,
        "commit_id": "receipt",
        "kind": "report",
        "path": path.name,
        "sha256": hashlib.sha256(content).hexdigest(),
        "size_bytes": len(content),
    }
    write(
        folder / "receipt.json",
        {
            "version": VERSION,
            "producer": producer,
            "commit_id": "receipt",
            "execution": {"exit_code": 0},
            "references": [ref],
        },
    )
    return ref, path


def test_repeated_descriptors_are_verified_once_without_reusing_checks_across_calls(
    admission, committed_report, monkeypatch
):
    import retry_verify

    value, _, _ = admission
    ref, path = committed_report
    value.update(workflow={"repeated": [ref] * 2000})
    calls = []
    original = retry_verify.resolve

    def counted(*args):
        calls.append(args)
        return original(*args)

    monkeypatch.setattr(retry_verify, "resolve", counted)
    inspect(value)
    assert len(calls) == 1
    path.write_text("other")
    with pytest.raises(ValueError, match="checksum mismatch"):
        inspect(value)


def test_reference_deduplication_does_not_ignore_conflicting_hashes(
    admission, committed_report
):
    value, _, _ = admission
    ref, _ = committed_report
    value.update(workflow=[ref, {**ref, "sha256": "0" * 64}])
    with pytest.raises(ValueError, match="no matching commit receipt"):
        inspect(value)


@pytest.mark.parametrize(
    "ref",
    [
        {"kind": "report", "path": "report.json"},
        {"path": "report.json", "sha256": "0" * 64},
    ],
)
def test_unversioned_workflow_references_are_rejected(admission, ref):
    value, _, _ = admission
    value.update(workflow={"outputs": [ref]})
    with pytest.raises(ValueError, match="unsupported checkpoint artifact reference"):
        inspect(value)
