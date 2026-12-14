"""Samba and wsdd are reloaded, never restarted, from inside the container.

A restart's stop half cannot cross this container's user namespace, so each
restart left the old daemon running beside the new one. By 2026-12-14 five
nmbd processes were answering :137 and Windows could no longer open
\\\\ORION-NAS, although SMB over the address still worked. These tests hold the
verbs that fixed it.

    python3 -m unittest discover -s server/tests -v
"""

import importlib.util
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

API_PATH = Path(__file__).resolve().parents[1] / "orion-api.py"


def load_api(root):
    os.environ["ORION_ROOT"] = str(root)
    spec = importlib.util.spec_from_file_location(
        "orion_api_samba_under_test", API_PATH
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class ApplyTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name) / "storage"
        self.root.mkdir()
        self.api = load_api(self.root)
        self.api.samba_installed = lambda: True
        self.api.load_spaces = lambda: []
        self.api.which = lambda _binary: True

    def tearDown(self):
        self.temporary.cleanup()

    def script(self, call):
        with mock.patch.object(self.api, "run_root") as run_root:
            call()
        self.assertEqual(run_root.call_count, 1)
        return run_root.call_args[0][0]

    def test_a_share_change_reloads_nmbd_instead_of_restarting_it(self):
        script = self.script(self.api.apply_smb_conf)
        self.assertIn("smbcontrol nmbd reload-config", script)
        self.assertNotIn("try-restart nmbd", script)
        self.assertNotIn("restart nmbd", script)

    def test_an_unchanged_wsdd_unit_is_left_running(self):
        script = self.script(self.api.apply_wsd)
        self.assertIn("cmp -s", script)
        self.assertNotIn("\nsystemctl restart wsdd.service\n", script)


if __name__ == "__main__":
    unittest.main()
