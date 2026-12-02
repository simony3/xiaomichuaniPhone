import hashlib
import json
from pathlib import Path
import struct
import tempfile
import unittest

from prepare import write_pack


class PackageCompatibilityTests(unittest.TestCase):
    def test_live_resources_round_trip_in_both_formats(self):
        tail = bytes(range(256)) * 600
        for original, photo, shared in [
            (b"original-header!" + tail, b"paired-header?" + tail, len(tail)),
            (tail, tail, len(tail)),
            (b"a" * len(tail), b"b" * len(tail), 0),
        ]:
            for compact in (False, True):
                with (
                    self.subTest(shared=shared, compact=compact),
                    tempfile.TemporaryDirectory() as tmp,
                ):
                    dest = Path(tmp)
                    contents = [photo, b"motion", original]
                    descriptors = []
                    for index, (role, data) in enumerate(
                        zip(("photo", "pairedVideo", "original"), contents)
                    ):
                        path = dest / str(index)
                        path.write_bytes(data)
                        descriptors.append(
                            (path.name, role, path, hashlib.sha256(data).hexdigest())
                        )
                    item = ({"key": "sample"}, descriptors[:2], descriptors[2])
                    pack = dest / write_pack([item], dest, compact=compact)
                    with pack.open("rb") as stream:
                        self.assertEqual(stream.read(8), b"XMPACK01")
                        header = json.loads(
                            stream.read(struct.unpack(">Q", stream.read(8))[0])
                        )
                        payload = stream.read()
                    self.assertEqual(header["version"], 2 if compact and shared else 1)
                    entry = header["items"][0]
                    resources = entry["resources"] + [entry["archive"]]
                    self.assertEqual(
                        len(payload),
                        sum(map(len, contents)) - (shared if compact else 0),
                    )
                    for descriptor, expected in zip(resources, contents):
                        size = descriptor["size"]
                        count = descriptor.get("originalSuffixBytes", 0)
                        offset = descriptor["offset"]
                        data = payload[offset : offset + size - count]
                        if count:
                            archive = entry["archive"]
                            end = archive["offset"] + archive["size"]
                            data += payload[end - count : end]
                        self.assertEqual(
                            hashlib.sha256(data).hexdigest(), descriptor["sha256"]
                        )
                        self.assertEqual(data, expected)


if __name__ == "__main__":
    unittest.main()
