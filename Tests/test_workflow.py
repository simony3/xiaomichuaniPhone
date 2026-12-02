"""Focused regression checks for workspace scanning, source clocks and resume accounting."""

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "bridge"))
import prepare
import workflow


class Workflows(unittest.TestCase):
    def test_original_and_gallery_clock_policies(self):
        row = {"path": "Camera/a.jpg", "kind": "images", "taken_ms": 1704067200000}
        tags = {"DateTimeOriginal": "2024:01:02 08:00:00"}
        exif, _, notes = prepare.timed(row, tags, None, zone="Asia/Shanghai")
        gallery, _, _ = prepare.timed(
            row, tags, None, policy="gallery", zone="Asia/Shanghai"
        )
        self.assertEqual(exif - gallery, 86400)
        self.assertTrue(notes)
        with self.assertRaises(prepare.Review):
            prepare.timed(row, tags, None, policy="review", zone="Asia/Shanghai")

    def test_scan_excludes_hidden_and_private_directories(self):
        with tempfile.TemporaryDirectory() as temp:
            p = Path(temp)
            for name in ("Camera", "secretAlbum", ".thumbnails"):
                (p / name).mkdir()
                (p / name / "a.jpg").write_bytes(b"fixture")
            self.assertEqual(
                [x["path"] for x in workflow.folder_rows(p)], ["Camera/a.jpg"]
            )


if __name__ == "__main__":
    unittest.main()
