"""USB archive of Android MediaStore originals. Run again to resume."""

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import unicodedata
import re
import shlex
import shutil
import subprocess
import tempfile


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def collect(archive, adb, serial=None, checkpoint=lambda: None):
    archive.mkdir(parents=True, exist_ok=True)
    adb = [adb, "-s", serial] if serial else [adb, "-d"]

    def shell(cmd):
        return subprocess.check_output([*adb, "shell", cmd], text=True)

    records = []
    for kind in ["images", "video"]:
        text = shell(
            f"content query --uri content://media/external/{kind}/media --projection _id:_size:datetaken:date_added:date_modified:is_favorite:_data"
        )
        lines = text.splitlines()
        if lines == ["No result found."]:
            continue
        for line in lines:
            match = re.fullmatch(
                r"Row: \d+ _id=(\d+), _size=(\d+), datetaken=(\d+|NULL|null), date_added=(\d+|NULL|null), date_modified=(\d+|NULL|null), is_favorite=([01]|NULL|null), _data=(/storage/emulated/0/.*)",
                line,
            )
            if not match:
                raise ValueError(
                    "Android 媒体清单不完整或含无法解析的路径，请保留原手机核对。"
                )
            media_id, size, ms, added, modified, fav, full = match.groups()
            path = full.removeprefix("/storage/emulated/0/")
            if ".." in PurePosixPath(path).parts:
                raise ValueError("Unexpected source path")
            if any(
                part.startswith(".")
                or part.casefold()
                in {"secretalbum", ".secretalbum", "privatealbum", ".privatealbum"}
                for part in PurePosixPath(path).parts
            ):
                continue
            records.append(
                dict(
                    path=path,
                    media_id=int(media_id),
                    date_added=added,
                    date_modified=modified,
                    size=int(size),
                    taken_ms=int(ms) if ms.isdecimal() and int(ms) > 0 else None,
                    favorite=fav == "1",
                    kind=kind,
                    device_path=full,
                )
            )
    if not records:
        raise ValueError("没有读取到本机原片")
    # Keep an ordinary browsable folder hierarchy, including names that differ
    # only by Unicode normalisation or case on a case-insensitive destination.
    used, components = {}, {}
    for row in sorted(records, key=lambda r: r["path"]):
        rel = PurePosixPath()
        source_parts = []
        for part in PurePosixPath(row["path"]).parts:
            source_parts.append(part)
            original = tuple(source_parts)
            if original not in components:
                name = part
                key = (str(rel), unicodedata.normalize("NFD", name).casefold())
                counter = 0
                while key in used and used[key] != original:
                    counter += 1
                    suffix = hashlib.sha256(
                        ("/".join(source_parts) + str(counter)).encode()
                    ).hexdigest()[:10]
                    name = (
                        PurePosixPath(part).stem[:100]
                        + "~"
                        + suffix
                        + PurePosixPath(part).suffix
                    )
                    key = (str(rel), unicodedata.normalize("NFD", name).casefold())
                used[key] = original
                components[original] = name
            rel = rel / components[original]
        row["file"] = (PurePosixPath("albums") / rel).as_posix()
    snapshot = []
    with (archive / "inventory.in-progress.jsonl").open("w", encoding="utf8") as log:
        for start in range(0, len(records), 24):
            group = records[start : start + 24]
            cmd = "sha256sum " + " ".join(shlex.quote(r["device_path"]) for r in group)
            remote = shell(cmd).splitlines()
            if len(remote) != len(group):
                raise ValueError("手机原件清单已改变")
            for row, result in zip(group, remote):
                checkpoint()
                sha, source = result.split("  ", 1)
                if source != row["device_path"] or not re.fullmatch(
                    "[0-9a-f]{64}", sha
                ):
                    raise ValueError("手机原片校验输出异常")
                blob = archive / row["file"]
                blob.parent.mkdir(parents=True, exist_ok=True)
                if (
                    not blob.exists()
                    or blob.stat().st_size != row["size"]
                    or digest(blob) != sha
                ):
                    fd, tmp = tempfile.mkstemp(dir=blob.parent)
                    os.close(fd)
                    tmp = Path(tmp)
                    try:
                        subprocess.run(
                            [*adb, "pull", "-a", source, str(tmp)],
                            check=True,
                            stdout=subprocess.DEVNULL,
                        )
                        if digest(tmp) != sha or tmp.stat().st_size != row["size"]:
                            raise ValueError("复制过程中原件发生变化：" + row["path"])
                        tmp.replace(blob)
                    finally:
                        tmp.unlink(missing_ok=True)
                row.update(file=str(blob.relative_to(archive)), sha256=sha)
                snapshot.append(row)
                log.write(json.dumps(row, ensure_ascii=False) + "\n")
            log.flush()
            print(f"{len(snapshot)}/{len(records)} 已校验", flush=True)
    (archive / "inventory.in-progress.jsonl").replace(archive / "inventory.jsonl")


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("archive", type=Path)
    p.add_argument(
        "--adb",
        default=shutil.which("adb")
        or str(Path.home() / "Library/Android/sdk/platform-tools/adb"),
    )
    a = p.parse_args()
    collect(a.archive, a.adb)
