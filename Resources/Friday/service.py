"""Bundled worker. The app owns credentials, enablement and encrypted checkpoints."""
import math
import os,sys,json,time,select,secrets,signal,subprocess,tempfile,fcntl,http.client
from pathlib import Path
from types import SimpleNamespace
from http.server import HTTPServer
from urllib.parse import urlsplit
from audit import log,emit
from rpc import Session
import broker,hub,approval
from callback import Callback
class Guard:
    def start(self,seconds):return True
    def stop(self):pass

import tunnel

def interrupt(*unused):
    # set_wakeup_fd writes the signal number. Never interrupt a child spawn or reap.
    pass

def snapshot(s):
    if s.done or not s.subscription:return None
    return dict(subscription=s.subscription,expires=None if math.isinf(s.expires) else s.expires,
                renewals=s.renewals,granted_at=s.granted_at,verified_at=s.verified_at,event=s.event,last_id=s.last_id,pending=s.pending,old_key=s.old_key,rotate_until=s.rotate_until,
                sid_key=s.sid_key.hex(),receipt=s.reply_seen)

def receive():
    raw=bytearray()
    while len(raw)<65536:
        b=os.read(0,1)
        if not b:raise SystemExit(0)
        if b==b'\n':return raw.decode('utf8')
        raw.extend(b)
    raise SystemExit(74)

inbox=[]
def commit(s,key='save'):
    data=snapshot(s)
    if key=='saveRelay' and data:
        data.update(event=None,pending=[],last_id=None)
    emit(**{key:data})
    deadline=time.monotonic()+10
    while time.monotonic()<deadline:
        if not select.select([0],[],[],max(0,deadline-time.monotonic()))[0]:break
        cmd=receive()
        if cmd=='ok':return
        if cmd=='TEST' and cmd not in inbox:inbox.append(cmd)
    raise SystemExit(74)

def restore(s,state,report=True):
    if not state:return True
    s.sid_key=bytes.fromhex(state['sid_key'])
    end=state['expires']
    if end is not None and end<=s.clock():
        if report:emit(stage='expired')
        s.finish()
        return True
    s.subscription=tuple(state['subscription'])
    s.callback.validate(s.subscription[1])
    s.expires=float('inf') if end is None else end
    s.granted_at=state.get('granted_at')
    s.verified_at=state.get('verified_at')
    s.renewals=state.get('renewals',0)
    s.reply_seen=state.get('receipt',False)
    for k in ('event','last_id','pending','rotate_until','old_key'):setattr(s,k,state[k])
    if report:emit(stage='restored')
    return True

def transport_state(obj):
    for channel in obj.get('components',{}).values():
        if not isinstance(channel,dict):continue
        details=channel.get('details') or channel
        if 'consecutive_failures' not in details:continue
        if details.get('http_status') in (401,403):return 'denied'
        if details['consecutive_failures'] or channel.get('state')=='backoff':return 'retrying'
        if obj.get('ready') and channel.get('state') in ('polling','accepted','waiting','idle'):
            return 'online'
    return 'connecting'

def health(work):
    try:
        u=urlsplit((work/'health.url').read_text().strip())
        if u.scheme!='http' or u.hostname!='127.0.0.1':return 'connecting'
        c=http.client.HTTPConnection('127.0.0.1',u.port,timeout=1)
        try:
            c.request('GET','/health?details=true')
            obj=json.loads(c.getresponse().read(131072))
        finally:c.close()
        return transport_state(obj)
    except Exception:pass
    return 'connecting'

def permits_mobile():
    mode = Path.home()/'Library/Application Support/MacEventHub/Friday/phone-mode'
    try:
        return (not mode.is_symlink() and mode.read_bytes() == b'enabled\n'
                and not (approval.HOME/'paused').exists())
    except OSError:
        return False

def listen(cfg,work,client,shutdown_fd=None):
    bearer=secrets.token_urlsafe(48)
    con=broker.db()
    relay=None
    try:
        approval.HOME.mkdir(mode=0o700,parents=True,exist_ok=True)
        relay=approval.Outbox(lambda: Session(bearer,Callback([],True),float('inf'),Guard(),lambda *a,**k:None),lambda s:commit(s,'saveRelay'), enabled=permits_mobile)
        restore(relay.s,cfg.pop('relay',None),False)
        relay.status(True)
    except Exception:
        emit(stage='phone',available=False)
        return 76
    def fresh():
        s=hub.Hub(con,bearer,lambda:Callback([],True),Guard(),log)
        s.relay=relay
        s.checkpoint=lambda:commit(s)
        return s
    session=fresh()
    proc=None
    with HTTPServer(('127.0.0.1',0),tunnel.handler_for(session)) as server:
        server.timeout=0
        try:
            flags=tunnel.common_flags(SimpleNamespace(**cfg),work,server.server_port)
            proc=subprocess.Popen([str(client),'run',*flags,'--health.url-file',str(work/'health.url')],
                cwd=work,env=tunnel.child_environment(bearer,work),stdin=subprocess.PIPE,
                stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
            proc.stdin.write(cfg.pop('key').encode())
            proc.stdin.close()
            emit(stage='connecting')
            restore(session,cfg.pop('state',None))
            check_at=time.monotonic()+2
            stale=0
            while proc.poll() is None:
                if session.done:
                    key=session.sid_key
                    demo,when=session.demo,session.when
                    session.close()
                    session=fresh()
                    session.demo,session.when=demo,when
                    session.sid_key=key
                    server.RequestHandlerClass=tunnel.handler_for(session)
                now=time.monotonic()
                if now>=check_at:
                    state=health(work)
                    emit(stage=state)
                    if state=='denied':return 77
                    stale=stale+1 if state=='connecting' else 0
                    if stale>=10:return 75
                    check_at=now+(30 if state=='online' else 6)
                sources=[0,server]
                if shutdown_fd is not None:sources.append(shutdown_fd)
                
                due=[check_at,now+1]
                if session.subscription and math.isfinite(session.expires):due.append(now+max(0,session.expires-time.time()))
                if session.event and not session.delivered:due.append(now+max(0,session.next_attempt-time.time()))
                ready=select.select(sources,[],[],0 if inbox or session.pending and not session.event else max(0,min(due)-time.monotonic()))[0]
                if shutdown_fd in ready:return 0
                if 0 in ready:
                    cmd=receive()
                    if cmd=='TEST':inbox.append(cmd)
                if server in ready:server.handle_request()
                while inbox:
                    if not session.signal(inbox.pop(0)):emit(stage='not_registered')
                session.pump()
                if relay:
                    try:
                        before=relay.last
                        relay.pump()
                        if before!=relay.last:
                            available=bool(permits_mobile() and relay.s.subscription and not relay.s.done
                                           and relay.s.clock()<relay.s.expires)
                            emit(stage='phone',available=available,renewals=session.renewals)
                    except Exception:
                        emit(stage='phone',available=False)
        finally:
            # Keep session.lock through both cleanups, even when the wait fails.
            try:
                session.close()
            finally:
                tunnel.stop_process(proc)
    return 75

def main():
    os.umask(0o077)
    cfg=json.loads(receive())
    client=Path(__file__).resolve().parents[2]/'MacOS'/'dot-tunnel'
    lock=Path.home()/'Library/Application Support/BossDot'
    lock.mkdir(mode=0o700,parents=True,exist_ok=True)
    with open(lock/'session.lock','a') as handle:
        try:fcntl.flock(handle,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:return 73
        with tempfile.TemporaryDirectory(prefix='maceventhub-friday-') as tmp:
            work=Path(tmp)
            (work/'profiles').mkdir()
            (work/'empty.yaml').write_text('{}\n')
            reader,writer=os.pipe()
            os.set_blocking(writer,False)
            previous=signal.set_wakeup_fd(writer,warn_on_full_buffer=False)
            handlers={sig:signal.signal(sig,interrupt) for sig in (signal.SIGTERM,signal.SIGHUP)}
            try:
                return listen(cfg,work,client,reader)
            finally:
                signal.set_wakeup_fd(previous)
                for sig,handler in handlers.items():signal.signal(sig,handler)
                os.close(reader)
                os.close(writer)

if __name__=='__main__':
    try:sys.exit(main())
    except KeyboardInterrupt:pass
    except Exception:sys.exit(75)
