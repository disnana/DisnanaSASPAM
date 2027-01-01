import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SOURCE = Path(__file__).resolve().parents[1] / "crates/saspam-cli/src/phone_admin.py"
spec = importlib.util.spec_from_file_location("phone_admin", SOURCE)
admin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(admin)

class PhoneMenu(unittest.TestCase):
    def test_native_setup(self):
        from unittest.mock import Mock
        import subprocess
        original = subprocess.run
        with tempfile.TemporaryDirectory() as tmp, patch.multiple(admin, ENV=Path(tmp)/"mobile.env", DIRECT=Path(tmp)/"native"), \
                patch.object(admin.shutil, "which", return_value="/usr/bin/tailscale"), \
                patch.object(admin, "addresses", return_value=["100.66.20.1"]), patch("builtins.input",return_value="yes"):
            routes = {"TCP":{"443":{}}}
            def fake(args,**kwargs):
                if args[0]=="systemctl":
                    return Mock(returncode=int(args[-1]!="tailscaled"))
                if args[0]=="tailscale":
                    return Mock(stdout=json.dumps(routes if args[1]=="serve" else {"BackendState":"Running"}))
                return original(args,**kwargs)
            with patch.object(admin.subprocess,"run",side_effect=fake):
                with self.assertRaises(ValueError): admin.configure()
                self.assertFalse(admin.ENV.exists())
                routes.clear()
                admin.configure()
                before = admin.ENV.read_text()
                self.assertIn("SASPAM_IP=100.66.20.1",before)
                self.assertIn("SASPAM_PIN=",before)
                admin.configure()
                self.assertEqual(before,admin.ENV.read_text())
