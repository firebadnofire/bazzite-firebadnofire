#!/usr/bin/env python3
import datetime as dt
import importlib.util
import json
import pathlib
import unittest


SOURCE = pathlib.Path(__file__).resolve().parents[1] / "orphan-inventory.py"
SPEC = importlib.util.spec_from_file_location("orphan_inventory", SOURCE)
module = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(module)

NOW = dt.datetime(2026, 12, 31, tzinfo=dt.timezone.utc)
OLD = "2026-12-01T00:00:00.123456789Z"
CID = "a" * 64
IID = "sha256:" + "b" * 64
REF = "localhost/bazzite-firebadnofire:ci-978-1"
PROOF = {"repo": module.BAZZITE, "run_id": 978, "task": 3099, "daemon": "dind"}
RECORD = {"status": "failure", "stopped": OLD, "commit_sha": "commit"}
JOB = {"status": "failure", "attempt": 1}


class FakeDocker:
    daemon = "dind"

    def __init__(self):
        self.active = ["", ""]
        self.mount = "/workspace/" + module.BAZZITE
        self.state = "exited"
        self.finished = OLD
        self.protected = ""
        self.tags = [REF]
        self.digests = ["localhost/bazzite-firebadnofire@" + IID]
        self.dependents = ""
        self.revision = "commit"
        self.lease = "gc-lock|true"

    def __call__(self, *args):
        def fields(*values):
            return "\t".join(json.dumps(value) for value in values)

        if args[:1] == ("info",):
            return "daemon"
        if args[:2] == ("ps", "--format"):
            return self.active.pop(0)
        if args[:2] == ("volume", "inspect"):
            return self.lease
        if args[:3] == ("ps", "-a", "--filter"):
            return self.dependents
        if args[:2] == ("ps", "-a"):
            return f"{CID}\tFORGEJO-ACTIONS-TASK-3099_WORKFLOW-aabb_JOB-image"
        if args[:2] == ("container", "inspect"):
            return fields(CID, self.state, self.finished, 42,
                          [{"Destination": self.mount, "Type": "volume", "Name": "retained"}],
                          self.protected)
        if args[:2] == ("image", "inspect"):
            return fields(IID, OLD, 56, self.tags, self.digests, "https://pubcode.archuser.org/" + module.BAZZITE,
                          self.revision, self.protected)
        raise AssertionError(f"Unexpected or mutating Docker command: {args}")


class InventoryTests(unittest.TestCase):
    def plan(self, docker, proof=PROOF, record=RECORD, job=JOB):
        return module.inventory(docker, [proof], verify=lambda _: (record, job), now=NOW)

    def test_terminal_container_reports_volume_as_retained(self):
        result = self.plan(FakeDocker())
        self.assertEqual(result["mode"], "inventory-only")
        self.assertEqual(result["candidates"][0]["id"], CID)
        self.assertEqual(result["candidates"][0]["retained_volumes"], ["retained"])

    def test_active_work_at_either_boundary_blocks_inventory(self):
        for states in (["running", ""], ["", "started-during-inventory"]):
            docker = FakeDocker()
            docker.active = states
            with self.subTest(states=states):
                self.assertEqual(self.plan(docker)["candidates"], [])

    def test_task_that_is_active_or_young_or_has_wrong_workspace_is_held(self):
        for prop, value in (("mount", "/workspace/another/project"), ("state", "running"),
                            ("finished", "2026-12-30T00:00:00Z"), ("protected", "true")):
            docker = FakeDocker()
            setattr(docker, prop, value)
            with self.subTest(prop=prop):
                self.assertEqual(self.plan(docker)["candidates"], [])
        self.assertFalse(self.plan(FakeDocker(), job={"status": "running"})["candidates"])

    def test_only_exact_tag_without_a_consumer_or_alias_is_reported(self):
        proof = dict(PROOF, image=REF)
        self.assertEqual(self.plan(FakeDocker(), proof)["candidates"][0]["id"], IID)
        for prop, value in (("dependents", CID), ("tags", [REF, "published:stable"]),
                            ("digests", ["registry.example/bazzite@" + IID]),
                            ("revision", "unrelated"), ("protected", "true")):
            docker = FakeDocker()
            setattr(docker, prop, value)
            with self.subTest(prop=prop):
                self.assertFalse(self.plan(docker, proof)["candidates"])
        self.assertFalse(self.plan(FakeDocker(), proof, job=dict(JOB, attempt=2))["candidates"])

    def test_missing_authoritative_record_fails_closed(self):
        def missing(_):
            raise OSError("unavailable")
        report = module.inventory(FakeDocker(), [PROOF], verify=missing, now=NOW)
        self.assertFalse(report["candidates"])
        self.assertIn("verification unavailable", report["held"][0]["reason"])

    def test_mismatched_lease_fails_closed(self):
        docker = FakeDocker()
        docker.lease = "gc-lock|false"
        result = self.plan(docker)
        self.assertFalse(result["candidates"])
        self.assertEqual(result["lease"], "unverified")


if __name__ == "__main__":
    unittest.main()
