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


def test_transported_output_is_verified_against_its_receipt(
    admission, committed_report
):
    value, _, _ = admission
    artifact, path = committed_report
    committed = {
        "type": "artifact_ref",
        "version": "mn.committed_bytes/v1",
        "kind": "report",
        "path": "worker/report.txt",
        "sha256": artifact["sha256"],
        "size_bytes": artifact["size_bytes"],
    }
    value["workflow"] = {
        "type": "block_artifact_bundle",
        "version": "mn.block_handoff/v1",
        "files": [{"committed": committed, "artifact": artifact}],
        "value": {"reports": [committed]},
        "inherited": [{"path": "ordinary application data", "kind": "name"}],
    }
    assert inspect(value) == {"inventory": []}
    committed["size_bytes"] += 1
    with pytest.raises(ValueError, match="transported artifact identity differs"):
        inspect(value)
    committed["size_bytes"] -= 1
    path.write_bytes(b"other")
    with pytest.raises(ValueError, match="checksum mismatch"):
        inspect(value)


def test_nested_json_verification_distinguishes_application_data_from_references(
    admission,
):
    value, _, root = admission
    report = root.parent / "report"
    report.parent.mkdir(parents=True)
    report.write_bytes(b"saved")

    def ref(path, version):
        data = path.read_bytes()
        return {
            "version": version,
            "type": "artifact_ref",
            "kind": "report",
            "path": path.name,
            "size_bytes": len(data),
            "sha256": hashlib.sha256(data).hexdigest(),
        }

    index = report.with_name("index.json")
    nested = ref(report, "mn.committed_bytes/v1")
    write(index, [{"kind": "display", "path": "logical name"}, nested, nested])
    value["workflow"] = ref(index, "mn.committed_json/v1")
    value["artifacts"] = {"inventory": [dict(value["workflow"], run_id="run")] * 2}
    assert inspect(value)["inventory"] == [value["artifacts"]["inventory"][0]]
    report.write_bytes(b"x")
    with pytest.raises(ValueError, match="size mismatch"):
        inspect(value)


def test_input_identity_and_upstream_bytes_are_checked_transitively(
    admission, committed_report
):
    value, producer, root = admission
    artifact, _ = committed_report
    content = b'{"input":"one"}'
    sha = hashlib.sha256(content).hexdigest()
    source = dict(
        artifact,
        commit_id=f"input-{sha}",
        path=f"{sha}.json",
        sha256=sha,
        size_bytes=len(content),
        producer=producer,
    )
    path = root / "inputs" / source["path"]
    path.parent.mkdir()
    path.write_bytes(content)
    receipt = root / "commits/receipt/receipt.json"
    write(receipt, {"references": [artifact], "inputs": [source]})
    value["workflow"] = artifact
    assert inspect(value) == {"inventory": []}
    path.write_bytes(b'{"input":"two"}')
    with pytest.raises(ValueError, match="checksum mismatch"):
        inspect(value)
    write(
        receipt, {"references": [artifact], "inputs": [dict(source, path="other.json")]}
    )
    with pytest.raises(ValueError, match="invalid owner input identity"):
        inspect(value)


def test_foreign_producer_is_blocked_even_if_the_bytes_match(
    admission, committed_report
):
    value, producer, _ = admission
    artifact, _ = committed_report
    value["workflow"] = dict(artifact, producer=dict(producer, run_id="other"))
    with pytest.raises(ValueError, match="cross-run artifact reference"):
        inspect(value)
