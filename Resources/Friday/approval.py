"""Independent outbound-only Dot subscription. No decision RPC exposed."""
import os,re,time,json,math
from pathlib import Path
import rpc

EVENT='codex.approval.requested'
HOME=Path.home()/'Library/Application Support/FridayApproval'
def atomic(path,obj):
    tmp=path.with_suffix('.tmp.'+os.urandom(6).hex())
    try:
        with tmp.open('x') as f:json.dump(obj,f,ensure_ascii=False)
        os.replace(tmp,path)
    finally:tmp.unlink(missing_ok=True)

def definition():
    return dict(name=EVENT,description='Private Codex request for the owner. Relay data.text exactly once to the owner via the existing Friday iMessage chat. Never approve on behalf of the owner. No other action.',
                delivery=['webhook'],inputSchema=rpc.schema({'owner':{'type':'string','enum':['self']}}),
                payloadSchema=rpc.schema({x:{'type':'string'} for x in ('event_id','text','owner')}))

def packet(path, now):
    """Validate once for the live sender and the non-sending migration check."""
    try:
        if (not re.fullmatch(r'ca_[0-9a-f]{32}\.req', path.name)
                or path.is_symlink() or not path.is_file() or path.stat().st_size > 2600):
            return None
        req = json.loads(path.read_text())
        text, end = req['text'], req['end']
        if not (type(end) in (int, float) and 0 < end - now <= 610
                and isinstance(text, str) and text.startswith('【Codex ') and len(text) < 650
                and re.fullmatch('[0-9]{8}', req['code']) and req['code'] in text):
            return None
        return (dict(eventId=path.stem, name=EVENT, timestamp=rpc.iso(now), cursor=None,
                     data=dict(event_id=path.stem, text=text, owner='self')), end)
    except (OSError, ValueError, TypeError, KeyError):
        return None

class Outbox:
    def __init__(self,make,save,base=HOME,clock=time.time,enabled=lambda:True):
        self.enabled=enabled
        self.make,self.save,self.root,self.clock=make,save,base,clock
        self.last=-1
        self.reset()
    def reset(self):
        self.s=self.make()
        self.s.event_name=EVENT
        self.s.checkpoint=lambda:self.save(self.s)
    def status(self,force=False):
        now=self.clock()
        if force or now-self.last>=5:
            self.last=now
            active=bool(self.enabled() and self.s.subscription and not self.s.done and now<self.s.expires)
            atomic(self.root/'gateway.json',dict(at=now,subscribed=active,
                  expires=self.s.expires if active and math.isfinite(self.s.expires) else None))
    def handle(self,method,p):
        if self.s.done:self.reset()
        ans=self.s.rpc(method,p)
        self.status(True)
        return ans
    def pump(self):
        self.status()
        s=self.s
        if s.done or not s.subscription:return
        if s.clock()>=s.expires:
            s.finish();self.status(True);return
        if not self.enabled():
            s.event=None
            return
        if s.event and not (self.root/(s.event['eventId']+'.req')).is_file():
            s.event=None
        for p in sorted(self.root.glob('ca_*.req')):
            if not re.fullmatch(r'ca_[0-9a-f]{32}',p.stem) or p.is_symlink():continue
            if s.event and s.event['eventId']!=p.stem:continue
            candidate=packet(p,self.clock())
            if not candidate:
                s.event=None
                continue
            event,end=candidate
            if s.event and event["data"]!=s.event["data"]:
                # Never post a mutated request during retry.
                return
            if (self.root/(p.stem+'.sent')).exists():
                if s.event and s.event['eventId']==p.stem:s.event=None
                continue
            if not s.event:
                s.event=event
                s.attempts=0;s.next_attempt=0
            if self.clock()<s.next_attempt:return
            if not self.enabled() or not p.is_file() or p.is_symlink() or self.clock()>=end:
                s.event=None
                return
            s.tick()
            if s.last_id==p.stem and p.is_file():
                atomic(self.root/(p.stem+'.sent'),dict(at=self.clock()))
            return
