"""Run a 130-asset checkpoint/retry on an authorised, disposable iPhone simulator."""

import argparse
import hashlib
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "bridge"))
import workflow


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--simulator", required=True)
    p.add_argument("--workspace", type=Path, required=True)
    p.add_argument("--jpeg", type=Path, required=True)
    a = p.parse_args()
    dest = a.workspace.resolve()
    dest.mkdir(parents=True, exist_ok=True)
    if list(dest.iterdir()):
        raise ValueError("Use a fresh test workspace")
    raw = a.jpeg.resolve()
    sha = hashlib.sha256(raw.read_bytes()).hexdigest()
    rows = [
        dict(
            path=f"ResumeFixture/item-{i}.jpg",
            file=str(raw),
            size=raw.stat().st_size,
            sha256=sha,
            kind="images",
            taken_ms=1712391420000,
            favorite=False,
        )
        for i in range(130)
    ]
    (dest / "inventory.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))
    original = workflow.event

    def pause_after_first(kind, **fields):
        original(kind, **fields)
        if kind == "progress" and fields.get("verified") == 128:
            (dest / ".photoport.pause").touch()

    def migrate():
        workflow.migrate(
            dest, a.simulator, "simulator", "capture", "Asia/Shanghai", False, None
        )

    workflow.event = pause_after_first
    try:
        try:
            migrate()
        except workflow.Paused:
            pass
        else:
            raise AssertionError("Expected a checkpoint pause")
    finally:
        workflow.event = original
    first = next(dest.glob("jobs/*/*/00000000/complete.json"))
    old = first.read_bytes()
    assert len(json.loads(old)) == 128
    (dest / ".photoport.pause").unlink()
    migrate()
    assert first.read_bytes() == old
    report = json.loads(next(dest.glob("jobs/*/*/result.json")).read_text())
    assert (
        len(report["verified"])
        == len({r["assetID"] for r in report["verified"]})
        == 130
    )
    assert not report["review"]
    print("128 completed before pause; 130 unique verified after resume")


if __name__ == "__main__":
    main()
