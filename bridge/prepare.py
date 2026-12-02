"""Build bounded USB batches from a verified local archive."""

import argparse
from datetime import datetime, timezone
from zoneinfo import ZoneInfo
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import shutil
import struct
import subprocess
import tempfile

from collect import digest
from live import convert

TAGS = "DateTimeOriginal SubSecDateTimeOriginal OffsetTimeOriginal CreationDate CreateDate GPSLatitude GPSLongitude GPSDateTime MotionPhoto MicroVideo MicroVideoOffset MotionPhotoPresentationTimestampUs MicroVideoPresentationTimestampUs DirectoryItemSemantic DirectoryItemLength Model FileType"
PHOTO = {
    ".jpg",
    ".jpeg",
    ".heic",
    ".heif",
    ".png",
    ".gif",
    ".tiff",
    ".tif",
    ".dng",
    ".webp",
}
VIDEO = {".mov", ".mp4", ".m4v"}


class Review(ValueError):
    pass


def clock(raw):
    if not raw:
        return None
    value = str(raw).strip()
    if re.match(r"^\d{4}:\d{2}:\d{2}", value):
        value = value[:10].replace(":", "-") + value[10:]
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None


def timed(row, meta, override, *, policy="capture", zone="Asia/Shanghai"):
    local_zone = ZoneInfo(zone)
    indexed = (row.get("taken_ms") or 0) / 1000
    if override:
        confirmed = clock(override)
        if not confirmed or not confirmed.tzinfo:
            raise Review("人工确认时间必须带时区")
        return confirmed.timestamp(), "人工确认", []
    raw = meta.get("SubSecDateTimeOriginal") or meta.get("DateTimeOriginal")
    if not raw and row["kind"] == "video":
        raw = meta.get("CreationDate")
    date = clock(raw)
    if date and not date.tzinfo:
        date = (
            clock(str(raw) + str(meta["OffsetTimeOriginal"]))
            if meta.get("OffsetTimeOriginal")
            else None
        ) or date.replace(tzinfo=local_zone)
    if not date and row["kind"] == "video":
        container_date = clock(meta.get("CreateDate"))
        if container_date:
            utc_date = container_date.replace(
                tzinfo=container_date.tzinfo or timezone.utc
            )
            local_date = container_date.replace(
                tzinfo=container_date.tzinfo or local_zone
            )
            date = (
                local_date
                if indexed and abs(indexed - local_date.timestamp()) <= 2
                else utc_date
            )
    source_time = date.timestamp() if date and 1900 <= date.year <= 2100 else None
    notes = []
    if indexed and source_time is not None and abs(indexed - source_time) > 2:
        notes.append("原片拍摄时间与 Android 媒体时间不同")
        if policy == "review":
            raise Review(notes[0])
    if policy == "gallery" and indexed:
        return indexed, "Android 图库时间", notes
    if source_time is not None:
        return source_time, "原片拍摄时间", notes
    if indexed and policy != "review":
        return indexed, "Android 图库时间", notes
    raise Review("缺少符合当前规则的拍摄时间")


def metadata(paths):
    cmd = [
        "exiftool",
        "-api",
        "LargeFileSupport=1",
        "-j",
        "-n",
        *["-" + x for x in TAGS.split()],
        *map(str, paths),
    ]
    proc = subprocess.run(cmd, capture_output=True, check=False)
    if not proc.stdout:
        raise RuntimeError(proc.stderr.decode(errors="replace"))
    return {str(Path(m["SourceFile"]).resolve()): m for m in json.loads(proc.stdout)}


def shared_suffix(first, second):
    """Length of the byte-identical suffix; memory use is independent of file size."""
    remaining = min(first.stat().st_size, second.stat().st_size)
    matched = 0
    with first.open("rb") as left, second.open("rb") as right:
        while remaining:
            length = min(1 << 20, remaining)
            left.seek(-matched - length, 2)
            right.seek(-matched - length, 2)
            a, b = left.read(length), right.read(length)
            if len(a) != length or len(b) != length:
                raise IOError("原件在打包过程中改变")
            if a != b:
                lo, hi = 0, length
                while lo + 1 < hi:
                    mid = (lo + hi) // 2
                    if a[-mid:] == b[-mid:]:
                        lo = mid
                    else:
                        hi = mid
                return matched + lo
            matched += length
            remaining -= length
    return matched


def write_pack(items, dest, compact=True):
    offset = 0
    rows, files = [], []
    version = 1
    for info, resources, original in items:
        emitted = []
        for filename, role, path, sha in resources + ([original] if original else []):
            size = path.stat().st_size
            descriptor = dict(
                filename=filename, role=role, offset=offset, size=size, sha256=sha
            )
            shared = 0
            if (
                compact
                and role == "photo"
                and original
                and len(resources) == 2
                and resources[1][1] == "pairedVideo"
            ):
                suffix = shared_suffix(path, original[2])
                if suffix >= 64 * 1024:
                    shared = suffix
                    descriptor["originalSuffixBytes"] = shared
                    version = 2
            emitted.append(descriptor)
            stored = size - shared
            files.append((path, sha, stored))
            offset += stored
        archive = emitted.pop() if original else None
        rows.append(dict(**info, resources=emitted, archive=archive))

    header = json.dumps(
        dict(version=version, items=rows), ensure_ascii=False, separators=(",", ":")
    ).encode()
    path = dest / ("批次-" + hashlib.sha256(header).hexdigest()[:16] + ".mpack")
    with tempfile.NamedTemporaryFile(dir=dest, delete=False, suffix=".partial") as out:
        temp = Path(out.name)
        try:
            out.write(b"XMPACK01" + struct.pack(">Q", len(header)) + header)
            for resource, expected, remaining in files:
                sha = hashlib.sha256()
                with resource.open("rb") as source:
                    for chunk in iter(lambda: source.read(1 << 20), b""):
                        sha.update(chunk)
                        if remaining:
                            prefix = min(len(chunk), remaining)
                            out.write(memoryview(chunk)[:prefix])
                            remaining -= prefix
                if remaining or sha.hexdigest() != expected:
                    raise IOError("打包时原件改变：" + str(resource))
            out.flush()
        except BaseException:
            temp.unlink(missing_ok=True)
            raise
    temp.replace(path)
    return path.name


def prepare(
    inventory,
    dest,
    overrides=None,
    limit=1024**3,
    first=0,
    count=None,
    compact=True,
    policy="capture",
    zone="Asia/Shanghai",
    keep_originals=True,
    checkpoint=lambda: None,
):
    dest.mkdir(parents=True, exist_ok=True)
    rows = [
        json.loads(line) for line in inventory.read_text().splitlines() if line.strip()
    ]
    if len({r["path"] for r in rows}) != len(rows):
        raise ValueError("清单含重复来源路径")
    if any(dest.glob("*.mpack")):
        raise ValueError("请为新的处理范围使用空批次目录；既有批次可直接重新发送。")
    if first < 0 or (count is not None and count < 1):
        raise ValueError("清单范围无效")
    rows = rows[first : first + count if count is not None else None]
    approved = overrides or {}
    packs = []
    pending = []
    nbytes = 0
    with (
        (dest / "日期与导入核对.jsonl").open("w", encoding="utf8") as report,
        tempfile.TemporaryDirectory(dir=dest) as td,
    ):
        cache = Path(td)

        def flush():
            nonlocal nbytes
            if pending:
                packs.append(write_pack(pending, dest, compact=compact))
                pending.clear()
                nbytes = 0
                for p in cache.iterdir():
                    if p.is_dir():
                        shutil.rmtree(p)

        for start in range(0, len(rows), 64):
            group = rows[start : start + 64]
            paths = [(inventory.parent / r["file"]).resolve() for r in group]
            missing = [p for r, p in zip(group, paths) if "metadata" not in r]
            tags = metadata(missing) if missing else {}
            for r, p in zip(group, paths):
                path = r["path"]
                album = str(PurePosixPath(path).parent)
                checkpoint()
                m = r.get("metadata", tags.get(str(p), {}))
                size = p.stat().st_size
                if pending and (nbytes + 4 * size > limit or len(pending) >= 250):
                    flush()
                entry = dict(
                    path=path,
                    sourceSHA256=r["sha256"],
                    exif=m.get("SubSecDateTimeOriginal") or m.get("DateTimeOriginal"),
                    androidTakenMs=r.get("taken_ms"),
                )
                try:
                    if "Error" in m or not m:
                        raise Review("无法读取元数据")
                    name = PurePosixPath(path).name
                    ext = PurePosixPath(path).suffix.lower()
                    if not size:
                        raise Review("源文件为零字节")
                    if ext not in PHOTO | VIDEO:
                        raise Review("不支持的格式，保留原件")
                    if size != r["size"] or digest(p) != r["sha256"]:
                        raise IOError("归档校验错误：" + path)
                    epoch, evidence, notes = timed(
                        r, m, approved.get(path), policy=policy, zone=zone
                    )
                    motion = (
                        m.get("MotionPhoto") == 1
                        or m.get("MicroVideo") == 1
                        or bool(m.get("MicroVideoOffset"))
                        or "MotionPhoto" in str(m.get("DirectoryItemSemantic", ""))
                    )
                    if name.upper().startswith("MVIMG_") and not motion:
                        raise Review("动态文件名但缺少动态标记")
                    if motion:
                        try:
                            still, movie = convert(
                                p,
                                r["sha256"],
                                m.get(
                                    "MotionPhotoPresentationTimestampUs",
                                    m.get("MicroVideoPresentationTimestampUs"),
                                ),
                                cache,
                            )
                        except (
                            ValueError,
                            subprocess.CalledProcessError,
                            StopIteration,
                            struct.error,
                        ) as err:
                            raise Review("实况转换异常：" + str(err)) from err
                        resources = [
                            (name, "photo", still, digest(still)),
                            (
                                PurePosixPath(name).stem + ".MOV",
                                "pairedVideo",
                                movie,
                                digest(movie),
                            ),
                        ]
                    else:
                        resources = [
                            (name, "video" if ext in VIDEO else "photo", p, r["sha256"])
                        ]
                    lat, lon = m.get("GPSLatitude"), m.get("GPSLongitude")
                    if (lat is None) != (lon is None) or (
                        lat is not None
                        and (
                            not -90 <= float(lat) <= 90 or not -180 <= float(lon) <= 180
                        )
                    ):
                        raise Review("定位数据不完整")
                    key = hashlib.sha256(
                        (path + "\0" + r["sha256"]).encode()
                    ).hexdigest()
                    info = dict(
                        key=key,
                        source=path,
                        epoch=epoch,
                        latitude=None if lat == lon == 0 else lat,
                        longitude=None if lat == lon == 0 else lon,
                        favorite=bool(r.get("favorite")),
                        albums=r.get("albums")
                        or [PurePosixPath(album).name or "小米照片"],
                    )
                    info["albumKeys"] = r.get("albumKeys") or (
                        r["albums"] if r.get("albums") else ["folder:" + album]
                    )
                    original = (
                        (name, "original", p, r["sha256"])
                        if motion and keep_originals
                        else None
                    )
                    pending.append((info, resources, original))
                    nbytes += sum(x[2].stat().st_size for x in resources) + (
                        size if motion else 0
                    )
                    entry.update(
                        status="就绪",
                        epoch=epoch,
                        displayTime=datetime.fromtimestamp(
                            epoch, ZoneInfo(zone)
                        ).isoformat(),
                        basis=evidence,
                        notes=notes,
                        live=motion,
                    )
                except Review as err:
                    entry.update(status="待核对", reason=str(err))
                report.write(json.dumps(entry, ensure_ascii=False) + "\n")
        flush()
    return packs


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("inventory", type=Path)
    p.add_argument("dest", type=Path)
    p.add_argument(
        "--confirmed-dates",
        type=Path,
        help="JSON 对象：原始相对路径 → 含时区的 ISO 时间",
    )
    p.add_argument("--first", type=int, default=0, help="清单起始行，从 0 开始")
    p.add_argument("--count", type=int, help="仅处理这段清单，便于分批传输和控制空间")
    p.add_argument(
        "--legacy-pack", action="store_true", help="生成兼容旧版 iPhone App 的批次"
    )
    a = p.parse_args()
    confirmed = json.loads(a.confirmed_dates.read_text()) if a.confirmed_dates else None
    print(
        *prepare(
            a.inventory,
            a.dest,
            confirmed,
            first=a.first,
            count=a.count,
            compact=not a.legacy_pack,
        ),
        sep="\n",
    )
