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

    def test_confirm_accepts_short_answers(self):
        for answer in ["y", "Y", "YES", " yes "]:
            with patch("builtins.input", return_value=answer):
                admin.confirm("確認", "Confirm")
        for answer in ["n", "N", "no", "", "yesterday"]:
            with patch("builtins.input", return_value=answer), self.assertRaises(SystemExit):
                admin.confirm("確認", "Confirm")

    def test_legacy_serve(self):
        host = "node.example.ts.net"
        route = {"TCP":{"443":{"HTTPS":True},"8443":{"HTTPS":True}},
                 "Web":{host+":443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8786"}}}}}
        self.assertTrue(admin.check_serve(route,host))
        for extra in [{"AllowFunnel":{host+":443":True}}, {"Foreground":{"x":{}}},
                      {"TCP":{"443":{"TCPForward":"localhost:22"}}},
                      {"Web":{host+":443":{"Handlers":{"/":{"Proxy":"http://localhost:9999"}}}}},
                      {"Web":{**route["Web"],"other:443":{}}}]:
            with self.assertRaises(ValueError):
                admin.check_serve({**route,**extra},host)
        with self.assertRaises(ValueError):
            admin.check_serve(route,"other")
        with patch.object(admin,"run") as run, patch("builtins.input",return_value="no"):
            with self.assertRaises(SystemExit):
                admin.release_legacy_route(route)
            run.assert_not_called()
        with patch.object(admin,"run") as run, patch("builtins.input",return_value="yes"), \
                patch.object(admin,"serve_status",side_effect=[{},route,{"TCP":{"8443":{"HTTPS":True}}}]):
            with self.assertRaises(ValueError):
                admin.release_legacy_route(route)
            run.assert_not_called()
            admin.release_legacy_route(route)
            run.assert_called_once_with("tailscale","serve","--https=443","off")
