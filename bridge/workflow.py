"""Local Mac companion. Progress is newline-delimited JSON for the native GUI."""

import argparse
import fcntl
from collections import Counter
import hashlib
import json
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from zoneinfo import ZoneInfo

from collect import collect, digest
from prepare import PHOTO, VIDEO, Review, timed, prepare, metadata

APP = "org.photoport.receiver"
PRIVATE = {"secretalbum", ".secretalbum", "privatealbum", ".privatealbum"}


def event(kind, **values):
    print(json.dumps(dict(event=kind, **values), ensure_ascii=False), flush=True)


def atomic_json(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        "w", dir=path.parent, delete=False, encoding="utf8"
    ) as out:
        json.dump(data, out, ensure_ascii=False)
    Path(out.name).replace(path)


def run(args):
    return subprocess.check_output(list(map(str, args)), text=True).strip()


class Paused(Exception):
    pass


def check_pause(workspace):
    if (workspace / ".photoport.pause").exists():
        raise Paused("已暂停，可从上次完成的批次继续。")


def android_devices():
    adb = shutil.which("adb") or Path.home() / "Library/Android/sdk/platform-tools/adb"
    try:
        lines = run([adb, "devices", "-l"]).splitlines()
    except (OSError, subprocess.CalledProcessError):
        return []
    found = []
    for line in lines:
        fields = line.split()
        if len(fields) < 2 or fields[1] != "device":
            continue
        if not fields[0].startswith("emulator-") and not any(
            v.startswith("usb:") for v in fields[2:]
        ):
            continue
        model = next(
            (v.removeprefix("model:") for v in fields if v.startswith("model:")),
            fields[0],
        )
        found.append(
            dict(
                id=fields[0],
                name=model,
                mode="emulator" if fields[0].startswith("emulator-") else "usb",
            )
        )
    return found


def targets(mode=None):
    devices = []
    if shutil.which("xcrun") and mode != "simulator":
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "devices.json"
            p = subprocess.run(
                [
                    "xcrun",
                    "devicectl",
                    "list",
                    "devices",
                    "--timeout",
                    "5",
                    "--quiet",
                    "--json-output",
                    str(path),
                ],
                capture_output=True,
            )
            if p.returncode == 0:
                for d in json.loads(path.read_text())["result"]["devices"]:
                    if (
                        d.get("connectionProperties", {}).get("transportType")
                        == "wired"
                    ):
                        devices.append(
                            dict(
                                id=d["identifier"],
                                name=d["deviceProperties"]["name"],
                                mode="usb",
                            )
                        )
    if shutil.which("xcrun") and mode != "usb":
        listing = json.loads(
            run(["xcrun", "simctl", "list", "devices", "booted", "-j"])
        )
        for device in [d for group in listing["devices"].values() for d in group]:
            if device.get("isAvailable") and device["state"] == "Booted":
                devices.append(
                    dict(id=device["udid"], name=device["name"], mode="simulator")
                )
    return devices


def folder_rows(source):
    for path in sorted(source.rglob("*")):
        rel = path.relative_to(source)
        if path.is_symlink() or any(
            c.startswith(".") or c.casefold() in PRIVATE for c in rel.parts
        ):
            continue
        if (
            path.suffix.lower()
            not in PHOTO
            | VIDEO
            | {
                ".raf",
                ".mkv",
                ".psd",
                ".arw",
                ".cr2",
                ".cr3",
                ".nef",
                ".orf",
                ".rw2",
                ".avif",
                ".bmp",
                ".3gp",
                ".avi",
                ".webm",
                ".mts",
            }
            or not path.is_file()
        ):
            continue
        yield dict(
            path=rel.as_posix(),
            file=rel.as_posix(),
            size=path.stat().st_size,
            kind="video" if path.suffix.lower() in VIDEO | {".mkv"} else "images",
            sha256=digest(path),
            taken_ms=None,
            favorite=False,
        )


def analyze(source, workspace, zone="Asia/Shanghai"):
    ZoneInfo(zone)
    source = source.resolve()
    workspace = workspace.resolve()
    if workspace == source or workspace.is_relative_to(source):
        raise ValueError("请把工作目录放在照片来源目录之外。")
    workspace.mkdir(parents=True, exist_ok=True)
    inventory = source / "inventory.jsonl"
    rows = (
        map(json.loads, inventory.open(encoding="utf8"))
        if inventory.is_file()
        else folder_rows(source)
    )
    result = []
    albums = Counter()
    known = set()
    for row in rows:
        check_pause(workspace)
        rel = PurePosixPath(row["path"])
        if (
            rel.is_absolute()
            or ".." in rel.parts
            or any(c.casefold() in PRIVATE for c in rel.parts)
        ):
            continue
        if row["path"] in known:
            raise ValueError("清单含重复的原始路径。")
        path = (source / row["file"]).resolve()
        if not path.is_relative_to(source) or not path.is_file():
            raise ValueError("归档文件超出来源目录或缺失：" + row["path"])
        known.add(row["path"])
        row["file"] = str(path)
        albums[str(rel.parent)] += 1
        result.append(row)
        if len(result) % 100 == 0:
            event("progress", message=f"已扫描 {len(result)} 项")
    if not result:
        raise ValueError("来源中没有可读取的普通相册媒体。")
    motion = conflicts = no_capture = motion_bytes = archive_extra = 0
    stats = {}
    scan_cache = {}
    previous = workspace / "inventory.jsonl"
    if previous.is_file():
        with previous.open() as f:
            for old in map(json.loads, f):
                if old.get("metadata") and "Error" not in old["metadata"]:
                    scan_cache[old["sha256"]] = old["metadata"]
    for i in range(0, len(result), 64):
        check_pause(workspace)
        group = result[i : i + 64]
        missing = [Path(r["file"]) for r in group if r["sha256"] not in scan_cache]
        tags = metadata(missing) if missing else {}
        for r in group:
            m = scan_cache.get(r["sha256"], tags.get(r["file"], {}))
            album = str(PurePosixPath(r["path"]).parent)
            bucket = stats.setdefault(
                album,
                dict(
                    bytes=0, motion=0, motionBytes=0, rawBytes=0, conflicts=0, missing=0
                ),
            )
            bucket["bytes"] += r["size"]
            r["metadata"] = {k: v for k, v in m.items() if k != "SourceFile"}
            flag = bool(
                m.get("MotionPhoto")
                or m.get("MicroVideo")
                or m.get("MicroVideoOffset")
                or "MotionPhoto" in str(m.get("DirectoryItemSemantic", ""))
            )
            if flag:
                motion += 1
                bucket["motion"] += 1
                bucket["rawBytes"] += r["size"]
                archive_extra += r["size"]
                lengths = m.get("DirectoryItemLength", [])
                length = m.get("MicroVideoOffset") or (
                    lengths[-1] if isinstance(lengths, list) and lengths else lengths
                )
                if isinstance(length, (int, float)) and 0 < length < r["size"]:
                    motion_bytes += int(length)
                    bucket["motionBytes"] += int(length)
            try:
                _, basis, notes = timed(r, m, None, policy="capture", zone=zone)
            except Review:
                basis, notes = "unknown", []
            if basis != "原片拍摄时间":
                no_capture += 1
                bucket["missing"] += 1
            if notes:
                conflicts += 1
                bucket["conflicts"] += 1
        event(
            "progress",
            message=f"已检查元数据 {min(i + 64, len(result))} / {len(result)}",
        )
    with tempfile.NamedTemporaryFile(
        "w", dir=workspace, delete=False, encoding="utf8"
    ) as f:
        for row in result:
            print(json.dumps(row, ensure_ascii=False), file=f)
    Path(f.name).replace(workspace / "inventory.jsonl")
    summary = dict(
        count=len(result),
        bytes=sum(r["size"] for r in result),
        albums=dict(sorted(albums.items())),
        albumStats=stats,
        motion=motion,
        conflicts=conflicts,
        missingCapture=no_capture,
        estimatedGalleryBytes=sum(r["size"] for r in result) + motion_bytes,
        extraOriginalBytes=archive_extra,
        empty=sum(not r["size"] for r in result),
    )
    atomic_json(workspace / "scan.json", summary)
    event("scan", **summary)


class Destination:
    def __init__(self, identifier, mode):
        matches = [
            d for d in targets(mode) if d["id"] == identifier and d["mode"] == mode
        ]
        if len(matches) != 1:
            raise ValueError("请重新连接指定设备或启动所选模拟器。")
        self.id = identifier
        self.mode = mode
        self.base = None
        if mode == "simulator":
            try:
                self.base = Path(
                    run(
                        [
                            "xcrun",
                            "simctl",
                            "get_app_container",
                            identifier,
                            APP,
                            "data",
                        ]
                    )
                )
            except subprocess.CalledProcessError as e:
                raise ValueError("请先在目标模拟器运行一次 PhotoPortReceiver。") from e

    def start(self):
        if self.base:
            run(["xcrun", "simctl", "launch", self.id, APP, "--usb-full"])
        else:
            run(
                [
                    "xcrun",
                    "devicectl",
                    "device",
                    "process",
                    "launch",
                    "--device",
                    self.id,
                    APP,
                    "--",
                    "--usb-full",
                ]
            )

    def copy(self, local, remote, receive=False):
        if self.base:
            target = self.base / remote
            if receive:
                shutil.copyfile(target, local)
            else:
                target.parent.mkdir(parents=True, exist_ok=True)
                temp = target.with_name("." + target.name + ".incoming")
                shutil.copyfile(local, temp)
                temp.replace(target)
        else:
            args = [
                "xcrun",
                "devicectl",
                "device",
                "copy",
                "from" if receive else "to",
                "--device",
                self.id,
                "--domain-type",
                "appDataContainer",
                "--domain-identifier",
                APP,
                "--source",
                remote if receive else str(local),
                "--destination",
                str(local) if receive else remote,
            ]
            subprocess.run(
                args, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE
            )

    def control(self, workspace, name, value):
        path = workspace / ("control-" + name)
        atomic_json(path, value)
        self.copy(path, "Library/Caches/USBMigration/" + name)

    def queued(self, stem):
        if self.base:
            return (
                self.base / "Library/Caches/USBMigration" / (stem + ".ready")
            ).is_file()
        listing = json.loads(
            run(
                [
                    "xcrun",
                    "devicectl",
                    "device",
                    "info",
                    "files",
                    "--device",
                    self.id,
                    "--domain-type",
                    "appDataContainer",
                    "--domain-identifier",
                    APP,
                    "--subdirectory",
                    "Library/Caches/USBMigration",
                    "--no-recurse",
                    "--quiet",
                    "--json-output",
                    "-",
                ]
            )
        )
        return any(f["name"] == stem + ".ready" for f in listing["result"]["files"])

    def read(self, workspace, name):
        path = workspace / "receiving.json"
        try:
            self.copy(path, "Documents/全量导入记录/" + name, receive=True)
        except (FileNotFoundError, subprocess.CalledProcessError):
            return None
        return json.loads(path.read_text())


def reconcile(pack, receipt):
    import struct

    with pack.open("rb") as fp:
        if fp.read(8) != b"XMPACK01":
            raise ValueError("批次文件头损坏")
        header = json.loads(fp.read(struct.unpack(">Q", fp.read(8))[0]))
    items = {r["source"]: r for r in header["items"]}
    successful = receipt["verified"]
    failed = receipt["failed"]
    paths = [r["source"] for r in successful + failed]
    if len(paths) != len(items) or set(paths) != set(items):
        raise ValueError("手机回执与本批清单不一致。")
    for r in successful:
        item = items[r["source"]]
        if (
            r["albums"] != item["albums"]
            or abs(item["epoch"] - r["photoKitEpoch"]) >= 0.002
            or r["live"] != (len(item["resources"]) == 2)
            or len(r["resourceSHA256"]) != len(item["resources"])
        ):
            raise ValueError("回读时间、相簿或资源类型不一致。")
        if r["resourceSHA256"] != [
            resource["sha256"] for resource in item["resources"]
        ]:
            raise ValueError("图库资源与本次批次哈希不同，已保留回执供核对。")


def migrate(workspace, identifier, mode, policy, zone, keep_originals, selected):
    workspace = workspace.resolve()
    source = workspace / "inventory.jsonl"
    rows = [json.loads(line) for line in source.read_text().splitlines()]
    if selected is not None:
        rows = [r for r in rows if str(PurePosixPath(r["path"]).parent) in selected]
    if not rows:
        raise ValueError("请至少选择一个有照片的相册。")
    selection = workspace / "selection.jsonl"
    selection.write_text(
        "".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows)
    )
    fingerprint = hashlib.sha256(
        selection.read_bytes()
        + json.dumps([identifier, policy, zone, keep_originals]).encode()
    ).hexdigest()[:24]
    parent = workspace / "jobs" / fingerprint
    parent.mkdir(parents=True, exist_ok=True)
    destination = Destination(identifier, mode)
    nonce = str(uuid.uuid4()).upper()
    request = parent / "companion-request.json"
    atomic_json(request, nonce)
    destination.copy(request, "Documents/companion-request.json")
    destination.start()
    for _ in range(90):
        check_pause(workspace)
        state = destination.read(parent, "handshake-" + nonce + ".json")
        if state and state.get("state") in ("ready", "paused"):
            break
        time.sleep(0.5)
    else:
        raise ValueError("接收端未就绪，请打开接收 App 并允许完整照片访问。")
    install = state.get("installation")
    if not install:
        raise ValueError("请打开新版 PhotoPort 接收端，再试一次。")
    pointer = parent / "active.json"
    active = json.loads(pointer.read_text()) if pointer.is_file() else {}
    if (
        active.get("installation") != install
        or not active.get("run")
        or (parent / active["run"] / "result.json").is_file()
    ):
        active = {"installation": install, "run": uuid.uuid4().hex}
        atomic_json(pointer, active)
    job = parent / active["run"]
    job.mkdir(exist_ok=True)

    def checkpoint():
        try:
            check_pause(workspace)
        except Paused:
            destination.control(job, "session.pause", True)
            raise

    destination.control(
        job,
        "plan.json",
        dict(
            run=active["run"],
            expected=len(rows),
            albums=len({str(PurePosixPath(r["path"]).parent) for r in rows}),
        ),
    )
    destination.control(job, "session.resume", True)
    good, errors = {}, {}
    for start in range(0, len(rows), 128):
        checkpoint()
        block = job / f"{start:08d}"
        summary = block / "complete.json"
        if not summary.exists():
            if not (block / "plan.json").exists():
                # A crash before the plan is committed leaves disposable staging only.
                if block.exists():
                    shutil.rmtree(block)
                event(
                    "progress", message=f"核对时间与原件，准备第 {start + 1} 项起的批次"
                )
                packs = prepare(
                    selection,
                    block,
                    first=start,
                    count=128,
                    policy=policy,
                    zone=zone,
                    keep_originals=keep_originals,
                    checkpoint=checkpoint,
                )
                atomic_json(block / "plan.json", packs)
            summary_rows = []
            for filename in json.loads((block / "plan.json").read_text()):
                pack = block / filename
                # Policies and album membership are part of the immutable package header.
                stem = active["run"] + "-" + pack.stem
                receiptfile = block / (stem + ".receipt.json")
                receipt = destination.read(job, stem + ".json")
                if receipt is None:
                    if not destination.queued(stem):
                        destination.copy(
                            pack, "Library/Caches/USBMigration/" + stem + ".mpack"
                        )
                        destination.control(job, stem + ".ready", pack.stat().st_size)
                    event(
                        "progress",
                        message=f"等待 iPhone 从系统图库回读，第 {start + 1} 项起",
                    )
                    last_state = time.monotonic()
                    while receipt is None:
                        checkpoint()
                        time.sleep(1)
                        receipt = destination.read(job, stem + ".json")
                        if time.monotonic() - last_state > 10:
                            state = destination.read(job, "状态.json")
                            if state is None or state.get("state") in (
                                "error",
                                "noFullPermission",
                                "paused",
                            ):
                                raise ValueError(
                                    "接收端已暂停或离线。重新连接后可继续。"
                                )
                            last_state = time.monotonic()
                reconcile(pack, receipt)
                atomic_json(receiptfile, receipt)
                summary_rows.extend(
                    [
                        dict(
                            source=x["source"], status="verified", assetID=x["assetID"]
                        )
                        for x in receipt["verified"]
                    ]
                )
                summary_rows.extend(
                    [
                        dict(source=x["source"], status="review", reason=x["error"])
                        for x in receipt["failed"]
                    ]
                )
            audit = block / "日期与导入核对.jsonl"
            summary_rows.extend(
                dict(source=x["path"], status="review", reason=x["reason"])
                for x in map(json.loads, audit.open())
                if x["status"] == "待核对"
            )
            atomic_json(summary, summary_rows)
            for pack in block.glob("*.mpack"):
                pack.unlink()
        for r in json.loads(summary.read_text()):
            (good if r["status"] == "verified" else errors)[r["source"]] = r
        event(
            "progress",
            verified=len(good),
            review=len(errors),
            count=len(rows),
            message=f"图库已核验 {len(good)} 项，待核对 {len(errors)} 项",
        )
    if (set(good) | set(errors)) != {r["path"] for r in rows} or set(good) & set(
        errors
    ):
        raise ValueError("汇总回执与所选来源不一致")
    destination.control(job, "session.stop", True)
    atomic_json(
        job / "result.json",
        dict(verified=list(good.values()), review=list(errors.values())),
    )
    event(
        "complete",
        verified=len(good),
        review=len(errors),
        count=len(rows),
        report=str(job / "result.json"),
    )


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("targets")
    s = sub.add_parser("scan")
    s.add_argument("source", type=Path)
    s.add_argument("workspace", type=Path)
    s.add_argument("--zone", default="Asia/Shanghai")
    a = sub.add_parser("archive")
    a.add_argument("workspace", type=Path)
    a.add_argument("--serial")
    a.add_argument("--zone", default="Asia/Shanghai")
    m = sub.add_parser("migrate")
    m.add_argument("workspace", type=Path)
    m.add_argument("identifier")
    m.add_argument("--mode", choices=["usb", "simulator"], required=True)
    m.add_argument(
        "--policy", choices=["capture", "gallery", "review"], default="capture"
    )
    m.add_argument("--zone", default="Asia/Shanghai")
    m.add_argument("--keep-originals", action="store_true")
    m.add_argument("--albums-json")
    args = p.parse_args()
    lock = None
    if hasattr(args, "workspace"):
        args.workspace.mkdir(parents=True, exist_ok=True)
        lock = (args.workspace / ".photoport.lock").open("a")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise ValueError("这个工作目录已有任务正在运行") from exc
        (args.workspace / ".photoport.pause").unlink(missing_ok=True)
    if args.cmd == "targets":
        event("targets", devices=targets(), android=android_devices())
    elif args.cmd == "scan":
        analyze(args.source, args.workspace, args.zone)
    elif args.cmd == "archive":
        adb = shutil.which("adb") or str(
            Path.home() / "Library/Android/sdk/platform-tools/adb"
        )
        collect(
            args.workspace / "android",
            adb,
            args.serial,
            checkpoint=lambda: check_pause(args.workspace),
        )
        analyze(args.workspace / "android", args.workspace, args.zone)
    else:
        ZoneInfo(args.zone)
        migrate(
            args.workspace,
            args.identifier,
            args.mode,
            args.policy,
            args.zone,
            args.keep_originals,
            set(json.loads(args.albums_json)) if args.albums_json else None,
        )


if __name__ == "__main__":
    try:
        main()
    except Paused as exc:
        event("paused", message=str(exc))
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        event("error", message=str(exc))
        sys.exit(1)
