from offline import EventTest, service, rpc, unittest, secrets, base64, json
import datetime, math
class Renewal(unittest.TestCase):
    setUp=EventTest.setUp
    new=EventTest.new
    subscribe=EventTest.subscribe
    def restore(self,state):
        q=self.new()
        service.restore(q,json.loads(json.dumps(state,allow_nan=False)))
        return q
    def test_old_checkpoint_cross_midnight_and_next_day(self):
        self.t=1798178340
        self.params['ttlMs']=86400000
        identity=self.subscribe()['id']
        state=service.snapshot(self.s)
        del state['granted_at'],state['renewals'],state['verified_at']
        self.t+=23*3600
        self.s=self.restore(state)
        self.assertEqual(self.subscribe()['id'],identity)
        self.assertEqual(self.s.renewals,1)
        self.t+=3700
        self.assertGreater(self.t,state['expires'])
        q=self.restore(service.snapshot(self.s))
        self.assertTrue(q.signal('LIVE'));q.tick();q.tick()
        self.assertEqual(len(self.cb.posts),1)
        self.assertEqual(q.renewals,1)
    def test_recheck_after_multiple_refreshes(self):
        self.params['ttlMs']=7200000
        self.subscribe()
        then=self.s.verified_at
        self.t+=2000;self.subscribe()
        self.assertEqual(self.s.verified_at,then)
        self.s=self.restore(service.snapshot(self.s))
        self.t+=2000
        old=service.snapshot(self.s)
        self.cb.post=lambda *a:(503,{})
        with self.assertRaises(ValueError):self.subscribe()
        self.assertEqual(old,service.snapshot(self.s))
    def test_default(self):
        self.params.pop('ttlMs')
        self.assertIsNotNone(self.subscribe()['refreshBefore'])
        self.assertEqual(self.s.expires-self.t,30*86400)
    def test_indefinite_only_on_explicit_null(self):
        self.params['ttlMs']=None
        self.assertIsNone(self.subscribe()['refreshBefore'])
        self.t+=366*86400
        q=self.restore(service.snapshot(self.s))
        self.assertTrue(q.signal('LIVE'));q.tick()
        self.assertEqual(len(self.cb.posts),1)
        q.rpc('events/unsubscribe',self.params)
        self.assertIsNone(service.snapshot(q));self.assertFalse(q.signal('LIVE'))
    def test_shortening_no_implicit_extension(self):
        self.params['ttlMs']=None;self.subscribe()
        self.params['ttlMs']=15000;self.subscribe()
        self.assertEqual(self.s.expires,self.t+15)
        self.t+=16
        q=self.restore(service.snapshot(self.s))
        self.assertTrue(q.done);self.assertFalse(q.signal('LIVE'))
    def test_idempotent_refresh_and_rotation(self):
        sid=self.subscribe()['id'];self.s.signal('LIVE')
        self.t+=55
        self.params['delivery']['secret']='whsec_'+base64.b64encode(secrets.token_bytes(32)).decode()
        self.assertEqual(self.subscribe()['id'],sid)
        self.t+=10
        self.s=self.restore(service.snapshot(self.s));self.s.tick();self.s.tick()
        self.assertEqual(len(self.cb.posts),1)
        self.assertEqual(len(self.cb.posts[0][2]['webhook-signature'].split()),2)
    def test_reject_invalid_refresh_keeps_old(self):
        self.subscribe()
        old=service.snapshot(self.s)
        for bad in [True,0,-1,9999,'60000',math.nan,math.inf]:
            with self.assertRaises(ValueError):self.s.rpc('events/subscribe',{**self.params,'ttlMs':bad})
            self.assertEqual(service.snapshot(self.s),old)
    def test_existing_without_explicit_user_renewal_expires(self):
        self.subscribe()
        self.t+=60
        q=self.restore(service.snapshot(self.s))
        self.assertTrue(q.done)
        self.assertIsNone(service.snapshot(q))
    def test_cancel_does_not_restore(self):
        self.subscribe()
        self.s.rpc('events/unsubscribe',self.params)
        q=self.restore(service.snapshot(self.s))
        self.assertFalse(q.signal('LIVE'))
    def test_offline_expired_then_platform_resubscribes(self):
        self.subscribe(); self.t+=200
        q=self.restore(service.snapshot(self.s))
        self.assertTrue(q.done)
        self.s=self.new();self.subscribe()
        self.assertTrue(self.s.signal('LIVE'));self.s.tick()
        self.assertEqual(len(self.cb.posts),1)
if __name__=='__main__':unittest.main(verbosity=2)
