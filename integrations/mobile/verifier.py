"""Local mobile verifier. The HTTPS adapter has no access to this account or DB."""

import argparse
import base64
import contextlib
import hashlib
import hmac
import json
import os
import re
import secrets
import socket
import socketserver
import sqlite3
import struct
import time
import uuid

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from fido2.cose import ES256
from fido2 import server as fido_server
from fido2.webauthn import (
    AttestedCredentialData,
    AuthenticationResponse,
    AuthenticatorData,
    PublicKeyCredentialRpEntity,
    RegistrationResponse,
    UserVerificationRequirement,
)

SOCKET = "/run/saspam-verifier/verify.sock"
MAX_FRAME = 16384
MAX_KEYS = 5
KEY_CHANGE_SECONDS = 180
UV = UserVerificationRequirement.REQUIRED


def b64(value):
    return base64.urlsafe_b64encode(value).decode("ascii").rstrip("=")


def decode(value):
    if not isinstance(value, str) or not re.fullmatch(r"[a-zA-Z0-9_-]+", value):
        raise ValueError("invalid base64url")
    decoded = base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))
    if b64(decoded) != value:
        raise ValueError("noncanonical base64url")
    return decoded


def digest(*fields):
    # Length-prefix UTF-8 bytes so iOS and Python sign exactly the same fields.
    data = bytearray()
    for field in fields:
        encoded = field.encode("utf-8")
        data.extend(str(len(encoded)).encode("ascii") + b":" + encoded)
    return hashlib.sha256(data).digest()


def device_verify(public_key, signature, payload):
    key = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), decode(public_key))
    key.verify(decode(signature), payload, ec.ECDSA(hashes.SHA256()))


def require_device_bound(authenticator_data, client_data):
    if authenticator_data.flags & (AuthenticatorData.FLAG.BE | AuthenticatorData.FLAG.BS):
        raise ValueError("backup-eligible credentials are not allowed")
    # Python 3.10's fido2 2.2 does not expose top_origin. Enforce the same
    # policy against the signed client data for both supported releases.
    if client_data.cross_origin is not False or "topOrigin" in json.loads(bytes(client_data)):
        raise ValueError("cross-origin ceremony is not allowed")


DNS_HOST = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+")

class Registry:
    def __init__(self, path, rp):
        if len(rp) > 253 or not DNS_HOST.fullmatch(rp):
            raise ValueError("RP ID must be a lowercase DNS hostname")
        self.origin = "https://" + rp
        self.rp = rp
        self.path = path
        options = {}
        if hasattr(fido_server, "reject_cross_origin"):
            options = {"verify_top_origin": fido_server.reject_cross_origin,
                       "allowed_algorithms": [ES256.ALGORITHM]}
        self.fido = fido_server.Fido2Server(
            PublicKeyCredentialRpEntity(name="DisnanaSASPAM", id=rp),
            verify_origin=lambda origin: origin == self.origin,
            **options,
        )
        with self.connect() as db:
            db.execute("""CREATE TABLE IF NOT EXISTS pairs (
                id TEXT PRIMARY KEY, actor TEXT NOT NULL, users TEXT NOT NULL,
                state TEXT NOT NULL, expires INTEGER NOT NULL, ticket TEXT,
                device TEXT UNIQUE, credential BLOB, credential_id BLOB UNIQUE,
                token_hash TEXT, fingerprint TEXT, counter INTEGER
            )""")
            db.execute("""CREATE TABLE IF NOT EXISTS security_keys (
                credential_id BLOB PRIMARY KEY, pair_id TEXT NOT NULL REFERENCES pairs(id),
                credential BLOB NOT NULL, counter INTEGER NOT NULL, label TEXT NOT NULL,
                active INTEGER NOT NULL DEFAULT 1
            )""")
            db.execute("""CREATE TABLE IF NOT EXISTS key_versions (
                pair_id TEXT PRIMARY KEY REFERENCES pairs(id), version INTEGER NOT NULL
            )""")
            db.execute("""CREATE TABLE IF NOT EXISTS mobile_approvals (
                request_id TEXT NOT NULL, actor TEXT NOT NULL, pair_id TEXT NOT NULL,
                credential_id BLOB NOT NULL, expires INTEGER NOT NULL,
                PRIMARY KEY(request_id, actor)
            )""")
            # The former verifier must fail closed if an older binary is restarted
            # after rotation. Keep public credentials exclusively in the new table.
            db.execute("""INSERT OR IGNORE INTO security_keys(credential_id,pair_id,credential,counter,label)
                SELECT credential_id,id,credential,COALESCE(counter,0),'Primary key'
                FROM pairs WHERE credential_id IS NOT NULL AND credential IS NOT NULL""")
            db.execute("UPDATE pairs SET credential=NULL, credential_id=NULL, counter=NULL WHERE credential IS NOT NULL")

    @contextlib.contextmanager
    def connect(self):
        with contextlib.closing(sqlite3.connect(self.path, timeout=2)) as db:
            db.row_factory = sqlite3.Row
            with db:
                yield db

    def invite(self, actor, users):
        if not re.fullmatch(r"[A-Za-z0-9_.-]{1,40}", actor):
            raise ValueError("invalid approver label")
        if not 1 <= len(users) <= 32 or any(not re.fullmatch(r"[a-zA-Z0-9_.-]{1,64}", user) for user in users):
            raise ValueError("supply 1–32 exact SSH usernames")
        pair_id = str(uuid.uuid4())
        ticket = b64(secrets.token_bytes(32))
        expires = int(time.time()) + 600
        with self.connect() as db:
            db.execute("INSERT INTO pairs(id,actor,users,state,expires,ticket) VALUES(?,?,?,'invited',?,?)",
                       (pair_id, actor, json.dumps(sorted(set(users))), expires, b64(hashlib.sha256(decode(ticket)).digest())))
        return {"origin": self.origin, "rp_id": self.rp, "pair_id": pair_id, "ticket": ticket}

    def registered_credential(self, data, payload):
        registration = RegistrationResponse.from_dict(data)
        state = {"challenge": b64(payload), "user_verification": UV}
        auth = self.fido.register_complete(state, registration)
        require_device_bound(auth, registration.response.client_data)
        cred = auth.credential_data
        if (cred is None or cred.credential_id != registration.raw_id
                or not 1 <= len(cred.credential_id) <= 512 or not isinstance(cred.public_key, ES256)):
            raise ValueError("expected an ES256 security-key credential")
        return cred, auth.counter, registration.response.attestation_object

    def enroll(self, body):
        pair_id, ticket = body["pair_id"], body["ticket"]
        device, token_hash = body["device"], body["token_hash"]
        if len(decode(ticket)) != 32 or len(decode(token_hash)) != 32 or len(decode(device)) != 65:
            raise ValueError("invalid enrollment sizes")
        payload = digest("saspam-enroll-v1", self.origin, pair_id, ticket, device, token_hash)
        device_verify(device, body["device_signature"], payload)
        cred, counter, attestation = self.registered_credential(body["registration"], payload)
        fingerprint = digest("saspam-pair-v1", self.origin, pair_id, device, token_hash,
                             b64(cred.credential_id), b64(attestation)).hex()
        with self.connect() as db:
            result = db.execute("""UPDATE pairs SET state='pending', ticket=NULL,
                device=?, token_hash=?, fingerprint=?
                WHERE id=? AND state='invited' AND expires>? AND ticket=?""",
                (device, token_hash, fingerprint, pair_id, int(time.time()),
                 b64(hashlib.sha256(decode(ticket)).digest())))
            if result.rowcount != 1:
                raise ValueError("invalid or spent enrollment invitation")
            self.add_security_key(db, pair_id, cred, counter, "Primary key")

    @staticmethod
    def add_security_key(db, pair_id, cred, counter, label):
        db.execute("""INSERT INTO security_keys(credential_id,pair_id,credential,counter,label)
            VALUES(?,?,?,?,?)""", (cred.credential_id, pair_id, bytes(cred), counter, label))

    def activate(self, pair_id, fingerprint):
        with self.connect() as db:
            result = db.execute("""UPDATE pairs SET state='active'
                WHERE id=? AND state='pending' AND expires>? AND fingerprint=?""",
                (pair_id, int(time.time()), fingerprint.lower()))
            if result.rowcount != 1:
                raise ValueError("no pending pair with that fingerprint and a valid invitation")

    def revoke(self, pair_id):
        with self.connect() as db:
            result = db.execute("UPDATE pairs SET state='revoked', ticket=NULL WHERE id=? AND state!='revoked'", (pair_id,))
            if result.rowcount != 1:
                raise ValueError("no active or pending record to revoke")

    def pairs(self):
        with self.connect() as db:
            return [dict(row) for row in db.execute("SELECT id,actor,users,state FROM pairs ORDER BY actor,id")]

    @staticmethod
    def active_pair(db, pair_id, token):
        raw = decode(token)
        row = db.execute("SELECT * FROM pairs WHERE id=? AND state='active'", (pair_id,)).fetchone()
        if len(raw) != 32 or row is None or not hmac.compare_digest(row["token_hash"], b64(hashlib.sha256(raw).digest())):
            raise ValueError("unknown or inactive mobile pair")
        return row

    @staticmethod
    def key_version(db, pair_id):
        row = db.execute("SELECT version FROM key_versions WHERE pair_id=?", (pair_id,)).fetchone()
        return row["version"] if row else 0

    @staticmethod
    def active_keys(db, pair_id):
        return list(db.execute("""SELECT credential_id,label FROM security_keys
                                  WHERE pair_id=? AND active=1 ORDER BY rowid""", (pair_id,)))

    def view(self, pair_id, token):
        with self.connect() as db:
            row = self.active_pair(db, pair_id, token)
            return json.loads(row["users"])

    def inbox(self, pair_id, token, pending_ids):
        with self.connect() as db:
            pair = self.active_pair(db, pair_id, token)
            approvals = self.valid_approvals(db, int(time.time()), actor=pair["actor"])
            return {
                "ok": True,
                "users": json.loads(pair["users"]),
                "completed": [row["request_id"] for row in approvals if row["request_id"] in pending_ids],
                "keys": [{"id": b64(row["credential_id"]), "label": row["label"]}
                         for row in self.active_keys(db, pair_id)],
                "key_version": self.key_version(db, pair_id),
                "key_deadline": int(time.time()) + KEY_CHANGE_SECONDS,
            }

    def verify_key(self, db, pair_id, raw_assertion, payload):
        assertion = AuthenticationResponse.from_dict(raw_assertion)
        key = db.execute("""SELECT * FROM security_keys
                            WHERE pair_id=? AND credential_id=? AND active=1""",
                         (pair_id, assertion.raw_id)).fetchone()
        if key is None:
            raise ValueError("unknown or revoked FIDO credential")
        credential = AttestedCredentialData(key["credential"])
        auth = assertion.response.authenticator_data
        require_device_bound(auth, assertion.response.client_data)
        self.fido.authenticate_complete({"challenge": b64(payload), "user_verification": UV},
                                        [credential], assertion)
        if (key["counter"] or auth.counter) and auth.counter <= key["counter"]:
            raise ValueError("non-increasing FIDO counter")
        db.execute("UPDATE security_keys SET counter=? WHERE credential_id=?", (auth.counter, assertion.raw_id))
        return assertion.raw_id

    def change_key(self, body):
        pair_id, token = body["pair_id"], body["token"]
        version, deadline = body["key_version"], body["key_deadline"]
        label, target = body["label"], body["replace"]
        now = int(time.time())
        if type(version) is not int or type(deadline) is not int or not now < deadline <= now + KEY_CHANGE_SECONDS:
            raise ValueError("invalid key change deadline or version")
        if (not isinstance(label, str) or label != label.strip() or not 1 <= len(label.encode("utf-8")) <= 64
                or not all(char.isprintable() for char in label)):
            raise ValueError("invalid security-key label")
        old_id = decode(target) if target else None
        if not isinstance(target, str) or (old_id is not None and len(old_id) > 512):
            raise ValueError("invalid replacement credential")
        candidate = digest("saspam-key-register-v1", self.origin, pair_id, str(version), str(deadline),
                           label, target)
        cred, counter, attestation = self.registered_credential(body["registration"], candidate)
        authorization = digest("saspam-key-change-v1", b64(candidate), b64(cred.credential_id),
                               b64(hashlib.sha256(attestation).digest()))
        with self.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            pair = self.active_pair(db, pair_id, token)
            if self.key_version(db, pair_id) != version or deadline <= int(time.time()):
                raise ValueError("key change already used or expired")
            keys = self.active_keys(db, pair_id)
            if old_id is None and len(keys) >= MAX_KEYS:
                raise ValueError("too many active security keys")
            if old_id is not None and not any(k["credential_id"] == old_id for k in keys):
                raise ValueError("replacement credential is not active")
            device_verify(pair["device"], body["device_signature"], authorization)
            self.verify_key(db, pair_id, body["assertion"], authorization)
            self.add_security_key(db, pair_id, cred, counter, label)
            if old_id is not None:
                db.execute("UPDATE security_keys SET active=0 WHERE credential_id=?", (old_id,))
            db.execute("""INSERT INTO key_versions(pair_id,version) VALUES(?,?)
                          ON CONFLICT(pair_id) DO UPDATE SET version=excluded.version""", (pair_id, version + 1))
        print(f"mobile key {'replaced' if old_id else 'added'} pair={pair_id} actor={pair['actor']}", flush=True)

    def list_keys(self, pair_id):
        with self.connect() as db:
            keys = db.execute("""SELECT credential_id,label,active FROM security_keys
                                 WHERE pair_id=? ORDER BY rowid""", (pair_id,))
            return [{"id": b64(row["credential_id"]), "label": row["label"], "active": bool(row["active"])}
                    for row in keys]

    def revoke_key(self, pair_id, credential_id):
        with self.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            keys = self.active_keys(db, pair_id)
            if len(keys) <= 1:
                raise ValueError("revoke the pair if the last key is lost")
            result = db.execute("""UPDATE security_keys SET active=0 WHERE pair_id=? AND credential_id=? AND active=1""",
                                (pair_id, decode(credential_id)))
            if result.rowcount != 1:
                raise ValueError("no matching active key")
            db.execute("""INSERT INTO key_versions(pair_id,version) VALUES(?,1)
                          ON CONFLICT(pair_id) DO UPDATE SET version=key_versions.version+1""", (pair_id,))
        print(f"mobile key revoked pair={pair_id}", flush=True)

    @staticmethod
    def valid_approvals(db, now, *, request_id=None, actor=None):
        return list(db.execute("""SELECT a.* FROM mobile_approvals a
            JOIN pairs p ON p.id=a.pair_id AND p.state='active'
            JOIN security_keys k ON k.credential_id=a.credential_id AND k.active=1
            WHERE a.expires>? AND (? IS NULL OR a.request_id=?) AND (? IS NULL OR a.actor=?)
            ORDER BY a.actor""", (now, request_id, request_id, actor, actor)))

    def verify(self, request, proof, required_approvers=1):
        pair_id = proof["pair_id"]
        payload = digest("saspam-approve-v1", self.origin, pair_id, request["request_id"],
                         request["server_name"], request["user"], request["remote_host"],
                         str(request["expires_unix"]))
        if request["status"] != "pending" or request["expires_unix"] <= int(time.time()):
            raise ValueError("inactive approval request")
        if required_approvers not in (1, 2):
            raise ValueError("invalid approval policy")
        with self.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            row = self.active_pair(db, pair_id, proof["token"])
            if request["user"] not in json.loads(row["users"]):
                raise ValueError("pair cannot authorize this SSH user")
            device_verify(row["device"], proof["device_signature"], payload)
            credential_id = self.verify_key(db, pair_id, proof["assertion"], payload)
            actor = row["actor"]
            if required_approvers == 1:
                return f"mobile:{actor}:{pair_id}"

            request_id, expiry = request["request_id"], request["expires_unix"]
            now = int(time.time())
            db.execute("DELETE FROM mobile_approvals WHERE expires<=?", (now,))
            db.execute("""INSERT INTO mobile_approvals(request_id,actor,pair_id,credential_id,expires)
                          VALUES(?,?,?,?,?) ON CONFLICT(request_id,actor) DO UPDATE SET
                          pair_id=excluded.pair_id, credential_id=excluded.credential_id""",
                       (request_id, actor, pair_id, credential_id, expiry))
            approvals = self.valid_approvals(db, now, request_id=request_id)
            if len(approvals) < required_approvers:
                return None
            return "mobile:" + "+".join(f"{a['actor']}:{a['pair_id']}" for a in approvals)

    def dispatch(self, command):
        action = command["action"]
        if action == "enroll":
            self.enroll(command["body"])
            return {"ok": True}
        if action == "change_key":
            self.change_key(command["body"])
            return {"ok": True}
        if action == "view":
            return self.inbox(command["pair_id"], command["token"], set(command.get("pending_ids", [])))
        if action == "verify":
            actor = self.verify(command["request"], command["proof"], command.get("required_approvers", 1))
            return {"ok": True, "complete": actor is not None, "actor": actor}
        raise ValueError("unknown command")


def serve(registry):
    class Handler(socketserver.StreamRequestHandler):
        def handle(self):
            peer = self.request.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
            if struct.unpack("3i", peer)[1] != 0:
                return
            self.request.settimeout(3)
            try:
                frame = self.rfile.readline(MAX_FRAME)
                if not frame.endswith(b"\n"):
                    raise ValueError("oversized or incomplete request")
                reply = registry.dispatch(json.loads(frame))
            except (ValueError, TypeError, KeyError, IndexError, AttributeError, AssertionError,
                    InvalidSignature, sqlite3.Error, OSError):
                reply = {"ok": False}
            try:
                self.wfile.write(json.dumps(reply).encode() + b"\n")
            except OSError:
                pass

    # systemd owns this private runtime directory and clears it on stop.
    if os.path.exists(SOCKET):
        raise SystemExit("verifier socket already exists")
    with socketserver.UnixStreamServer(SOCKET, Handler) as server:
        os.chmod(SOCKET, 0o600)
        server.serve_forever()


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument("--rp", required=True, help="HTTPS hostname and WebAuthn RP ID")
    parser.add_argument("--db", default="/var/lib/saspam-verifier/pairs.sqlite3")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("serve")
    commands.add_parser("list")
    keys = commands.add_parser("keys")
    keys.add_argument("pair_id")
    revoke_key = commands.add_parser("revoke-key")
    revoke_key.add_argument("pair_id")
    revoke_key.add_argument("credential_id")
    invite = commands.add_parser("invite")
    invite.add_argument("--qr", action="store_true", help="Show the single-use invitation as a terminal QR code")
    invite.add_argument("actor")
    invite.add_argument("ssh_user", nargs="+")
    activate = commands.add_parser("activate")
    activate.add_argument("pair_id")
    activate.add_argument("fingerprint")
    revoke = commands.add_parser("revoke")
    revoke.add_argument("pair_id")
    args = parser.parse_args()
    registry = Registry(args.db, args.rp)
    if args.command == "serve":
        serve(registry)
    elif args.command == "invite":
        if args.qr:
            import qrcode
            code = qrcode.QRCode(border=4)
            code.add_data(json.dumps(registry.invite(args.actor, args.ssh_user), separators=(",", ":")))
            code.print_ascii(invert=True)
        else:
            print(json.dumps(registry.invite(args.actor, args.ssh_user)))
    elif args.command == "activate":
        registry.activate(args.pair_id, args.fingerprint)
    elif args.command == "revoke":
        registry.revoke(args.pair_id)
    elif args.command == "list":
        print(json.dumps(registry.pairs(), indent=2))
    elif args.command == "keys":
        print(json.dumps(registry.list_keys(args.pair_id), indent=2))
    elif args.command == "revoke-key":
        registry.revoke_key(args.pair_id, args.credential_id)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, sqlite3.Error) as error:
        raise SystemExit(str(error)) from None
