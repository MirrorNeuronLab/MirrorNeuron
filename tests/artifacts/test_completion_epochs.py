"""Exercise the durable receipt and epoch together on a real temporary volume."""

import json
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "priv/artifacts"))
from completion_fence import atomic, update  # noqa: E402


@pytest.fixture
def request_data(tmp_path):
    run = tmp_path / "submissions/job/outputs/runs/run"
    run.mkdir(parents=True)
    return {
        "trusted_root": tmp_path,
        "run_directory": run,
        "action": "publish",
        "epoch": 7,
        "receipt": {"result": "first", "lease_epoch": 1},
    }


def test_activation_fences_out_late_writers_even_before_the_next_publication(
    request_data,
):
    run = request_data["run_directory"]
    completion = run / ".mn_completion.json"
    fence = run / ".mn_completion_fence.json"
    update(request_data)
    assert json.loads(completion.read_bytes()) == {"lease_epoch": 7, "result": "first"}
    update(dict(request_data, action="activate", epoch=8))
    assert not completion.exists()
    assert json.loads(fence.read_bytes()) == {"epoch": 8}
    with pytest.raises(ValueError, match="stale completion epoch"):
        update(request_data)
    assert not completion.exists()
    update(dict(request_data, epoch=8, receipt={"result": "second"}))
    with pytest.raises(ValueError, match="stale completion epoch"):
        update(dict(request_data, action="activate"))
    assert json.loads(completion.read_bytes()) == {"lease_epoch": 8, "result": "second"}


@pytest.mark.parametrize("epoch", [-1, True, 7.0, "7"])
def test_invalid_epochs_do_not_touch_the_previous_receipt(request_data, epoch):
    update(request_data)
    run = request_data["run_directory"]
    before = {p.name: p.read_bytes() for p in run.iterdir()}
    with pytest.raises(ValueError, match="invalid attempt epoch"):
        update(dict(request_data, epoch=epoch))
    assert {p.name: p.read_bytes() for p in run.iterdir()} == before


@pytest.mark.parametrize(
    "name", [".mn_completion_fence.json", ".mn_completion.json", ".mn_completion.lock"]
)
def test_publication_never_writes_through_a_symlink(request_data, name):
    elsewhere = request_data["trusted_root"] / "neighbor"
    elsewhere.write_bytes(b"preserve")
    (request_data["run_directory"] / name).symlink_to(elsewhere)
    with pytest.raises(ValueError, match="unsupported completion symlink"):
        update(request_data)
    assert elsewhere.read_bytes() == b"preserve"


def test_invalid_destinations_never_create_receipts(request_data):
    root = request_data["trusted_root"]
    alias = root / "redirect"
    alias.symlink_to(request_data["run_directory"], target_is_directory=True)
    for other in (alias / "child", root.parent / "outside"):
        with pytest.raises(ValueError, match="run directory"):
            update(dict(request_data, run_directory=other))
    with pytest.raises(ValueError, match="invalid completion operation"):
        update(dict(request_data, action="remove"))
    assert not (request_data["run_directory"] / "child").exists()
    assert not (request_data["run_directory"] / ".mn_completion.json").exists()


def test_interrupted_atomic_write_preserves_old_bytes_and_removes_scratch_file(
    tmp_path,
):
    path = tmp_path / "receipt"
    path.write_bytes(b"previous")
    with pytest.raises(TypeError):
        atomic(path, {"result": object()})
    assert list(tmp_path.iterdir()) == [path]
    assert path.read_bytes() == b"previous"
