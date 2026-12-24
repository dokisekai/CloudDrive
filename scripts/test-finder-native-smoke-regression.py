#!/usr/bin/env python3
"""Pure evidence regressions for the native Finder smoke; no storage access."""
import copy
import importlib.util
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("native_smoke", Path(__file__).with_name("test-finder-native-smoke.py"))
smoke = importlib.util.module_from_spec(spec)
spec.loader.exec_module(smoke)


class NativeSmokeEvidence(unittest.TestCase):
    def setUp(self):
        self.m = smoke.manifest("CloudDrive-CD-Live-NFS-MBP", "E322CBDB-C53B-4213-964A-2881A0080185",
                                "CD-operation-matrix-gui-regression")
        self.history = {}
        inv = {"objects": {"unrelated": {"sha256": "keep", "size": 1}}, "duplicateDirectoryPointers": []}
        self.history["prepare"] = {"manifest": self.m, "phase": "prepare", "inventory": inv}
        prior = self.history["prepare"]
        for phase in smoke.PHASES:
            fs, ds = smoke.expected(self.m, phase)
            states = {}
            for rel in set(fs)|ds|{""}:
                prev = "Origin/" + rel.removeprefix("MoveBox/") if phase == "moved" and rel.startswith("MoveBox/") else rel
                states[rel] = copy.deepcopy(prior.get("states", {}).get(prev, {"itemIdentifier": "id:" + rel, "confirmed": True}))
            inv = copy.deepcopy(prior["inventory"])
            objects = inv["objects"]
            if phase == "baseline":
                for i in range(16): objects[f"original-{i}"] = {"sha256": f"original-{i}", "size": 1}
            elif phase == "copied":
                for i in range(8): objects[f"copy-{i}"] = {"sha256": f"copy-{i}", "size": 1}
            elif phase == "moved":
                for i in range(2): objects[f"moved-{i}"] = objects.pop(f"original-{i}")
            elif phase == "deleted":
                for i in range(8): del objects[f"copy-{i}"]
            self.history[phase] = {"phase": phase, "manifest": self.m, "passed": True,
                                   "states": states, "inventory": inv}
            prior = self.history[phase]

    def errors(self, phase, prior=None, current=None):
        i = smoke.PHASES.index(phase)
        previous = self.history["prepare" if i == 0 else smoke.PHASES[i-1]] if prior is None else prior
        now = self.history[phase] if current is None else current
        return smoke.transition_errors(phase, self.m, previous, now["states"], now["inventory"])

    def test_exact_full_chain(self):
        for phase in smoke.PHASES:
            with self.subTest(phase=phase): self.assertEqual(self.errors(phase), [])

    def test_wrong_manifest(self):
        prior = copy.deepcopy(self.history["baseline"])
        prior["manifest"]["domain"] = "different"
        self.assertTrue(self.errors("copied", prior=prior))

    def test_missing_or_failed_prior(self):
        prior = copy.deepcopy(self.history["baseline"])
        prior["passed"] = False
        self.assertTrue(self.errors("copied", prior=prior))
        self.assertTrue(self.errors("copied", prior=self.history["prepare"]))

    def test_missing_current_identity(self):
        now = copy.deepcopy(self.history["copied"])
        del now["states"]["CopyBox/a.bin"]
        self.assertTrue(self.errors("copied", current=now))

    def test_unconfirmed_current_identity(self):
        now = copy.deepcopy(self.history["copied"])
        now["states"]["CopyBox/a.bin"]["confirmed"] = False
        self.assertTrue(self.errors("copied", current=now))

    def test_missing_previous_identity(self):
        prior = copy.deepcopy(self.history["moved"])
        del prior["states"]["CopyBox/a.bin"]
        self.assertTrue(self.errors("deleted", prior=prior))

    def test_duplicate_copy_identity(self):
        now = copy.deepcopy(self.history["copied"])
        now["states"]["CopyBox/a.bin"] = now["states"]["Origin/a.bin"]
        self.assertTrue(self.errors("copied", current=now))

    def test_moved_identity_changed(self):
        now = copy.deepcopy(self.history["moved"])
        now["states"]["MoveBox/a.bin"]["itemIdentifier"] = "replacement"
        self.assertTrue(self.errors("moved", current=now))

    def test_moved_ciphertext_changed(self):
        now = copy.deepcopy(self.history["moved"])
        now["inventory"]["objects"]["moved-0"]["sha256"] = "changed"
        self.assertTrue(self.errors("moved", current=now))

    def test_unrelated_ciphertext_changed(self):
        now = copy.deepcopy(self.history["copied"])
        now["inventory"]["objects"]["unrelated"]["sha256"] = "changed"
        self.assertTrue(self.errors("copied", current=now))

    def test_one_residual_ciphertext_blocks_delete(self):
        now = copy.deepcopy(self.history["deleted"])
        now["inventory"]["objects"]["copy-7"] = self.history["moved"]["inventory"]["objects"]["copy-7"]
        self.assertTrue(self.errors("deleted", current=now))

    def test_unexpected_mutation_during_eviction(self):
        now = copy.deepcopy(self.history["evicted"])
        del now["inventory"]["objects"]["unrelated"]
        self.assertTrue(self.errors("evicted", current=now))

    def test_unexpected_mutation_during_cold_read(self):
        now = copy.deepcopy(self.history["cold-read"])
        now["inventory"]["objects"]["new"] = {"sha256": "new", "size": 1}
        self.assertTrue(self.errors("cold-read", current=now))

    def test_duplicate_directory_pointer_blocks_acceptance(self):
        now = copy.deepcopy(self.history["copied"])
        now["inventory"]["duplicateDirectoryPointers"] = ["duplicate"]
        self.assertTrue(self.errors("copied", current=now))


if __name__ == "__main__":
    unittest.main(verbosity=2)
