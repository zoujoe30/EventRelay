import base64
import hashlib
import math
import hmac
import json
import os
import secrets
import uuid
import time
from datetime import datetime, timezone

EVENT = 'boss.message.received'
DEFAULT_TTL_MS = 30 * 86400000

def grant(now, params, deadline):
    # Null is a deliberate request for no expiry. Absence means server default.
    ttl=params.get('ttlMs',DEFAULT_TTL_MS)
    if ttl is None:
        return deadline
    if type(ttl) not in (int,float) or not 10000<=ttl<1e15:
        raise ValueError('invalid_ttl')
    return min(deadline,now+min(ttl,DEFAULT_TTL_MS)/1000)


def encoded(value):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'), sort_keys=True)

def iso(t):
    return datetime.fromtimestamp(t, timezone.utc).isoformat().replace('+00:00', 'Z')

def key(secret):
    if not isinstance(secret, str) or not secret.startswith('whsec_'):
        raise ValueError('invalid_signing_secret')
    try:
        value = base64.b64decode(secret[6:], validate=True)
    except Exception:
        raise ValueError('invalid_signing_secret') from None
    if not 24 <= len(value) <= 64:
        raise ValueError('invalid_signing_secret')
    return value

def signed(secret, sid, eid, obj, old_secret=None):
    body = encoded(obj).encode()
    stamp = str(int(time.time()))
    message = eid.encode() + b'.' + stamp.encode() + b'.' + body
    signatures = ['v1,' + base64.b64encode(hmac.new(key(s), message, hashlib.sha256).digest()).decode()
                  for s in [secret, old_secret] if s]
    return body, {'Content-Type': 'application/json', 'webhook-id': eid,
                  'webhook-timestamp': stamp, 'webhook-signature': ' '.join(signatures),
                  'X-MCP-Subscription-Id': sid}

def schema(properties):
    return {'type':'object','properties':properties,'required':list(properties),'additionalProperties':False}
REPLY = '合成回复：收到'
class Session:
    """One verified callback, one local wait, one opaque event. No inbound chat payload."""
    def __init__(self,bearer,callback,seconds,watch,log,clock=time.time):
        self.event_name=EVENT
        self.clock, self.deadline = clock, clock()+seconds
        self.callback,self.bearer,self.watch,self.log = callback,bearer,watch,log
        self.closed=self.reply_seen=self.unsubscribe_seen=self.delivered=False
        self.subscription=self.event=None
        self.last_id=None; self.old_key=None; self.rotate_until=0; self.pending=[]
        self.attempts,self.next_attempt=0,0
        self.done=False
        self.checkpoint=lambda:None
        self.sid_key=secrets.token_bytes(32)
        self.expires=self.deadline
        self.renewals=0; self.granted_at=None; self.verified_at=None
        self.wall_offset=time.time()-self.clock()

    @staticmethod
    def error(rid,code,message):
        return 200,{'jsonrpc':'2.0','id':rid,'error':{'code':code,'message':message}}

    def handle(self, authorization, raw):
        # Check before parsing; unauthenticated requests cannot trigger callbacks.
        expected = 'Bearer '+self.bearer
        if not isinstance(authorization,str) or not authorization.isascii() or not hmac.compare_digest(authorization,expected):
            return 401, {'error':'unauthorized'}
        if self.closed or self.clock() >= self.deadline:
            return 503, {'error':'session_expired'}
        if not isinstance(raw,bytes) or len(raw)>16384:
            return 413, {'error':'request_too_large'}
        try: request=json.loads(raw)
        except (ValueError,UnicodeDecodeError): return self.error(None,-32700,'Parse error')
        if not isinstance(request,dict) or request.get('jsonrpc')!='2.0' or not isinstance(request.get('method'),str):
            return self.error(None,-32600,'Invalid Request')
        rid=request.get('id');method=request['method'];params=request.get('params',{})
        if not isinstance(params,dict):return self.error(rid,-32602,'Invalid params')
        if 'id' not in request:
            return (202,None) if method in ('notifications/initialized','notifications/cancelled') else self.error(None,-32600,'Request id required')
        if type(rid) not in (int,str):return self.error(None,-32600,'Invalid id')
        try:
            result=self.rpc(method,params)
            if method in ('events/subscribe','events/unsubscribe','tools/call','events/list'):
                if method.startswith('events/') and params.get('name') not in (None,EVENT):
                    self.log('web_'+method.split('/')[1])
                elif method=='tools/call' and (params.get('name')!='reply_text' or (params.get('arguments') or {}).get('event_id')!=self.last_id):
                    pass
                else:self.log(method,receipt=self.reply_seen,unsub=self.unsubscribe_seen)
            return 200,{'jsonrpc':'2.0','id':rid,'result':result}
        except Exception as e:
            reason=str(e) if isinstance(e, ValueError) and str(e) in ('wait_failed','callback_failed','already_bound','expired','inactive') else 'invalid'
            self.log('rpc_rejected',reason=reason)
            return self.error(rid,-32015 if reason=='callback_failed' else -32602,reason)

    def rpc(self,method,p):
        if method=='initialize':
            return dict(protocolVersion=p.get('protocolVersion','2025-03-26'),
                capabilities={'tools':{},'events':{}},serverInfo={'name':'friday-weixin-text-test','version':'0.3.0'})
        if method=='ping':return {}
        if method == 'server/discover':
            return {'resultType':'complete','supportedVersions':['2026-07-28'],'capabilities':{'tools':{},'events':{}}}
        if method == 'events/list':
            return {'events':[{'name':EVENT,'description':'BOSS Zhipin on the connected Mac. BOSS-LIVE- or BOSS-TEST- plus a random code only. Verify using the connected Mac. Never send automatically.', 'delivery':['webhook'],
                    'inputSchema':schema({'owner':{'type':'string','enum':['self']}}),
                    'payloadSchema':schema({x:{'type':'string'} for x in ('event_id','text','owner')})}]}
        if method=='tools/list':
            return {'tools':[{'name':'reply_text','description':'Record a fixed test receipt locally. Cannot send messages.',
                'inputSchema':schema({'event_id':{'type':'string'},'text':{'type':'string','enum':[REPLY]}}),
                'annotations':{'readOnlyHint':False,'destructiveHint':False,'idempotentHint':True,'openWorldHint':False}}]}
        if method=='tools/call':
            if (self.done or not self.last_id or self.clock()>=self.expires or
                p.get('name')!='reply_text' or p.get('arguments')!={'text':REPLY,'event_id':self.last_id}):
                raise ValueError('inactive')
            self.reply_seen=True
            self.checkpoint()
            return {'content':[{'type':'text','text':'{"status":"recorded"}'}]}
        if method not in ('events/subscribe','events/unsubscribe'):
            raise ValueError()
        delivery=p.get('delivery',{})
        if p.get('name')!=self.event_name or p.get('arguments')!={'owner':'self'} or delivery.get('mode')!='webhook':
            raise ValueError()
        url=delivery.get('url')
        if not isinstance(url,str):raise ValueError()
        sid='sub_'+hmac.new(self.sid_key,url.encode(),hashlib.sha256).hexdigest()
        if self.subscription and sid!=self.subscription[0]:raise ValueError('already_bound')
        if method=='events/unsubscribe':
            if self.subscription:
                self.unsubscribe_seen=True
                self.finish()
            return {}
        if self.done:raise ValueError('inactive')
        secret=delivery['secret']
        key(secret)
        now=self.clock()
        until=grant(now,p,self.deadline)
        if until-now<10:raise ValueError('expired')
        if not self.subscription or self.subscription[2]!=secret or self.verified_at is None or not 0<=now-self.verified_at<3600:
            token=secrets.token_urlsafe(32)
            body,headers=signed(secret,sid,'verify_'+secrets.token_hex(16),dict(type='verification',challenge=token))
            try:
                status,result=self.callback.post(url,body,headers)
                if not 200<=status<300 or not hmac.compare_digest(token,result.get('challenge','')):
                    raise ValueError()
            except Exception:
                raise ValueError('callback_failed') from None
            self.verified_at=now
        left=until-self.clock()
        if left<=0:raise ValueError('expired')
        renewing=self.subscription is not None
        if self.subscription and self.subscription[2]!=secret:
            self.old_key=self.subscription[2]; self.rotate_until=self.clock()+90
        if not self.subscription:
            if not self.watch.start(left):
                self.finish()
                raise ValueError('wait_failed')
        self.expires=until
        self.granted_at=now
        if renewing:self.renewals+=1
        self.subscription=(sid,url,secret)
        self.checkpoint()
        return dict(id=sid,refreshBefore=None if math.isinf(until) else iso(self.wall_offset+until),cursor=None,truncated=False)

    def finish(self):
        self.done=True
        self.watch.stop()
        self.checkpoint()

    def close(self):
        self.watch.stop()
        self.closed=True
        self.subscription=None
        self.bearer=''

    def signal(self,kind):
        if self.done or not self.subscription or self.clock()>=self.expires or kind not in ('TEST','LIVE'):
            return False
        if kind not in self.pending:
            self.pending.append(kind)
            self.checkpoint()
        return True

    def queue_event(self,kind,eid):
        assert self.subscription and not self.event and kind in ('TEST','LIVE')
        self.event={'eventId':eid,'name':self.event_name,'timestamp':iso(time.time()),'cursor':None,
                    'data':{'event_id':eid,'text':'BOSS-'+kind+'-'+secrets.token_hex(6).upper(),'owner':'self'}}
        self.attempts=0;self.next_attempt=0
        self.checkpoint()

    def tick(self):
        if self.done:return
        if self.clock()>=self.expires:
            self.log('expired')
            return self.finish()
        if not self.subscription:return
        if self.event is None:
            if not self.pending:return
            kind=self.pending.pop(0)
            eid='bd_'+secrets.token_hex(16)
            self.queue_event(kind,eid)
        if self.clock()<self.next_attempt or self.clock()>=self.expires:return
        sid,url,secret=self.subscription
        old=self.old_key if self.clock()<self.rotate_until else None
        body,headers=signed(secret,sid,self.event['eventId'],self.event,old)
        self.attempts+=1
        try:status,_=self.callback.post(url,body,headers)
        except Exception:status=503
        if 200<=status<300:
            if hasattr(self,'con'):
                import broker
                broker.delivered(self.con,self.event['eventId'])
            self.last_id=self.event['eventId']
            self.event=None
            self.next_attempt=0
            self.checkpoint()
            self.log('delivered')
        elif 400<=status<500 and status not in (408,429):
            self.log('delivery_failed')
            self.finish()
        else:
            self.next_attempt=self.clock()+min(180,2**min(self.attempts,8))
