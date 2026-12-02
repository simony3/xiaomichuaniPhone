"""Exercise the real Android sender and iPhone receiver through emulator loopback forwarding.

Requires a running Android sender session containing Tests/make_fixture.py's media and an
already booted iPhone simulator. Pairing secrets stay in the disposable simulator.
"""

import argparse
import contextlib
import hashlib
import http.client
import json
from pathlib import Path
import selectors
import socket
import socketserver
import ssl
import subprocess
import threading
import urllib.parse


class DropAfterFirst(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, upstream):
        super().__init__(("127.0.0.1", 0), Relay)
        self.upstream = upstream
        self.lock = threading.Lock()
        self.connections = 0


class Relay(socketserver.BaseRequestHandler):
    def handle(self):
        with self.server.lock:
            self.server.connections += 1
            if self.server.connections != 1:
                return
        with socket.create_connection(
            ("127.0.0.1", self.server.upstream), timeout=15
        ) as upstream:
            with selectors.DefaultSelector() as select:
                select.register(self.request, selectors.EVENT_READ, upstream)
                select.register(upstream, selectors.EVENT_READ, self.request)
                while events := select.select(timeout=20):
                    for key, _ in events:
                        data = key.fileobj.recv(65536)
                        if not data:
                            return
                        key.data.sendall(data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--simulator", required=True)
    parser.add_argument(
        "--invite-file",
        type=Path,
        required=True,
        help="Local 127.0.0.1 invitation mapped with adb forward",
    )
    parser.add_argument(
        "--hashes", type=Path, required=True, help="JSON printed by make_fixture.py"
    )
    parser.add_argument("--build", type=Path, required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    url = urllib.parse.urlsplit(args.invite_file.read_text().strip())
    if url.hostname != "127.0.0.1":
        parser.error("The fault relay runs on emulator loopback only")
    pin, token = url.fragment.split(".")
    ssl_context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ssl_context.check_hostname = False
    ssl_context.verify_mode = ssl.CERT_NONE
    c = http.client.HTTPSConnection(
        url.hostname, url.port, context=ssl_context, timeout=10
    )
    with contextlib.closing(c):
        c.connect()
        assert hashlib.sha256(c.sock.getpeercert(True)).hexdigest() == pin
        c.request("GET", "/v1/manifest")
        assert c.getresponse().status == 403
    cmd = [
        "xcodebuild",
        "-project",
        str(root / "PhotoPort.xcodeproj"),
        "-scheme",
        "PhotoPortReceiver",
        "-destination",
        "platform=iOS Simulator,id=" + args.simulator,
        "-derivedDataPath",
        str(args.build.resolve()),
        "-parallel-testing-enabled",
        "NO",
    ]
    subprocess.run(cmd + ["-only-testing:PhotoPortUITests", "test"], check=True)
    container = Path(
        subprocess.check_output(
            [
                "xcrun",
                "simctl",
                "get_app_container",
                args.simulator,
                "org.photoport.receiver",
                "data",
            ],
            text=True,
        ).strip()
    )
    config = container / "Library/Caches/photoport-test.json"
    with DropAfterFirst(url.port) as server:
        port = server.server_address[1]
        test_url = urllib.parse.urlunsplit(
            (url.scheme, "127.0.0.1:" + str(port), url.path, "", url.fragment)
        )
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            config.write_text(
                json.dumps(
                    dict(
                        invitation=url.geturl(),
                        interruptedInvitation=test_url,
                        hashes=json.loads(args.hashes.read_text()),
                    )
                )
            )
            config.chmod(0o600)
            subprocess.run(
                cmd + ["-only-testing:PhotoPortIntegrationTests", "test"], check=True
            )
        finally:
            config.unlink(missing_ok=True)
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    main()
