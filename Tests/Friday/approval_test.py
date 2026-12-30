from offline import Callback,service,rpc,unittest,secrets,base64,json
import hub,broker,approval,tempfile,time
from pathlib import Path
class RelayTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root=Path(self.tmp.name)
        self.cb=Callback()
        self.conn=broker.db(self.root)
        self.addCleanup(self.conn.close)
        self.h=hub.Hub(self.conn,'stub',Callback,service.Guard(),lambda *a,**k:None)
        self.out=approval.Outbox(lambda:rpc.Session('x',self.cb,float('inf'),service.Guard(),lambda *a,**k:None),lambda s:None,self.root)
        self.h.relay=self.out
        self.arg=dict(name=approval.EVENT,arguments={'owner':'self'},delivery=dict(mode='webhook',url='https://example.invalid/fixture',secret='whsec_'+base64.b64encode(secrets.token_bytes(32)).decode()))
        self.req=self.root/('ca_'+secrets.token_hex(16)+'.req')
        self.val=dict(text='【Codex 测试】03569247',code='03569247',end=time.time()+240)
        self.req.write_text(json.dumps(self.val))
    def sub(self):
        self.h.rpc('events/subscribe',self.arg)
    def test_separate(self):
        self.assertIsNone(service.snapshot(self.h))
        self.assertIn(approval.EVENT,[e['name'] for e in self.h.rpc('events/list',{})['events']])
        self.h.rpc('events/subscribe',dict(self.arg,name=rpc.EVENT))
        current=service.snapshot(self.h)
        self.sub();self.out.pump();self.out.pump()
        self.assertEqual(len(self.cb.posts),1)
        self.assertEqual(self.cb.posts[0][0]['data']['text'],self.val['text'])
        self.assertTrue(self.req.with_suffix('.sent').exists())
        self.h.rpc('events/unsubscribe',self.arg)
        self.assertEqual(service.snapshot(self.h),current)
        self.assertFalse(json.loads((self.root/'gateway.json').read_text())['subscribed'])
    def test_inactive(self):
        self.out.pump();self.assertFalse(self.cb.posts)
        with self.assertRaises(ValueError): self.h.rpc('tools/call',{'name':'approve'})
    def test_expired(self):
        self.val['end']=time.time()-1;self.req.write_text(json.dumps(self.val))
        self.sub();self.out.pump();self.assertFalse(self.cb.posts)
    def test_renew(self):
        self.sub();snap=service.snapshot(self.out.s)
        self.out.reset();service.restore(self.out.s,snap,False)
        self.sub();self.out.pump()
        self.assertEqual(self.out.s.renewals,1)
        self.assertEqual(len(self.cb.posts),1)
    def test_retry(self):
        self.cb.codes=[503,202]
        self.sub();self.out.pump();self.out.s.next_attempt=0;self.out.pump()
        self.assertEqual(len(self.cb.posts),2)
        self.assertEqual(self.cb.posts[0][0],self.cb.posts[1][0])
if __name__=='__main__':unittest.main(verbosity=2)
