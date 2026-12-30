"""Process-level rehearsal. Use a temporary HOME and loopback, never a real relay."""
import base64
import json
import os
import secrets
import select
import shutil
import sqlite3
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

MODULES = Path(__file__).resolve().parents[2] / "Resources" / "Friday"

# Pretend to be the locally bundled transport. Exercise its HTTP handoff and
# discovery using the randomly generated, fixture-only authorization header.
LOCAL_TRANSPORT = r'''#!/usr/bin/python3 -I
import sys,os,json,http.client,urllib.parse
from pathlib import Path
from http.server import HTTPServer,BaseHTTPRequestHandler
assert sys.stdin.read()=="fixture-only"
assert os.environ["FRIDAY_LOCAL_AUTH"].startswith("Bearer ")
assert "fixture-only" not in sys.argv
health=Path(sys.argv[sys.argv.index("--health.url-file")+1])
target=urllib.parse.urlsplit(sys.argv[sys.argv.index("--mcp.server-url")+1])
assert target.hostname=="127.0.0.1"
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        data=dict(ready=True,components={"transport":dict(state="polling",consecutive_failures=0)})
        self.send_response(200); self.end_headers(); self.wfile.write(json.dumps(data).encode())
    def log_message(self,*a):pass
with HTTPServer(("127.0.0.1",0),Handler) as server:
    health.write_text("http://127.0.0.1:%d" % server.server_port)
    c=http.client.HTTPConnection(target.hostname,target.port,timeout=5)
    body=json.dumps(dict(jsonrpc="2.0",method="events/list",id=1,params={}))
    c.request("POST",target.path,body,{"Content-Type":"application/json",
                                     "Authorization":os.environ["FRIDAY_LOCAL_AUTH"]})
    out=json.loads(c.getresponse().read())
    events=[x["name"] for x in out["result"]["events"]]
    assert "codex.approval.requested" in events and "boss.receiver.check" in events
    c.close()
    server.serve_forever()
'''

BOOT = r'''
import sys,os,runpy,json
from pathlib import Path
sys.path.insert(0,os.getcwd())
assert Path.home()==Path(os.getcwd()).parents[2]
import callback,broker,approval
assert broker.HOME.is_relative_to(Path.home()) and approval.HOME.is_relative_to(Path.home())
# All deliveries are captured locally. No DNS or HTTPS requests.
def local(self,url,body,headers):
    assert url=="https://example.openai.com/test"
    event=json.loads(body)
    assert event["eventId"]==headers["webhook-id"]
    assert headers["webhook-signature"].startswith("v1,")
    with (Path.home()/"sent").open("a") as log:
        print(json.dumps([event["name"],event["eventId"]]),file=log)
    return 204,{}
callback.Callback.post=local
runpy.run_module(sys.argv.pop(1),run_name="__main__")
'''


class Worker(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory(prefix='mac-hub spaced path ')
        self.addCleanup(tmp.cleanup)
        self.root=Path(tmp.name).resolve()
        self.support=self.root/'Library/Application Support'
        self.boss=self.support/'BossDot'
        self.mobile=self.support/'FridayApproval'
        self.hub=self.support/'MacEventHub/Friday'
        for d in (self.boss,self.mobile,self.hub/"outbox"):
            d.mkdir(parents=True,mode=0o700)
        self.modules=self.root/'Contents/Resources/Friday'
        self.modules.mkdir(parents=True)
        for src in MODULES.glob("*.py"):
            shutil.copy2(src,self.modules/src.name)
        tunnel=self.root/"Contents/MacOS/dot-tunnel"
        tunnel.parent.mkdir()
        tunnel.write_text(LOCAL_TRANSPORT)
        tunnel.chmod(0o700)
        self.env={"HOME":str(self.root),"TMPDIR":str(self.root),"PATH":"/usr/bin:/bin:/usr/sbin:/sbin","LANG":"en_US.UTF-8"}

    def spawn(self,*args):
        proc=subprocess.Popen(["/usr/bin/python3","-IBSu","-c",BOOT,*args],
                  env=self.env,cwd=self.modules,stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                  stderr=subprocess.PIPE,bufsize=0)
        self.addCleanup(self.close,proc)
        return proc

    def close(self,proc):
        proc.stdin.close()
        try:
            proc.wait(timeout=6)
        except subprocess.TimeoutExpired:
            proc.terminate()
            proc.wait(timeout=5)
        proc.stdout.close()
        proc.stderr.close()

    def lease(self):
        now=time.time()
        return dict(subscription=["fixture","https://example.openai.com/test",
                    "whsec_"+base64.b64encode(secrets.token_bytes(32)).decode()],
                    expires=now+1200,renewals=3,granted_at=now-120,
                    verified_at=now-120,event=None,last_id=None,pending=[],
                    old_key=None,rotate_until=0,sid_key=secrets.token_hex(32))

    def start(self, saved=None):
        proc=self.spawn("service")
        config=dict(organization_id="fixture",tunnel_id="fixture",key="fixture-only",
                    state=self.lease(),relay=self.lease())
        if saved:config.update(saved)
        proc.stdin.write((json.dumps(config)+"\n").encode())
        return proc

    def receive(self,proc,goal,timeout=15):
        seen=set()
        end=time.monotonic()+timeout
        saved={}
        while time.monotonic()<end:
            if not select.select([proc.stdout],[],[],0.3)[0]:continue
            raw=proc.stdout.readline()
            if not raw:
                self.fail("worker ended, exit %s, %s"%(proc.wait(timeout=4),proc.stderr.read()[-256:]))
            data=json.loads(raw)
            for key,slot in [('save','state'),('saveRelay','relay')]:
                if key in data:
                    saved[slot]=data[key]
                    if key=='saveRelay':
                        self.assertIsNone(data[key]['event'])
                        self.assertIsNone(data[key]['last_id'])
                    proc.stdin.write(b'ok\n')
                    seen.add(key)
            if 'stage' in data:
                if data['stage']=='phone':
                    if data.get('available'):seen.add("mobile")
                else:seen.add(data['stage'])
            if set(goal)<=seen:return saved
        self.fail("missing worker signals: "+str(set(goal)-seen))

    def test_transport_owner_handoff_restart(self):
        (self.hub/"phone-mode").write_text("enabled\n")
        first=self.start()
        self.receive(first,["restored","online","mobile"])
        second=self.start()
        self.assertEqual(second.wait(timeout=6),73)
        # Populate only the temporary ledger and exercise the real receiver.
        filename=self.hub/"outbox"/(secrets.token_hex(32)+".event")
        filename.write_text(str(time.time()))
        watcher=self.spawn("broker","watch")
        self.assertTrue(select.select([watcher.stdout],[],[],6)[0])
        info=json.loads(watcher.stdout.readline())
        self.assertEqual((info["primary"],info["outbox"]),("dot",0))
        self.assertFalse(filename.exists())
        req=self.mobile/("ca_"+secrets.token_hex(16)+".req")
        req.write_text(json.dumps(dict(end=time.time()+200,code="12345678",
            text="【Codex 测试】12345678")))
        state=self.receive(first,["save","saveRelay","delivered"])
        self.assertIn("relay",state)
        self.assertIn("state",state)
        for _ in range(50):
            if req.with_suffix(".sent").is_file(): break
            time.sleep(.04)
        self.assertTrue(req.with_suffix(".sent").is_file())
        with sqlite3.connect(self.boss/'dual.sqlite') as db:
            self.assertEqual(db.execute("SELECT count(*) FROM task WHERE dot='delivered'").fetchone()[0],1)
        first.stdin.close()
        self.assertEqual(first.wait(timeout=8),0)
        restarted=self.start(state)
        self.receive(restarted,["restored","online","mobile"])
        data=(self.root/"sent").read_text().splitlines()
        self.assertEqual(len(data),2)
        self.assertEqual(len({json.loads(x)[1] for x in data}),2)
        watcher.stdin.close()
        self.assertEqual(watcher.wait(timeout=6),0)
        restarted.terminate()
        self.assertEqual(restarted.wait(timeout=8),0)

