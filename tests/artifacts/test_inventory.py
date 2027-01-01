"""Validate nested declarations and output paths before publishing a result."""

import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "priv/artifacts"))
import files


def test_nested_inventory_keeps_only_versioned_references_in_source_order():
    ref = {"type": "artifact_ref", "version": files.VERSION, "path": "data/output"}
    second = dict(ref, path="data/next")
    result = [{"artifacts": [ref]}, {"other": [second, {"path": "display"}]}]
    files.validate_declarations(result)
    assert list(files.references(result)) == [ref, second]


@pytest.mark.parametrize(
    "bad",
    [
        "output",
        ["unversioned"],
        [{"type": "artifact_ref", "version": "old"}],
        [{"type": "file", "version": files.VERSION}],
    ],
)
def test_invalid_nested_inventory_rejects_the_entire_result(bad):
    with pytest.raises(ValueError, match="versioned declarations"):
        files.validate_declarations([{"outer": {"artifacts": bad}}])


def test_inventory_reads_reject_directory_entries_and_symlinked_ancestors(tmp_path):
    real = tmp_path / "real"
    real.mkdir()
    (real / "data").write_bytes(b"private")
    alias = tmp_path / "alias"
    alias.symlink_to(real, target_is_directory=True)
    with pytest.raises(ValueError, match="root cannot be a symlink"):
        files.regular(alias, "data")
    with pytest.raises(ValueError, match="unsupported artifact symlink"):
        files.regular(tmp_path, "alias/data")
    with pytest.raises(ValueError, match="unsupported artifact file type"):
        files.regular(tmp_path, "real")
    with pytest.raises(ValueError, match="directory cannot be a symlink"):
        files.write(alias / "new", {"status": "ready"})
    assert not (real / "new").exists()


def test_tail_redaction_happens_before_clipping(monkeypatch):
    secret = "private-test-credential-789456"
    monkeypatch.setenv("MN_TEST_TOKEN", secret)
    assert files.sanitize(f"output {secret} ok", limit=13) == "[REDACTED] ok"
