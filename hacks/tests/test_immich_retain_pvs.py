"""Exercise the PV protection script without cluster access."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "immich-retain-pvs.sh"
MOCK_KUBECTL = r'''#!/usr/bin/env python3
import copy, json, os, sys
from pathlib import Path

args = sys.argv[1:]
root = Path(os.environ["MOCK_CLUSTER"])
with (root / "calls.jsonl").open("a") as log:
    log.write(json.dumps(args) + "\n")
state = json.loads((root / "state.json").read_text())
if "get" in args:
    index = args.index("get")
    kind, name = args[index + 1:index + 3]
    obj = state[kind][name]
    if kind == "pvc":
        assert args[args.index("-n") + 1] == obj["metadata"]["namespace"]
    print(json.dumps(obj))
elif "patch" in args:
    index = args.index("patch")
    assert args[index + 1] == "pv"
    name = args[index + 2]
    if os.environ.get("FAIL_PATCH") == name:
        sys.exit("simulated API patch failure")
    obj = copy.deepcopy(state["pv"][name])
    if os.environ.get("RACE_BINDING") == name:
        obj["spec"]["claimRef"]["uid"] = "replacement-claim"
    patch = json.loads(Path(args[args.index("--patch-file") + 1]).read_text())
    for operation in patch:
        target = obj
        parts = operation["path"].strip("/").split("/")
        for part in parts[:-1]:
            target = target[part]
        if operation["op"] == "test":
            if target[parts[-1]] != operation["value"]:
                sys.exit("simulated JSON Patch test failure")
        else:
            assert operation["op"] == "replace"
            assert operation["path"] == "/spec/persistentVolumeReclaimPolicy"
            target[parts[-1]] = operation["value"]
    if "--dry-run=server" not in args:
        state["pv"][name] = obj
        (root / "state.json").write_text(json.dumps(state))
    print(json.dumps(obj))
else:
    sys.exit("unexpected kubectl call")
'''


class RetainPVsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        binary = self.root / "kubectl"
        binary.write_text(MOCK_KUBECTL)
        binary.chmod(0o755)
        self.env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}",
                        MOCK_CLUSTER=str(self.root))
        state = {"pvc": {}, "pv": {}}
        for namespace, name in [("default", "immich-machine-learning-cache"),
                                ("databases", "cnpg-immich-1")]:
            pv_name = f"pv-{name}"
            uid = f"uid-{name}"
            state["pvc"][name] = {
                "metadata": {"name": name, "namespace": namespace, "uid": uid},
                "spec": {"volumeName": pv_name, "storageClassName": "longhorn"},
                "status": {"phase": "Bound"},
            }
            state["pv"][pv_name] = {
                "metadata": {"name": pv_name, "uid": f"uid-{pv_name}"},
                "spec": {
                    "persistentVolumeReclaimPolicy": "Delete",
                    "claimRef": {"name": name, "namespace": namespace, "uid": uid},
                    "csi": {"driver": "driver.longhorn.io", "volumeHandle": pv_name},
                    "storageClassName": "longhorn",
                    "capacity": {"storage": "10Gi"},
                },
                "status": {"phase": "Bound"},
            }
        self.save(state)

    def save(self, state):
        (self.root / "state.json").write_text(json.dumps(state))

    def state(self):
        return json.loads((self.root / "state.json").read_text())

    def run_script(self, *args, explicit_target=True):
        target = ["--context", "test-context", "--kubeconfig", "test-config"]
        return subprocess.run(
            ["bash", str(SCRIPT), *(target if explicit_target else []), *args],
            env=self.env, text=True, capture_output=True,
        )

    def calls(self):
        path = self.root / "calls.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def test_explicit_target_is_required(self):
        self.assertNotEqual(self.run_script(explicit_target=False).returncode, 0)
        self.assertEqual(self.calls(), [])

    def test_default_dry_run_preserves_both_volumes(self):
        before = self.state()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.state(), before)
        patches = [call for call in self.calls() if "patch" in call]
        self.assertEqual(len(patches), 2)
        self.assertTrue(all("--dry-run=server" in call for call in patches))
        self.assertTrue(all(call[:4] == ["--context", "test-context", "--kubeconfig", "test-config"]
                            for call in self.calls()))

    def test_apply_changes_only_the_policies_and_can_repeat(self):
        expected = self.state()
        for pv in expected["pv"].values():
            pv["spec"]["persistentVolumeReclaimPolicy"] = "Retain"
        for _ in range(2):
            result = self.run_script("--apply")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(self.state(), expected)

    def test_second_binding_mismatch_prevents_all_patches(self):
        state = self.state()
        state["pv"]["pv-cnpg-immich-1"]["spec"]["claimRef"]["uid"] = "wrong-uid"
        self.save(state)
        self.assertNotEqual(self.run_script("--apply").returncode, 0)
        self.assertFalse(any("patch" in call for call in self.calls()))
        self.assertEqual(self.state(), state)

    def test_binding_race_is_rejected_by_patch_tests(self):
        before = self.state()
        self.env["RACE_BINDING"] = "pv-immich-machine-learning-cache"
        result = self.run_script("--apply")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("JSON Patch test failure", result.stderr)
        self.assertEqual(len([call for call in self.calls() if "patch" in call]), 1)
        self.assertEqual(self.state(), before)

    def test_partial_failure_reports_the_saved_change(self):
        self.env["FAIL_PATCH"] = "pv-cnpg-immich-1"
        result = self.run_script("--apply")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Saved Retain policy on: pv-immich-machine-learning-cache", result.stderr)
        self.assertEqual(self.state()["pv"]["pv-immich-machine-learning-cache"]["spec"]
                         ["persistentVolumeReclaimPolicy"], "Retain")
        self.assertEqual(self.state()["pv"]["pv-cnpg-immich-1"]["spec"]
                         ["persistentVolumeReclaimPolicy"], "Delete")


if __name__ == "__main__":
    unittest.main()
