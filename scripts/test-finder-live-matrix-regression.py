#!/usr/bin/env python3
"""Synthetic verification regression; no actual File Provider writes or calls."""
import importlib.util
import json
import pathlib
import shutil
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("matrix", pathlib.Path(__file__).with_name("test-finder-live-matrix.py"))
matrix = importlib.util.module_from_spec(spec)
spec.loader.exec_module(matrix)


class MatrixTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = pathlib.Path(self.tmp.name)
        self.root = self.base / "CD-matrix-test"
        self.manifest_path = self.base / "manifest.json"
        self.data = matrix.expected_manifest("WebDAV", "CD-matrix-test")
        matrix.prepare(self.root, self.manifest_path, self.data)
        self.ids = {rel: f"id-{i}" for i, rel in enumerate(sorted(set(self.data["files"]) | set(matrix.directory_paths(self.data["files"]))))}
        self.patcher = patch.object(matrix.diag, "evaluate", side_effect=self.evaluate)
        self.patcher.start()
        self.addCleanup(self.patcher.stop)
        self.evidence = matrix.verify(self.root, self.data, "source")
        self.assertTrue(self.evidence["passed"])
        self.baseline = self.evidence["observations"]

    def evaluate(self, path):
        rel = str(path.relative_to(self.root))
        if not path.exists():
            raise FileNotFoundError(rel)
        return {"confirmed": True, "itemIdentifier": self.ids[rel]}

    def shift(self, mode, copy=False):
        old_ids = dict(self.ids)
        for group in matrix.GROUPS:
            source = self.root / group / "source"
            for p in list(source.iterdir()):
                dst = (self.root / matrix.destination(str(p.relative_to(self.root)), mode))
                if copy:
                    shutil.copytree(p, dst) if p.is_dir() else shutil.copyfile(p, dst)
                else:
                    p.rename(dst)
        for old, ident in old_ids.items():
            self.ids[matrix.destination(old, mode)] = ident + "-copy" if copy else ident

    def remote(self, mode):
        a = self.base / "before.json"
        b = self.base / "after.json"
        c = self.base / "plan.json"
        row = {"size": 42, "sha256": "a" * 64}
        before = {"objects": {"d/old": row, "d/untouched": row}}
        after = {"objects": {"d/untouched": row}}
        if mode == "rename":
            after["objects"]["d/new"] = row
            plan = {"moves": {"d/old": "d/new"}}
        else:
            plan = {"removed": ["d/old"]}
        for path, content in ((a, before), (b, after), (c, plan)):
            path.write_text(json.dumps(content))
        return a, b, c

    def test_unperformed_operation_not_passed(self):
        for mode in ("copy", "move", "rename", "delete"):
            self.assertFalse(matrix.verify(self.root, self.data, mode, baseline=self.baseline)["passed"])

    def test_copy_distinct_identity_and_no_target_ignore(self):
        self.assertNotEqual(matrix.DEST, "target")
        self.shift("copy", copy=True)
        self.assertTrue(matrix.verify(self.root, self.data, "copy", baseline=self.baseline)["passed"])
        first = next(iter(self.ids))
        self.ids[matrix.destination(first, "copy")] = self.ids[first]
        self.assertFalse(matrix.verify(self.root, self.data, "copy", baseline=self.baseline)["passed"])

    def test_move_retains_identity_and_cold_failure_prevents_reads(self):
        self.shift("move")
        self.assertTrue(matrix.verify(self.root, self.data, "move", baseline=self.baseline)["passed"])
        with patch.object(matrix, "digest", side_effect=AssertionError("Must not read on failed cold proof")):
            result = matrix.verify(self.root, self.data, "move", cold=True, baseline=self.baseline)
        self.assertFalse(result["passed"])

    def test_rename_requires_remote_and_checks_unrelated_change(self):
        self.shift("rename")
        self.assertFalse(matrix.verify(self.root, self.data, "rename", baseline=self.baseline)["passed"])
        evidence = self.remote("rename")
        self.assertTrue(matrix.verify(self.root, self.data, "rename", baseline=self.baseline, remote=evidence)["passed"])
        evidence[1].write_text('{"objects":{}}')
        self.assertFalse(matrix.verify(self.root, self.data, "rename", baseline=self.baseline, remote=evidence)["passed"])

    def test_delete_requires_remote_and_fixture_scaffold(self):
        for group in matrix.GROUPS:
            for p in (self.root / group / "source").iterdir():
                shutil.rmtree(p) if p.is_dir() else p.unlink()
        self.assertFalse(matrix.verify(self.root, self.data, "delete", baseline=self.baseline)["passed"])
        evidence = self.remote("delete")
        self.assertTrue(matrix.verify(self.root, self.data, "delete", baseline=self.baseline, remote=evidence)["passed"])
        shutil.rmtree(self.root / "files")
        self.assertFalse(matrix.verify(self.root, self.data, "delete", baseline=self.baseline, remote=evidence)["passed"])

    def test_manifest_rejects_legacy_or_wrong_run(self):
        self.assertEqual(matrix.load_manifest(self.manifest_path, "WebDAV", "CD-matrix-test"), self.data)
        with self.assertRaises(ValueError):
            matrix.load_manifest(self.manifest_path, "WebDAV", "CD-matrix-other")


if __name__ == "__main__":
    unittest.main()
