import concurrent.futures, tempfile, threading, time
from offline import Callback,service,rpc,unittest,secrets,base64,json
from pathlib import Path
import broker as b
from hub import Hub,CHECK
class Tests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory()
        self.root=Path(self.tmp.name)
        self.c=b.db(self.root);self.t=time.time()
        self.cb=Callback()
        self.s=Hub(self.c,'test',lambda:self.cb,service.Guard(),lambda *a,**k:None,lambda:self.t)
        self.args={'name':rpc.EVENT,'arguments':{'owner':'self'},'ttlMs':600000,'delivery':{'mode':'webhook','url':'https://example.invalid/fixture','secret':'whsec_'+base64.b64encode(secrets.token_bytes(32)).decode()}}
        self.gate=lambda e,a:json.loads(self.s.rpc('tools/call',dict(name='boss_reply_gate',arguments={'event_id':e,'action':a}))['content'][0]['text'])['status']
    def tearDown(self):
        self.c.close();self.tmp.cleanup()
    def evt(self):return b.register(self.c,secrets.token_hex(32))
    def sub(self):self.s.rpc('events/subscribe',self.args)
    def test_repeated_across_restart(self):
        e=b.register(self.c,'a'*64)
        self.assertEqual(b.change(self.c,e,'dot','permit'),'granted_once')
        self.c.close();self.c=b.db(self.root)
        self.assertEqual(b.register(self.c,'a'*64),e)
        self.assertEqual(b.change(self.c,e,'dot','permit'),'denied')
        self.assertEqual(b.change(self.c,e,'dot','release'),'denied')
        self.assertEqual(b.change(self.c,e,'codex','permit'),'denied')
    def test_simultaneous_same_message(self):
        count=20
        barrier=threading.Barrier(count)
        def client(i):
            conn=b.db(self.root)
            try:
                barrier.wait(timeout=5)
                e=b.register(conn,'b'*64)
                who=['dot','codex'][i%2]
                return (e,who,b.change(conn,e,who,'permit'))
            finally:conn.close()
        with concurrent.futures.ThreadPoolExecutor(count) as pool:
            results=list(pool.map(client,range(count)))
        self.assertEqual(len(set(r[0] for r in results)),1)
        self.assertEqual([who for e,who,res in results if res=='granted_once'],['dot'])
        print('20 concurrent attempts / 1 event / 1 Dot permit / 19 denied')
    def test_manual_role_future_only(self):
        e=self.evt();b.choose(self.c,'codex');e2=self.evt()
        self.sub();self.s.pump();self.s.pump()
        self.assertEqual([m[0]['eventId'] for m in self.cb.posts],[e])
        self.assertEqual(self.gate(e2,'permit'),'denied')
        self.assertEqual(b.change(self.c,e2,'codex','permit'),'granted_once')
        b.choose(self.c,'dot');self.s.pump();self.assertEqual(len(self.cb.posts),1)
    def test_gate_replays_and_offline(self):
        e=self.evt();self.s.pump();self.assertFalse(self.cb.posts)
        self.sub();self.assertEqual(self.gate(e,'permit'),'denied')
        self.s.pump()
        self.assertEqual(self.gate(e,'permit'),'granted_once')
        self.assertEqual(self.gate(e,'permit'),'denied')
        self.assertEqual(self.gate(e,'release'),'denied')
        self.assertEqual(self.gate(e,'complete'),'done')
        self.assertEqual(self.gate(e,'permit'),'denied')
        self.assertEqual(b.change(self.c,e,'codex','permit'),'denied')
    def test_release(self):
        e=self.evt();self.sub();self.s.pump()
        self.assertEqual(self.gate(e,'release'),'released')
        self.assertEqual(self.gate(e,'permit'),'denied')
        self.assertEqual(b.change(self.c,e,'codex','permit'),'granted_once')
        self.assertEqual(b.change(self.c,e,'codex','permit'),'denied')
    def test_dot_alone_and_web_isolation(self):
        self.sub();snap=service.snapshot(self.s)
        args=dict(self.args,name=CHECK)
        self.s.rpc('events/subscribe',args)
        self.s.pump();self.assertFalse(self.cb.posts)
        self.t+=60;self.s.pump();self.s.pump()
        self.assertEqual(len(self.cb.posts),1)
        p=self.cb.posts[0][0]; self.assertEqual(p['name'],CHECK)
        gate=dict(name='reply_text',arguments=dict(event_id=p['eventId'],text=rpc.REPLY))
        self.assertIn('recorded',str(self.s.rpc('tools/call',gate)))
        self.assertIn('duplicate_blocked',str(self.s.rpc('tools/call',gate)))
        self.assertEqual(self.gate(p['eventId'],'permit'),'denied')
        self.s.rpc('events/unsubscribe',args)
        self.assertEqual(service.snapshot(self.s),snap)
        self.assertTrue(self.s.subscription)
    @unittest.skipUnless(Path(b.CODEX).is_file(), "local Codex app-server not installed")
    def test_real_local_service_without_dot(self):
        e=self.evt()
        b.receive(self.c,b.next_local(self.c),self.root)
        r=b.details(self.c,e)
        self.assertEqual((r['codex'],r['dot']),('backup','pending'))
        self.assertGreater(r['pid'],0);self.assertEqual(len(r['proof']),64)
        print('Local Codex pid',r['pid'],'event',e,'role',r['codex'],'Dot offline')
        self.assertEqual(b.change(self.c,e,'codex','permit'),'denied')
        self.sub();self.s.pump();self.assertEqual(self.cb.posts[0][0]['eventId'],e)
    def test_independent_dot_local_error(self):
        from unittest.mock import patch
        e=self.evt()
        with patch('broker.codex_wake',side_effect=OSError):
            b.receive(self.c,b.next_local(self.c),self.root)
        self.sub();self.s.pump()
        self.assertEqual(self.cb.posts[0][0]['eventId'],e)
        self.assertEqual(b.details(self.c,e)['attempts'],1)
    def test_retry_with_stable_id(self):
        e=self.evt();self.sub();self.cb.codes=[503,200];self.s.pump()
        self.t+=30;self.s.pump();self.s.pump()
        self.assertEqual([x[0]['eventId'] for x in self.cb.posts],[e,e])
        self.assertEqual(self.cb.posts[0][1],self.cb.posts[1][1])
    def test_expired_and_unknown(self):
        e=self.evt();self.c.execute('update task set born=born-86401')
        self.assertEqual(b.change(self.c,e,'dot','permit'),'denied')
        self.assertEqual(b.change(self.c,'notanid','dot','permit'),'denied')
        self.assertFalse(b.dot_next(self.c))
if __name__=='__main__':unittest.main(verbosity=2)
