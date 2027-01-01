"""Native-only verifier. No HTTP, browser credentials, or legacy pair imports."""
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
SOCKET = "/run/saspam-verifier/verify.sock"
MAX_FRAME = 16384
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


class Registry:
    def __init__(self, path, pin):
        if len(decode(pin)) != 32:
            raise ValueError("Invalid certificate pin")
        self.pin = pin
        self.path = path
        with self.connect() as db:
            db.execute("""CREATE TABLE IF NOT EXISTS pairs (
                id TEXT PRIMARY KEY, actor TEXT NOT NULL, users TEXT NOT NULL,
                state TEXT NOT NULL, expires INTEGER NOT NULL, ticket TEXT,
                device TEXT UNIQUE, token_hash TEXT, fingerprint TEXT, pin TEXT NOT NULL
            )""")
            db.execute("""CREATE TABLE IF NOT EXISTS votes (
                request_id TEXT NOT NULL, actor TEXT NOT NULL, pair_id TEXT NOT NULL,
                decision TEXT NOT NULL, expires INTEGER NOT NULL, PRIMARY KEY(request_id,actor)
            )""")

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
            db.execute("INSERT INTO pairs(id,actor,users,state,expires,ticket,pin) VALUES(?,?,?,'invited',?,?,?)",
                       (pair_id, actor, json.dumps(sorted(set(users))), expires,
                        b64(hashlib.sha256(decode(ticket)).digest()), self.pin))
        return {"pair_id":pair_id, "ticket":ticket, "pin":self.pin}

    def enroll(self, body):
        pair_id, ticket = body["pair_id"], body["ticket"]
        device, token_hash = body["device"], body["token_hash"]
        if len(decode(ticket)) != 32 or len(decode(token_hash)) != 32 or len(decode(device)) != 65:
            raise ValueError("invalid enrollment sizes")
        payload = digest("saspam-enroll-v2", self.pin, pair_id, ticket, device, token_hash)
        device_verify(device, body["device_signature"], payload)
        fingerprint = digest("saspam-pair-v2", self.pin, pair_id, device, token_hash).hex()
        with self.connect() as db:
            result = db.execute("""UPDATE pairs SET state='pending', ticket=NULL,
                device=?, token_hash=?, fingerprint=?
                WHERE id=? AND state='invited' AND expires>? AND pin=? AND ticket=?""",
                (device, token_hash, fingerprint, pair_id, int(time.time()), self.pin,
                 b64(hashlib.sha256(decode(ticket)).digest())))
            if result.rowcount != 1:
                raise ValueError("invalid or spent enrollment invitation")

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

    def active_pair(self, db, pair_id, token):
        raw = decode(token)
        row = db.execute("SELECT * FROM pairs WHERE id=? AND state='active'", (pair_id,)).fetchone()
        if len(raw) != 32 or row is None or row["pin"] != self.pin or not hmac.compare_digest(row["token_hash"], b64(hashlib.sha256(raw).digest())):
            raise ValueError("unknown or inactive mobile pair")
        return row


    def inbox(self, pair_id, token, pending_ids):
        with self.connect() as db:
            pair = self.active_pair(db, pair_id, token)
            votes = db.execute("SELECT request_id FROM votes WHERE actor=? AND expires>?",
                               (pair["actor"], int(time.time())))
            return {"ok": True,"users": json.loads(pair["users"]),
                    "completed": [v[0] for v in votes if v[0] in pending_ids]}

    def verify(self, request, proof, required_approvers=1, decision="approve"):
        if decision not in ("approve","deny") or required_approvers not in (1,2):
            raise ValueError("invalid policy")
        pair_id = proof["pair_id"]
        rid = request["request_id"]
        expiry = request["expires_unix"]
        payload = digest("saspam-decision-v2", self.pin, pair_id, decision, rid, request["server_name"],
                         request["user"], request["remote_host"], str(expiry))
        with self.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            now = int(time.time())
            row = self.active_pair(db,pair_id,proof["token"])
            if request["status"] != "pending" or expiry <= now or request["user"] not in json.loads(row["users"]):
                raise ValueError("inactive or unauthorized")
            device_verify(row["device"],proof["device_signature"],payload)
            db.execute("DELETE FROM votes WHERE expires<=?",(now,))
            db.execute("INSERT INTO votes VALUES(?,?,?,?,?)",(rid,row["actor"],pair_id,decision,expiry))
            if decision == "deny":
                return "mobile:"+row["actor"]+":"+pair_id
            if db.execute("SELECT 1 FROM votes WHERE request_id=? AND decision='deny'", (rid,)).fetchone():
                raise ValueError("denial already recorded")
            votes = list(db.execute("""SELECT v.actor,v.pair_id FROM votes v JOIN pairs p ON p.id=v.pair_id
                WHERE v.decision='approve' AND p.state='active' AND p.pin=? AND v.request_id=? AND v.expires=? ORDER BY v.actor""",
                (self.pin,rid,expiry)))
            if len(votes) < required_approvers:
                return None
            return "mobile:" + "+".join(v[0]+":"+v[1] for v in votes)

    def dispatch(self, command):
        action = command["action"]
        if action == "enroll":
            self.enroll(command["body"])
            return {"ok": True}
        if action == "view":
            return self.inbox(command["pair_id"], command["token"], set(command.get("pending_ids", [])))
        if action == "verify":
            actor = self.verify(command["request"], command["proof"], command["required_approvers"], command["decision"])
            return {"ok": True, "decision": command["decision"], "complete": actor is not None, "actor": actor}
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


if __name__ == "__main__":
    serve(Registry("/var/lib/saspam-verifier/native.sqlite3", os.environ["SASPAM_PIN"]))
