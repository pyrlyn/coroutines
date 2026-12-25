"""Check the generator against isolated copies of actual workflow sources."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("spindle_render", ROOT / "render.py")
assert SPEC and SPEC.loader
render = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(render)


class RenderTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        source = Path(temporary.name) / "ci"
        source.mkdir()
        for path in ROOT.glob("*.cue"):
            shutil.copyfile(path, source / path.name)
        self.output = Path(temporary.name) / "workflows"
        self.output.mkdir()
        self.enterContext(patch.object(render, "SOURCE", source))
        self.enterContext(patch.object(render, "OUTPUT", self.output))

    def generate(self, *args):
        with patch.object(sys, "argv", ["render.py", *args]):
            return render.main()

    def snapshots(self):
        return {path.name: path.read_bytes() for path in self.output.iterdir()}

    def test_real_cue_generation_matches_committed_and_repairs_drift(self):
        self.assertEqual(self.generate(), 0)
        expected = {path.name: path.read_bytes()
                    for path in (ROOT.parent / "workflows").glob("*.yml")}
        self.assertEqual(self.snapshots(), expected)
        self.assertEqual(len(expected), 4)
        self.assertEqual(self.generate("--check"), 0)
        self.assertEqual(self.generate(), 0)
        self.assertEqual(self.snapshots(), expected)
        self.output.joinpath("ci.yml").write_bytes(b"drift\n")
        self.output.joinpath("sonarcloud.yml").unlink()
        drifted = self.snapshots()
        self.assertEqual(self.generate("--check"), 1)
        self.assertEqual(self.snapshots(), drifted)
        self.assertEqual(self.generate(), 0)
        self.assertEqual(self.snapshots(), expected)

    def test_unmanaged_yaml_is_never_changed(self):
        self.output.joinpath("extra.yaml").write_bytes(b"unmanaged\n")
        before = self.snapshots()
        self.assertEqual(self.generate("--check"), 1)
        self.assertEqual(self.generate(), 1)
        self.assertEqual(self.snapshots(), before)

    def test_version_mismatch_fails_before_writing(self):
        with patch.object(render, "export", return_value=b'"v0.0.0"'):
            self.assertEqual(self.generate(), 1)
        self.assertEqual(self.snapshots(), {})

    def test_empty_or_unsafe_inventory_fails_before_writing(self):
        version = render.export("cueVersion", "json")
        for inventory in (b"{}", b'{"../escape.yml": {}}'):
            with self.subTest(inventory=inventory), patch.object(
                render, "export", side_effect=[version, inventory]
            ):
                self.assertEqual(self.generate(), 1)
                self.assertEqual(self.snapshots(), {})

    def test_issue_comment_annotation_requires_unique_marker(self):
        version = render.export("cueVersion", "json")
        for yaml in (b"name: no marker\n", b"  issue_comment:\n  issue_comment:\n"):
            with self.subTest(yaml=yaml), patch.object(
                render, "export", side_effect=[version, b'{"ci-command.yml": {}}', yaml]
            ):
                self.assertEqual(self.generate(), 1)
                self.assertEqual(self.snapshots(), {})

    def test_cli_check_and_failure_exit_codes(self):
        with patch.object(sys, "argv", ["render.py", "--check"]), self.assertRaises(
            SystemExit
        ) as result:
            runpy.run_path(str(ROOT / "render.py"), run_name="__main__")
        self.assertEqual(result.exception.code, 0)
        with patch.object(sys, "argv", ["render.py", "--check"]), patch.object(
            subprocess, "check_output", side_effect=subprocess.CalledProcessError(1, ["cue"])
        ), self.assertRaises(SystemExit) as result:
            runpy.run_path(str(ROOT / "render.py"), run_name="__main__")
        self.assertEqual(result.exception.code, 1)
