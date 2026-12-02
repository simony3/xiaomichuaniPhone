"""Seed a dedicated emulator and obtain its current pairing URL for integration tests."""

import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time
import urllib.parse
import xml.etree.ElementTree as ET

from make_fixture import fixture


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--serial", required=True)
    p.add_argument("--work-dir", type=Path, required=True)
    p.add_argument("--apk", type=Path, required=True)
    a = p.parse_args()
    if not re.fullmatch(r"emulator-\d+", a.serial):
        p.error("Use a dedicated Android emulator")
    a.work_dir.mkdir(parents=True, exist_ok=True)
    root = a.work_dir / "fixture"
    hashes = fixture(root)
    (a.work_dir / "fixture-hashes.json").write_text(json.dumps(hashes))
    adb = shutil.which("adb") or str(
        Path.home() / "Library/Android/sdk/platform-tools/adb"
    )

    def execute(*args):
        return subprocess.check_output(
            [adb, "-s", a.serial, *map(str, args)], text=True
        )

    execute("install", "-r", a.apk)
    for perm in ("READ_MEDIA_IMAGES", "READ_MEDIA_VIDEO", "ACCESS_MEDIA_LOCATION"):
        execute(
            "shell", "pm", "grant", "org.photoport.sender", "android.permission." + perm
        )
    execute("push", str(root) + "/.", "/sdcard/Pictures/PhotoPort/")
    execute(
        "shell",
        'for f in /sdcard/Pictures/PhotoPort/*/*; do am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d "file://$f" >/dev/null; done',
    )
    execute("shell", "am", "force-stop", "org.photoport.sender")
    execute("shell", "input", "keyevent", "KEYCODE_WAKEUP")
    execute("shell", "wm", "dismiss-keyguard")
    execute("shell", "am", "start", "-n", "org.photoport.sender/.SenderActivity")

    def screen():
        xml = execute("exec-out", "uiautomator", "dump", "/dev/tty")
        a = xml.index("<?xml")
        b = xml.index("</hierarchy>", a) + len("</hierarchy>")
        return ET.fromstring(xml[a:b])

    def tap(text):
        for _ in range(10):
            for el in screen().iter("node"):
                if el.get("text") == text and el.get("enabled") == "true":
                    x, y, X, Y = map(int, re.findall(r"\d+", el.get("bounds")))
                    execute(
                        "shell", "input", "tap", str((x + X) // 2), str((y + Y) // 2)
                    )
                    return
            time.sleep(0.3)
        raise RuntimeError("Could not locate " + text)

    tap("读取相册")
    tap("开始本地分享")
    for _ in range(15):
        for el in screen().iter("node"):
            text = el.get("text", "")
            if text.startswith("photoport://"):
                url = urllib.parse.urlsplit(text)
                port = execute("forward", "tcp:0", "tcp:" + str(url.port)).strip()
                invitation = urllib.parse.urlunsplit(
                    (url.scheme, "127.0.0.1:" + port, url.path, "", url.fragment)
                )
                with tempfile.NamedTemporaryFile(
                    "w", dir=a.work_dir, delete=False
                ) as out:
                    out.write(invitation)
                Path(out.name).replace(a.work_dir / "invite-local")
                print("Android sender ready. Forwarded localhost port " + port)
                return
        time.sleep(0.3)
    raise RuntimeError("Sender did not start")


if __name__ == "__main__":
    main()
