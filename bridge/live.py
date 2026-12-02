"""Prepare Apple Live Photo resources using the same converter as the iOS receiver."""

from pathlib import Path
import hashlib
import os
import subprocess
import tempfile
import uuid


def run(*command):
    return subprocess.check_output(list(map(str, command)))


def converter(cache):
    root = Path(__file__).resolve().parent.parent
    bundled = os.environ.get("PHOTOPORT_MEDIA_TOOL")
    template = Path(
        os.environ.get("PHOTOPORT_LIVE_TEMPLATE", root / "Shared/LiveTemplate.plist")
    )
    if bundled and Path(bundled).is_file():
        return Path(bundled), template
    sources = [root / "Shared/Motion.swift", root / "Tools/Media/main.swift"]
    if not all(p.is_file() for p in sources) or not template.is_file():
        raise ValueError("缺少 PhotoPortMedia 转换工具或实况模板")
    fingerprint = hashlib.sha256(b"".join(p.read_bytes() for p in sources)).hexdigest()[
        :16
    ]
    binary = cache / ("PhotoPortMedia-" + fingerprint)
    if not binary.exists():
        run("xcrun", "swiftc", "-O", *sources, "-o", binary)
    return binary, template


def convert(source, source_hash, timestamp, cache):
    cache.mkdir(parents=True, exist_ok=True)
    dst = cache / source_hash
    still, video = dst / "live.jpg", dst / "live.MOV"
    if still.exists() and video.exists():
        return still, video
    tool, template = converter(cache)
    with tempfile.TemporaryDirectory(dir=cache) as stage:
        tmp = Path(stage)
        run(
            tool,
            source,
            tmp,
            str(uuid.uuid5(uuid.NAMESPACE_URL, "photoport:" + source_hash)).upper(),
            template,
            source.name,
        )

        def samples(p, stream):
            return run(
                "ffprobe",
                "-v",
                "error",
                "-select_streams",
                stream,
                "-show_packets",
                "-show_entries",
                "packet=pts,dts,duration,data_hash",
                "-show_data_hash",
                "sha256",
                "-of",
                "csv=p=0",
                p,
            )

        for stream in ("v:0", "a:0"):
            if samples(tmp / "source.mp4", stream) != samples(
                tmp / "paired.mov", stream
            ):
                raise ValueError("实况音视频数据或采样时间不一致")

        def pixels(p):
            return run(
                "ffmpeg",
                "-v",
                "error",
                "-threads",
                "1",
                "-noautorotate",
                "-i",
                p,
                "-frames:v",
                "1",
                "-c:v",
                "rawvideo",
                "-threads",
                "1",
                "-f",
                "hash",
                "-hash",
                "sha256",
                "-",
            )

        if pixels(source) != pixels(tmp / "paired.jpg") or run(
            "exiftool", "-b", "-MPImage2", source
        ) != run("exiftool", "-b", "-MPImage2", tmp / "paired.jpg"):
            raise ValueError("静态画面或 HDR 增益图不一致")
        dst.mkdir(exist_ok=True)
        (tmp / "paired.jpg").replace(still)
        (tmp / "paired.mov").replace(video)
    return still, video
