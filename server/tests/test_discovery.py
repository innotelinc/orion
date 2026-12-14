"""Discovery must reload a running publication, never restart it.

Inside this unprivileged container a stop signal cannot cross the user
namespace, so `systemctl restart avahi-daemon` fails the unit while the old
daemon keeps the D-Bus name; the next start exits 255 and the box reports a
failed mDNS service that is actually publishing. The reload-only version had
been patched into the live API by hand and was overwritten by a deploy, so it
is pinned here.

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
        "orion_api_discovery_under_test", API_PATH
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class DiscoveryTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name) / "storage"
        self.root.mkdir()
        self.api = load_api(self.root)
        self.api.avahi_installed = lambda: True
        self.api.render_avahi_service = lambda: "[server]"

    def tearDown(self):
        self.temporary.cleanup()

    def apply(self):
        with mock.patch.object(self.api, "run_root") as run_root:
            self.api.apply_discovery()
        self.assertEqual(run_root.call_count, 1)
        return run_root.call_args[0][0]

    def test_a_running_daemon_is_reloaded_not_restarted(self):
        script = self.apply()
        self.assertIn("pgrep -x avahi-daemon", script)
        self.assertIn("avahi-daemon --reload", script)
        self.assertNotIn("systemctl restart avahi-daemon", script)

    def test_nothing_running_is_started(self):
        script = self.apply()
        self.assertIn("systemctl start avahi-daemon.service", script)


if __name__ == "__main__":
    unittest.main()
