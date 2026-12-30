import unittest,sys,json,base64,secrets,hashlib,hmac
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[2]/'Resources'/'Friday'))
import service,rpc
class Callback:
    def __init__(self):
        self.posts=[];self.codes=[]
    def validate(self,url):assert url=='https://example.invalid/fixture'
    def post(self,url,body,headers):
        self.validate(url);p=json.loads(body)
        if 'challenge' in p:return 200,{'challenge':p['challenge']}
        self.posts.append((p,body,headers))
        return (self.codes.pop(0) if self.codes else 204),{}
class EventTest(unittest.TestCase):
    def setUp(self):
        self.cb=Callback();self.t=10;self.secret='whsec_'+base64.b64encode(secrets.token_bytes(32)).decode()
        self.params={'name':'boss.message.received','arguments':{'owner':'self'},'ttlMs':60000,'delivery':{'mode':'webhook','secret':self.secret,'url':'https://example.invalid/fixture'}}
        self.s=self.new()
    def new(self):
        return rpc.Session('test',self.cb,float('inf'),service.Guard(),lambda *a,**k:None,clock=lambda:self.t)
    def subscribe(self):
        return self.s.rpc('events/subscribe',self.params)
    def test_no_subscription(self):
        self.assertFalse(self.s.signal('LIVE'));self.s.tick();self.assertFalse(self.cb.posts)
    def test_access(self):
        self.assertEqual(self.s.handle(None,b'{}')[0],401)
        self.assertEqual([e['name'] for e in self.s.rpc('events/list',{})['events']],['boss.message.received'])
        for k,v in [('arguments',{'owner':'all'}),('name','weixin.text.received')]:
            with self.assertRaises(ValueError):self.s.rpc('events/subscribe',{**self.params,k:v})
    def test_repeated_notifications(self):
        i=self.subscribe()['id'];self.assertEqual(i,self.subscribe()['id'])
        for kind in ['TEST','LIVE','LIVE']:
            self.s.signal(kind);self.s.signal(kind);self.s.tick();self.s.tick()
            p,body,h=self.cb.posts[-1]
            self.assertRegex(p['data']['text'],'^BOSS-'+kind+'-[0-9A-F]{12}$')
            self.assertEqual(set(p['data']),{'event_id','owner','text'})
            self.assertEqual(h['X-MCP-Subscription-Id'],i)
            pre=(h['webhook-id']+'.'+h['webhook-timestamp']+'.').encode()
            self.assertEqual(h['webhook-signature'],'v1,'+base64.b64encode(hmac.new(rpc.key(self.secret),pre+body,hashlib.sha256).digest()).decode())
        self.assertEqual(len({x[0]['eventId'] for x in self.cb.posts}),3)
    def test_restart(self):
        self.subscribe();self.cb.codes=[503,200];self.s.signal('TEST');self.s.tick()
        q=self.new();service.restore(q,service.snapshot(self.s));q.tick()
        self.assertEqual(self.cb.posts[0][1],self.cb.posts[1][1])
        m=self.new();service.restore(m,service.snapshot(q));m.tick();self.assertEqual(len(self.cb.posts),2)
        m.signal('LIVE');m.tick();self.assertEqual(len(self.cb.posts),3)
    def test_confirmation(self):
        self.subscribe();self.s.signal('LIVE');self.s.tick()
        args={'name':'reply_text','arguments':{'text':rpc.REPLY,'event_id':self.s.last_id}}
        self.assertIn('recorded',self.s.rpc('tools/call',args)['content'][0]['text'])
        args['arguments']['text']='不可外发'
        with self.assertRaises(ValueError):self.s.rpc('tools/call',args)
    def test_unsubscribe(self):
        self.subscribe();self.s.rpc('events/unsubscribe',self.params)
        self.assertFalse(self.s.signal('LIVE'));self.s.tick();self.assertFalse(self.cb.posts)
    def test_expiry(self):
        self.subscribe();self.t+=61;self.s.tick();self.assertTrue(self.s.done);self.assertFalse(self.s.signal('TEST'))
    def test_invalid_input(self):
        self.subscribe();self.assertFalse(self.s.signal('hello'));self.s.tick();self.assertFalse(self.cb.posts)
    def test_delivery_denied(self):
        self.subscribe();self.cb.codes=[403];self.s.signal('LIVE');self.s.tick();self.assertTrue(self.s.done)
if __name__=='__main__':unittest.main(verbosity=2)
