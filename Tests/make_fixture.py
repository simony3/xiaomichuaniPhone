"""Create 24 synthetic media items; no personal photographs are required."""

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile


def run(*args):
    subprocess.run(list(map(str, args)), check=True, stdout=subprocess.DEVNULL)


def fixture(dest):
    dest = dest.resolve()
    if dest.exists() and any(dest.iterdir()):
        raise ValueError("Use an empty fixture directory")
    camera = dest / "Camera"
    trips = dest / "Weekend"
    camera.mkdir(parents=True, exist_ok=True)
    trips.mkdir()
    with tempfile.TemporaryDirectory() as scratch:
        temp = Path(scratch)
        raw = temp / "base.jpg"
        run(
            "ffmpeg",
            "-v",
            "error",
            "-f",
            "lavfi",
            "-i",
            "testsrc2=size=360x240:rate=1",
            "-frames:v",
            "1",
            raw,
        )
        jpeg = []
        for i in range(23):
            p = (camera if i % 2 == 0 else trips) / ("Frame-%02d.jpg" % i)
            shutil.copyfile(raw, p)
            run(
                "exiftool",
                "-q",
                "-overwrite_original",
                f"-DateTimeOriginal=2024:04:06 16:17:{i:02d}",
                "-OffsetTimeOriginal=+08:00",
                "-GPSLatitude=22.2",
                "-GPSLatitudeRef=N",
                "-GPSLongitude=113.5",
                "-GPSLongitudeRef=E",
                "-Model=PhotoPort Fixture",
                p,
            )
            jpeg.append(p)

        def movie(path, size, length, sound):
            cmd = [
                "ffmpeg",
                "-v",
                "error",
                "-f",
                "lavfi",
                "-i",
                "testsrc2=size=" + size + ":rate=30",
            ]
            if sound:
                cmd += [
                    "-f",
                    "lavfi",
                    "-i",
                    "sine=frequency=660:sample_rate=44100",
                    "-c:a",
                    "aac",
                ]
            run(
                *cmd,
                "-t",
                str(length),
                "-c:v",
                "libx264",
                "-preset",
                "ultrafast",
                "-crf",
                "14",
                "-pix_fmt",
                "yuv420p",
                "-metadata",
                "creation_time=2024-04-06T08:18:00Z",
                "-movflags",
                "+faststart",
                path,
            )

        movie(camera / "Long.mp4", "1280x720", 7, True)
        for i in range(3):
            clip = temp / f"motion-{i}.mp4"
            movie(clip, "360x240", 1.4, i != 2)
            video = clip.read_bytes()
            if i == 0:
                body = f'GCamera:MicroVideo="1" GCamera:MicroVideoOffset="{len(video)}" GCamera:MicroVideoPresentationTimestampUs="400000"/>'
            else:
                body = f'GCamera:MotionPhoto="1" GCamera:MotionPhotoPresentationTimestampUs="400000"><Container:Directory><rdf:Seq><rdf:li><Container:Item Item:Semantic="Primary" Item:Mime="image/jpeg"/></rdf:li><rdf:li><Container:Item Item:Semantic="MotionPhoto" Item:Mime="video/mp4" Item:Length="{len(video)}"/></rdf:li></rdf:Seq></Container:Directory></rdf:Description>'
            xml = f'<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" xmlns:GCamera="http://ns.google.com/photos/1.0/camera/" xmlns:Container="http://ns.google.com/photos/1.0/container/" xmlns:Item="http://ns.google.com/photos/1.0/container/item/" {body}</rdf:RDF></x:xmpmeta>'
            app = b"http://ns.adobe.com/xap/1.0/\0" + xml.encode()
            p = jpeg[i]
            data = p.read_bytes()
            p.write_bytes(
                data[:2]
                + b"\xff\xe1"
                + struct.pack(">H", len(app) + 2)
                + app
                + data[2:]
                + video
            )
    return {
        p.relative_to(dest).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
        for p in sorted(dest.rglob("*"))
        if p.is_file()
    }


if __name__ == "__main__":
    a = argparse.ArgumentParser()
    a.add_argument("folder", type=Path)
    args = a.parse_args()
    print(json.dumps(fixture(args.folder), indent=2))
