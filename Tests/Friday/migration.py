"""No outgoing requests and no user configuration in these tests."""
import json
import time
import unittest
import tempfile
from pathlib import Path
from unittest.mock import patch
from offline import Callback, rpc, service
import approval
import broker
import preflight


class Handoff(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.queue = self.root / "outbox"
        self.queue.mkdir()
        self.db = broker.db(self.root)
        self.addCleanup(self.db.close)
        self.key = "a"*64
        self.file = self.queue / (self.key+".event")
        self.now = time.time()

    def test_double_delivery_across_restart(self):
        self.file.write_text(str(self.now))
        self.assertEqual(broker.flush(self.db, self.queue, self.now), 0)
        original = broker.dot_next(self.db)[0]
        broker.delivered(self.db, original)
        self.file.write_text(str(self.now+1))
        broker.flush(self.db, self.queue, self.now+1)
        self.assertEqual(self.db.execute("SELECT count(*) FROM task").fetchone()[0], 1)
        self.assertIsNone(broker.dot_next(self.db))
        self.assertEqual(broker.details(self.db, original)['born'], self.now)

    def test_incumbent_already_delivered(self):
        eid = broker.register(self.db, self.key)
        broker.delivered(self.db, eid)
        broker.choose(self.db, 'codex')
        self.file.write_text(str(self.now))
        broker.flush(self.db, self.queue, self.now)
        prior = broker.details(self.db,eid)
        self.assertEqual((prior['owner'],prior['dot']),('dot','delivered'))
        self.assertEqual(self.db.execute("SELECT count(*) FROM task").fetchone()[0], 1)
        self.assertIsNone(broker.dot_next(self.db))
        second = broker.register(self.db, '1'*64)
        self.assertEqual(broker.details(self.db,second)['owner'],'codex')

    def test_bad_spool(self):
        for bad in ("nan","inf","not-a-time",str(self.now+180),str(self.now-86401)):
            self.file.write_text(bad)
            broker.flush(self.db,self.queue,self.now)
            self.assertIsNone(broker.dot_next(self.db))
        other = self.root/"target"
        other.write_text(str(self.now))
        self.file.unlink(missing_ok=True)
        self.file.symlink_to(other)
        broker.flush(self.db,self.queue,self.now)
        self.assertIsNone(broker.dot_next(self.db))
        self.assertEqual(other.read_text(),str(self.now))

    def test_mobile_requires_enabled_and_respects_pause(self):
        with patch.object(Path,"home",return_value=self.root),patch.object(approval,"HOME",self.root):
            mode = self.root/"Library/Application Support/MacEventHub/Friday/phone-mode"
            mode.parent.mkdir(parents=True)
            self.assertFalse(service.permits_mobile())
            mode.write_text("enabled\n")
            self.assertTrue(service.permits_mobile())
            (self.root/"paused").touch()
            self.assertFalse(service.permits_mobile())
            (self.root/"paused").unlink()
            mode.write_text("paused\n")
            self.assertFalse(service.permits_mobile())
            mode.unlink()
            link=self.root/"mode"
            link.write_text("enabled\n")
            mode.symlink_to(link)
            self.assertFalse(service.permits_mobile())

    def test_isolated_mobile_preview(self):
        f = self.root / ("ca_"+"0"*32+".req")
        req = dict(code="12345678",text="【Codex 测试】12345678",end=self.now+60)
        f.write_text(json.dumps(req))
        event, until = approval.packet(f,self.now)
        self.assertEqual(event['data']['text'],req['text'])
        self.assertEqual(event['data']['event_id'],f.stem)
        self.assertEqual(until,req['end'])
        self.assertFalse(f.with_suffix('.sent').exists())
        self.assertIsNone(approval.packet(f,until))
        for change in ({"code":"0"},{"text":"12345678"},{"end":True},{"end":self.now+900}):
            f.write_text(json.dumps(dict(req,**change)))
            self.assertIsNone(approval.packet(f,self.now))
        f.unlink()
        other=self.root/"valid"
        other.write_text(json.dumps(req))
        f.symlink_to(other)
        self.assertIsNone(approval.packet(f,self.now))

    def test_relay_pause_no_sends(self):
        callback=Callback()
        out = approval.Outbox(lambda:rpc.Session("x",callback,float("inf"),service.Guard(),lambda *a,**k:None),
                              lambda s:None,self.root,enabled=lambda:False)
        out.s.subscription=("s","https://example.invalid/fixture","whsec_"+"A"*44)
        out.s.expires=self.now+90
        req = self.root/("ca_"+"c"*32+".req")
        req.write_text(json.dumps(dict(code="12345678",text="【Codex 测试】12345678",end=self.now+60)))
        out.pump()
        self.assertFalse(json.loads((self.root/"gateway.json").read_text())["subscribed"])
        self.assertFalse(callback.posts)
        self.assertFalse(req.with_suffix(".sent").exists())
        self.assertTrue(req.is_file())

    def test_probe_rejects_expired(self):
        self.assertFalse(preflight.inspect(None,rpc.EVENT))
        self.assertFalse(preflight.inspect({"expires":self.now-1},approval.EVENT,self.now))

