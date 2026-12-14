"""One volume per filesystem, not one per mount path.

The desktop sums the pools in /api/state, so a data volume bind-mounted from
the same LVM root as / was counted twice: 188.6 GB of 909.8 GB instead of the
real 94.3 GB of 454.9 GB. The dedupe was patched into the live API by hand
once, and the next deploy overwrote it because nothing in the repo carried it.
This test is what keeps it committed.

    python3 -m unittest discover -s server/tests -v
"""

import importlib.util
import os
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

API_PATH = Path(__file__).resolve().parents[1] / "orion-api.py"
ROOT_DEV = 64512
DATA_DEV = 64768
USAGE = SimpleNamespace(used=101257797632, total=488420507648, free=366177988608)


def load_api(root):
    os.environ["ORION_ROOT"] = str(root)
    spec = importlib.util.spec_from_file_location(
        "orion_api_storage_under_test", API_PATH
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class StorageFactsTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name) / "storage"
        self.root.mkdir()
        self.api = load_api(self.root)

    def tearDown(self):
        self.temporary.cleanup()

    def storage_facts(self, root_dev=ROOT_DEV, data_dev=ROOT_DEV):
        real_stat = os.stat

        def fake_stat(path, *args, **kwargs):
            mount = str(path)
            if mount == "/":
                return SimpleNamespace(st_dev=root_dev)
            if mount == str(self.root):
                return SimpleNamespace(st_dev=data_dev)
            return real_stat(path, *args, **kwargs)

        with mock.patch.object(
            self.api.shutil, "disk_usage", return_value=USAGE
        ), mock.patch.object(self.api.os, "stat", side_effect=fake_stat):
            return self.api.storage_facts()

    def test_a_data_root_on_the_same_filesystem_is_one_volume(self):
        facts = self.storage_facts()
        self.assertEqual(len(facts["pools"]), 1)
        pool = facts["pools"][0]
        self.assertEqual(pool["name"], "System")
        self.assertEqual(pool["usedBytes"], USAGE.used)
        self.assertEqual(pool["totalBytes"], USAGE.total)

    def test_a_separate_data_volume_is_still_its_own_pool(self):
        facts = self.storage_facts(data_dev=DATA_DEV)
        self.assertEqual(
            [(pool["name"], pool["mount"]) for pool in facts["pools"]],
            [("System", "/"), ("Files", str(self.root))],
        )


if __name__ == "__main__":
    unittest.main()
