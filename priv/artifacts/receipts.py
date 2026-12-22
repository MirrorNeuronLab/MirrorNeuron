"""Resolve an artifact reference through the receipt that was committed with it."""

from files import VERSION, read, regular, safe, verify


def resolve(root, ref):
    if ref.get("version") != VERSION:
        raise ValueError("unsupported artifact version")
    commit = safe(ref["commit_id"])
    if "/" in commit:
        raise ValueError("invalid commit ID")
    if ref["producer"]["run_id"] != root.parent.name:
        raise ValueError("cross-run artifact reference")
    if commit.startswith("input-"):
        if ref["path"] != commit[6:] + ".json" or ref["sha256"] != commit[6:]:
            raise ValueError("invalid owner input identity")
        return verify(root / "inputs", ref)
    folder = root / "commits" / commit
    committed = read(regular(folder, "receipt.json"))
    if ref not in committed["references"]:
        raise ValueError("artifact has no matching commit receipt")
    for item in committed.get("inputs", []):
        resolve(root, item)
    for item in committed["references"]:
        verify(folder / "outputs", item)
    return verify(folder / "outputs", ref)
