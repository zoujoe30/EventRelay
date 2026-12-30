"""Private Dot gateway and one-shot browser check. No operation can send BOSS messages."""
import time,json,secrets,copy
import broker,approval
from rpc import Session, schema, REPLY, EVENT
CHECK='boss.receiver.check'
def result(status):
    return {'content':[{'type':'text','text':json.dumps({'status':status})}]}

class Hub(Session):
    def __init__(self,con,bearer,cb,watch,log,clock=time.time):
        super().__init__(bearer,cb(),float('inf'),watch,log,clock)
        self.con=con
        self.make=lambda:Session(bearer,cb(),self.clock()+600,watch,lambda *a,**k:None,clock)
        self.demo=None
        self.when=None
    def rpc(self,method,p):
        if method=='events/list':
            out=super().rpc(method,p)
            live=out['events'][0]
            live['description']='BOSS-LIVE: verify on the Mac and draft for the owner. Call boss_reply_gate with permit only after specific owner confirmation and before sending. Only granted_once authorizes one attempt. Verify delivery, then complete. Never send automatically.'
            check=copy.deepcopy(live)
            check.update(name=CHECK,description='Browser-only synthetic check. Return the random code here, acknowledge with reply_text. Do not open BOSS or contact anyone. No production delivery.')
            out['events'].append(check)
            if getattr(self,'relay',None):out['events'].append(approval.definition())
            return out
        if method in ('events/subscribe','events/unsubscribe') and p.get('name')==approval.EVENT and getattr(self,'relay',None):
            return self.relay.handle(method,p)
        if method=='tools/list':
            out=super().rpc(method,p)
            out['tools'].append(dict(name='boss_reply_gate',
                description='Local one-time BOSS reply reservation. Does not send. After explicit user confirmation use permit immediately before a single send, then complete after verification. Any denial or uncertain outcome means stop. Release only on explicit handoff to Codex before permit.',
                inputSchema=schema(dict(event_id={'type':'string'},action={'type':'string','enum':['permit','complete','release']})),
                annotations=dict(readOnlyHint=False,destructiveHint=False,idempotentHint=False,openWorldHint=False)))
            return out
        if method in ('events/subscribe','events/unsubscribe') and p.get('name')==CHECK:
            if method=='events/subscribe' and (not self.demo or self.demo.done or self.demo.clock()>=self.demo.expires):
                self.demo=self.make()
                self.demo.event_name=CHECK
            if not self.demo:return {}
            out=self.demo.rpc(method,p)
            if method=='events/unsubscribe':self.when=None
            elif not self.demo.last_id and not self.demo.event and not self.when:self.when=self.clock()+55
            return out
        if method=='tools/call':
            a=p.get('arguments') or {}
            eid=a.get('event_id')
            if p.get('name')=='reply_text' and self.demo and self.demo.last_id==eid and eid:
                if a!={'text':REPLY,'event_id':eid} or self.demo.done or self.clock()>=self.demo.expires:raise ValueError()
                ok=broker.change(self.con,eid,'dot','permit',True)
                if ok!='granted_once':return result('duplicate_blocked')
                broker.change(self.con,eid,'dot','complete',True)
                self.demo.reply_seen=True
                self.log('web_receipt')
                return result('recorded')
            if p.get('name')=='boss_reply_gate':
                if set(a)!={'event_id','action'} or not broker.valid(eid) or self.done or not self.subscription or self.clock()>=self.expires:raise ValueError()
                row=broker.details(self.con,eid)
                if not row or row['dot']!='delivered':return result('denied')
                return result(broker.change(self.con,eid,'dot',a['action']))
        return super().rpc(method,p)

    def pump(self):
        # Browser test is separate and volatile. Never change the production lease on a browser request.
        d=self.demo
        if d and not d.done and d.subscription:
            if self.when and self.clock()>=self.when and self.clock()<d.expires:
                self.when=None
                d.queue_event('TEST',broker.register(self.con,secrets.token_hex(32),'TEST'))
            d.tick()
            if d.last_id and not getattr(d,'noted',False):
                broker.delivered(self.con,d.last_id)
                d.noted=True
                self.log('web_delivered')
        if self.subscription and not self.done and not self.event and not self.pending and self.clock()<self.expires:
            if self.last_id:broker.delivered(self.con,self.last_id)
            nxt=broker.dot_next(self.con)
            if nxt:self.queue_event('LIVE',nxt[0])
        if self.event and broker.valid(self.event.get('eventId')):
            row=broker.details(self.con,self.event['eventId'])
            if row and (row['phase']!='assigned' or row['owner']!='dot' or row['dot']!='pending' or row['born']<=self.clock()-86400):
                self.event=None;self.checkpoint()
        self.tick()
