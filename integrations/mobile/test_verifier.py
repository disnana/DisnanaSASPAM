import hashlib
import secrets
import sqlite3
import tempfile
import time
import unittest
import uuid
from pathlib import Path

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from verifier import Registry, b64, digest


class Native(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.pin = b64(secrets.token_bytes(32))
        self.reg = Registry(Path(d.name)/"native.db",self.pin)
        self.req = dict(request_id=str(uuid.uuid4()),user="alice",remote_host="2001:db8::1",
                        server_name="東京",expires_unix=int(time.time())+45,status="pending")
        self.a = self.register("admin")

    def register(self, actor):
        key = ec.generate_private_key(ec.SECP256R1())
        pub = b64(key.public_key().public_bytes(serialization.Encoding.X962,serialization.PublicFormat.UncompressedPoint))
        invite = self.reg.invite(actor,["alice"])
        pid = invite["pair_id"]
        token = secrets.token_bytes(32)
        h = b64(hashlib.sha256(token).digest())
        data = digest("saspam-enroll-v2",self.pin,pid,invite["ticket"],pub,h)
        body = dict(invite,device=pub,token_hash=h,device_signature=b64(key.sign(data,ec.ECDSA(hashes.SHA256()))))
        self.reg.enroll(body)
        with self.assertRaises(ValueError): self.reg.enroll(body)
        with self.assertRaises(ValueError): self.reg.inbox(pid,b64(token),[])
        self.reg.activate(pid,digest("saspam-pair-v2",self.pin,pid,pub,h).hex())
        self.assertEqual(self.reg.inbox(pid,b64(token),[])["users"],["alice"])
        return pid,b64(token),key

    def proof(self, who, action="approve"):
        pid,token,key = who
        r = self.req
        data = digest("saspam-decision-v2",self.pin,pid,action,r["request_id"],r["server_name"],
                      r["user"],r["remote_host"],str(r["expires_unix"]))
        return dict(pair_id=pid,token=token,device_signature=b64(key.sign(data,ec.ECDSA(hashes.SHA256()))))

    def test_binding_and_consumption(self):
        p = self.proof(self.a)
        for field in ["server_name","remote_host","request_id"]:
            with self.assertRaises(InvalidSignature): self.reg.verify(dict(self.req,**{field:"changed"}),p)
        with self.assertRaises(InvalidSignature): self.reg.verify(self.req,p,decision="deny")
        for fields in [dict(user="root"),dict(status="approved"),dict(expires_unix=0)]:
            with self.assertRaises(ValueError): self.reg.verify(dict(self.req,**fields),p)
        self.assertTrue(self.reg.verify(self.req,p))
        with self.assertRaises(sqlite3.IntegrityError): self.reg.verify(self.req,p)

    def test_quorum(self):
        self.assertIsNone(self.reg.verify(self.req,self.proof(self.a),2))
        with self.assertRaises(sqlite3.IntegrityError):
            self.reg.verify(self.req,self.proof(self.register("admin")),2)
        self.assertTrue(self.reg.verify(self.req,self.proof(self.register("ops")),2))

    def test_revocation(self):
        self.assertIsNone(self.reg.verify(self.req,self.proof(self.a),2))
        self.reg.revoke(self.a[0])
        with self.assertRaises(ValueError): self.reg.inbox(self.a[0],self.a[1],[])
        self.assertIsNone(self.reg.verify(self.req,self.proof(self.register("second")),2))

    def test_deny(self):
        self.assertTrue(self.reg.verify(self.req,self.proof(self.a,"deny"),2,"deny"))
        with self.assertRaises(ValueError): self.reg.verify(self.req,self.proof(self.register("second")),2)

    def test_legacy_rejected(self):
        with self.assertRaises(ValueError): self.reg.dispatch({"action":"change_key"})
