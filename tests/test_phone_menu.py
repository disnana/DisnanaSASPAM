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
HOST = "server.tail-test.ts.net"
ROUTE = {"TCP": {"443": {"HTTPS": True}}, "Web": {HOST+":443": {"Handlers": {"/": {"Proxy": admin.TARGET}}}}}


class PhoneMenu(unittest.TestCase):
    def test_conflicting_routes_and_funnel_never_overwritten(self):
        self.assertTrue(admin.serve_needed({}, HOST))
        self.assertFalse(admin.serve_needed(ROUTE, HOST))
        for conf in [{"TCP": {"443": {}}}, {"Web": {HOST+":443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:3000"}}}}},
                     {"AllowFunnel": {HOST+":443": True}}, {"Web": {"other:443": {}}}]:
            with self.assertRaises(ValueError):
                admin.serve_needed(conf, HOST)

    def test_approved_serve_config_is_idempotent(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(admin, "ENV", Path(tmp)/"mobile.env"), \
                patch.object(admin.shutil, "which", return_value="/usr/bin/tailscale"), \
                patch.object(admin.subprocess, "run") as systemctl, patch.object(admin, "run") as run, \
                patch("builtins.input", return_value="yes"):
            systemctl.return_value.returncode = 0
            state = json.dumps({"BackendState":"Running","Self":{"DNSName":HOST+"."}})
            run.side_effect = [state, "{}", None, json.dumps(ROUTE), state, json.dumps(ROUTE)]
            admin.configure()
            self.assertEqual(admin.ENV.read_text(), "SASPAM_RP_ID="+HOST+"\n")
            admin.configure()
            self.assertEqual(sum("--bg" in c.args for c in run.call_args_list), 1)
            admin.ENV.write_text("SASPAM_RP_ID=old.example.org\n")
            run.side_effect = [state]
            with self.assertRaises(ValueError):
                admin.configure()
            self.assertEqual(admin.current(),"old.example.org")

    def test_invalid_hostname_is_rejected(self):
        for name in ("https://a.ts.net", "a.ts.net:443", "a.ts.net\nANOTHER=1", "127.0.0.1", "a..ts.net"):
            with self.assertRaises(ValueError):
                admin.hostname(name)
