"""Exercise actual ES256/WebAuthn verification with generated test credentials."""
import hashlib
import tempfile
import time
import unittest
from unittest.mock import patch
from pathlib import Path

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from fido2.cose import ES256
from fido2.webauthn import AttestationObject, AttestedCredentialData, AuthenticatorData, CollectedClientData

from verifier import Registry, b64, digest

RP = "approval.example.com"
ORIGIN = "https://" + RP
RP_HASH = hashlib.sha256(RP.encode()).digest()
UV = AuthenticatorData.FLAG.UP | AuthenticatorData.FLAG.UV


def sign(key, data):
    return key.sign(data, ec.ECDSA(hashes.SHA256()))


class MobileVerification(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.registry = Registry(Path(self.tmp.name) / "pairs.sqlite3", RP)
        self.request = {
            "request_id": "real-ssh-connection", "server_name": "試験機",
            "user": "ubuntu", "remote_host": "192.0.2.7",
            "expires_unix": int(time.time()) + 60, "status": "pending",
        }

    def enroll(self, actor="alice", users=("ubuntu",), activate=True):
        invite = self.registry.invite(actor, users)
        pair = invite["pair_id"]
        device = ec.generate_private_key(ec.SECP256R1())
        security_key = ec.generate_private_key(ec.SECP256R1())
        public = b64(device.public_key().public_bytes(serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint))
        token = hashlib.sha256(pair.encode()).digest()
        token_hash = b64(hashlib.sha256(token).digest())
        challenge = digest("saspam-enroll-v1", ORIGIN, pair, invite["ticket"], public, token_hash)
        credential = AttestedCredentialData.create(bytes(16), pair.encode(), ES256.from_cryptography_key(security_key.public_key()))
        auth = AuthenticatorData.create(RP_HASH, UV | AuthenticatorData.FLAG.AT, 0, credential)
        attestation = AttestationObject.create("none", auth, {})
        client = CollectedClientData.create("webauthn.create", challenge, ORIGIN)
        credential_id = b64(credential.credential_id)
        body = {
            "pair_id": pair, "ticket": invite["ticket"], "device": public, "token_hash": token_hash,
            "device_signature": b64(sign(device, challenge)),
            "registration": {
                "type": "public-key", "rawId": credential_id, "id": credential_id,
                "response": {"clientDataJSON": b64(client), "attestationObject": b64(attestation)},
            },
        }
        self.registry.enroll(body)
        fingerprint = digest("saspam-pair-v1", ORIGIN, pair, public, token_hash, credential_id, b64(attestation)).hex()
        with self.assertRaises(ValueError):
            self.registry.enroll(body)
        if activate:
            self.registry.activate(pair, fingerprint)
        return pair, b64(token), device, security_key, credential_id, fingerprint

    def test_menu_activation_requires_fingerprint_confirmation(self):
        import contextlib
        import io
        import runpy
        import sys
        script = Path(__file__).resolve().parents[2] / "crates/saspam-cli/src/phone_pair.py"
        pair = runpy.run_path(str(script))["pair"]
        for answer, expected in (("no", "revoked"), ("yes", "active")):
            invite = self.registry.invite("alice", ["ubuntu"])
            with patch.object(self.registry, "invite", return_value=invite):
                row = self.enroll(activate=False)
                out = io.StringIO()
                with patch.object(sys, "argv", ["", "first", "ja"]), contextlib.redirect_stdout(out), \
                        patch("builtins.input", side_effect=["alice", "", "1", "", answer]):
                    if answer == "no":
                        with self.assertRaises(ValueError):
                            pair(self.registry, "ubuntu", True)
                    else:
                        pair(self.registry, "ubuntu", True)
                self.assertIn(row[-1], out.getvalue())
                self.assertIn("█", out.getvalue())
                self.assertNotIn(invite["ticket"], out.getvalue())
                record = next(r for r in self.registry.pairs() if r["id"] == invite["pair_id"])
                self.assertEqual(record["state"], expected)

    def proof(self, pair, *, signer=None, fido_key=None, count=1, flags=UV, origin=ORIGIN, cross_origin=False):
        pair_id, token, device, security_key, credential_id, _ = pair
        r = self.request
        challenge = digest("saspam-approve-v1", ORIGIN, pair_id, r["request_id"], r["server_name"],
                           r["user"], r["remote_host"], str(r["expires_unix"]))
        client = CollectedClientData.create("webauthn.get", challenge, origin, cross_origin)
        auth = AuthenticatorData.create(RP_HASH, flags, count)
        return {"pair_id": pair_id, "token": token, "device_signature": b64(sign(signer or device, challenge)),
                "assertion": {"type": "public-key", "rawId": credential_id, "id": credential_id,
                              "response": {"clientDataJSON": b64(client), "authenticatorData": b64(auth),
                                           "signature": b64(sign(fido_key or security_key, auth + client.hash))}}}

    def key_change(self, pair, label, *, signer=None, auth_count=1, replace=""):
        pair_id, token, device, security_key, old_credential, _ = pair
        view = self.registry.inbox(pair_id, token, set())
        version, expiry = view["key_version"], view["key_deadline"]
        candidate = digest("saspam-key-register-v1", ORIGIN, pair_id, str(version), str(expiry), label, replace)
        added_key = ec.generate_private_key(ec.SECP256R1())
        public = added_key.public_key()
        key_id = hashlib.sha256(public.public_bytes(serialization.Encoding.X962,
                                                   serialization.PublicFormat.UncompressedPoint)).digest()
        new = AttestedCredentialData.create(bytes(16), key_id, ES256.from_cryptography_key(public))
        auth = AuthenticatorData.create(RP_HASH, UV | AuthenticatorData.FLAG.AT, 0, new)
        attestation = AttestationObject.create("none", auth, {})
        client = CollectedClientData.create("webauthn.create", candidate, ORIGIN)
        new_id = b64(key_id)
        payload = digest("saspam-key-change-v1", b64(candidate), new_id,
                         b64(hashlib.sha256(attestation).digest()))
        assertion_data = CollectedClientData.create("webauthn.get", payload, ORIGIN)
        old_auth = AuthenticatorData.create(RP_HASH, UV, auth_count)
        body = {
            "pair_id": pair_id, "token": token, "label": label, "replace": replace,
            "key_version": version, "key_deadline": expiry, "device_signature": b64(sign(signer or device, payload)),
            "registration": {"type": "public-key", "id": new_id, "rawId": new_id,
                             "response": {"clientDataJSON": b64(client), "attestationObject": b64(attestation)}},
            "assertion": {"type": "public-key", "id": old_credential, "rawId": old_credential,
                          "response": {"clientDataJSON": b64(assertion_data), "authenticatorData": b64(old_auth),
                                       "signature": b64(sign(security_key, old_auth + assertion_data.hash))}},
        }
        return body, (pair_id, token, device, added_key, new_id, pair[-1])

    def test_backup_key_can_replace_lost_key_and_stale_changes_fail(self):
        pair = self.enroll()
        addition, backup = self.key_change(pair, "Backup")
        forged = self.proof(pair)["assertion"]
        with self.assertRaises(ValueError):
            self.registry.change_key(addition | {"assertion": forged})
        with self.assertRaises(InvalidSignature):
            self.registry.change_key(addition | {"device_signature": b64(b"not a signature")})
        self.registry.change_key(addition)
        with self.assertRaises(ValueError):
            self.registry.change_key(addition)
        self.assertTrue(self.registry.verify(self.request, self.proof(pair, count=2)))
        self.assertTrue(self.registry.verify(self.request, self.proof(backup)))
        change, replacement = self.key_change(backup, "Replacement", auth_count=2, replace=pair[4])
        with self.assertRaises(ValueError):
            self.registry.change_key(change | {"replace": backup[4]})
        self.registry.change_key(change)
        with self.assertRaises(ValueError):
            self.registry.verify(self.request, self.proof(pair, count=3))
        self.assertTrue(self.registry.verify(self.request, self.proof(backup, count=3)))
        self.assertTrue(self.registry.verify(self.request, self.proof(replacement)))

    def test_two_approval_policy_needs_distinct_current_approvers(self):
        first = self.enroll(actor="alice")
        same_actor = self.enroll(actor="alice")
        second = self.enroll(actor="bob")
        self.assertIsNone(self.registry.verify(self.request, self.proof(first), required_approvers=2))
        self.assertIsNone(self.registry.verify(self.request, self.proof(same_actor), required_approvers=2))
        recorded = self.registry.inbox(first[0], first[1], {self.request["request_id"]})
        self.assertEqual(recorded["completed"], [self.request["request_id"]])
        self.registry.revoke(same_actor[0])
        self.assertIsNone(self.registry.verify(self.request, self.proof(second), required_approvers=2))
        final = self.registry.verify(self.request, self.proof(first, count=2), required_approvers=2)
        self.assertEqual(final, f"mobile:alice:{first[0]}+bob:{second[0]}")

    def test_both_factors_and_pair_scoped_revocation(self):
        primary = self.enroll()
        spare = self.enroll()
        with self.assertRaises(InvalidSignature):
            self.registry.verify(self.request, self.proof(primary, signer=spare[2]))
        with self.assertRaises(ValueError):
            self.registry.verify(self.request, self.proof(primary, fido_key=spare[3]))
        self.assertEqual(self.registry.verify(self.request, self.proof(primary)), f"mobile:alice:{primary[0]}")
        self.registry.revoke(primary[0])
        with self.assertRaises(ValueError):
            self.registry.verify(self.request, self.proof(primary, count=2))
        self.assertEqual(self.registry.view(spare[0], spare[1]), ["ubuntu"])
        self.assertEqual(self.registry.verify(self.request, self.proof(spare)), f"mobile:alice:{spare[0]}")

    def test_context_origin_uv_backup_and_replay(self):
        pair = self.enroll()
        proof = self.proof(pair)
        for update in ({"request_id": "other"}, {"server_name": "other"}, {"remote_host": "192.0.2.9"},
                       {"expires_unix": self.request["expires_unix"] + 1}, {"status": "expired"}):
            with self.assertRaises((ValueError, InvalidSignature)):
                self.registry.verify(self.request | update, proof)
        with self.assertRaises(ValueError):
            self.registry.verify(self.request | {"user": "root"}, proof)
        for options in ({"origin": "https://other.example.com"}, {"cross_origin": True},
                        {"flags": AuthenticatorData.FLAG.UP}, {"flags": UV | AuthenticatorData.FLAG.BE}):
            with self.assertRaises(ValueError):
                self.registry.verify(self.request, self.proof(pair, **options))
        self.registry.verify(self.request, proof)
        with self.assertRaises(ValueError):
            self.registry.verify(self.request, proof)
        self.assertTrue(self.registry.verify(self.request, self.proof(pair, count=2)))

    def test_approval_expires_at_deadline_for_both_policies(self):
        pair = self.enroll()
        proof = self.proof(pair)
        expiry = self.request["expires_unix"]
        with patch("verifier.time.time", return_value=expiry):
            for count in (1, 2):
                with self.subTest(approvers=count), self.assertRaisesRegex(ValueError, "inactive"):
                    self.registry.verify(self.request, proof, required_approvers=count)

    def test_expired_first_approval_leaves_the_inbox(self):
        pair = self.enroll()
        self.assertIsNone(self.registry.verify(self.request, self.proof(pair), required_approvers=2))
        ids = {self.request["request_id"]}
        with patch("verifier.time.time", return_value=self.request["expires_unix"]):
            self.assertEqual(self.registry.inbox(pair[0], pair[1], ids)["completed"], [])

    def test_pair_cannot_be_replayed_on_another_tailnet_server(self):
        pair = self.enroll()
        another = Registry(self.registry.path, "other.private-tailnet.ts.net")
        with self.assertRaises(InvalidSignature):
            another.verify(self.request, self.proof(pair))
        self.assertTrue(self.registry.verify(self.request, self.proof(pair)))

    def test_enrollment_is_inactive_until_exact_fingerprint_is_confirmed(self):
        pair = self.enroll(activate=False)
        with self.assertRaises(ValueError):
            self.registry.activate(pair[0], "0" * 64)
        with self.assertRaises(ValueError):
            self.registry.verify(self.request, self.proof(pair))
        self.registry.activate(pair[0], pair[-1])
        self.assertTrue(self.registry.verify(self.request, self.proof(pair)))


if __name__ == "__main__":
    unittest.main()
