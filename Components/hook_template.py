"""PermissionRequest handler for a single local Friday source. No web-facing decision tool."""
from pathlib import Path
import ctypes,fcntl,json,os,re,secrets,signal,socket,sqlite3,struct,subprocess,sys,time
BASE=Path.home()/'Library/Application Support/FridayApproval'
APP=Path('/Applications/Friday 审批校验器.app')
SOURCE='UNCONFIGURED'
SIGNER='UNCONFIGURED'
UUID=r'[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}'
def audit(status,tag=''):
    if not BASE.is_dir():return
    try:
        with (BASE/'hook.log').open('a') as f:f.write('%s %s %s\n'%(int(time.time()),tag[:10],status))
    except OSError:pass
def data(p):
    try:return json.loads(p.read_text())
    except Exception:return {}
def online():
    v=data(BASE/'gateway.json')
    return v.get('subscribed') is True and 0<=time.time()-v.get('at',0)<20
def source_file(p,sid):
    with p.open('rb') as f:
        first=f.readline(2000000)
        h=json.loads(first)
        if h['type']!='session_meta' or h['payload']['id']!=sid or h['payload'].get('thread_source')!='cloud_threads.create':return False
        for i in range(40):
            line=f.readline(4000000)
            if not line or not line.endswith(b'\n'):return False
            j=json.loads(line);v=j.get('payload',{})
            if j['type']!='response_item':continue
            if v.get('type') in ['custom_tool_call','function_call','reasoning'] or v.get('role')=='assistant':return False
            if v.get('type')=='function_call_output':
                return bool(re.match(r'^<codex_delegation>\s*<source_thread_id>'+SOURCE+r'</source_thread_id>\s*<input>',v.get('output','')))
    return False
def friday(ev):
    sid=ev['session_id']
    if not re.fullmatch(UUID,sid) or not re.fullmatch(UUID,ev.get('turn_id','')):return False
    root=Path.home()/'.codex'
    con=sqlite3.connect((root/'state_5.sqlite').as_uri()+'?mode=ro',uri=True,timeout=.4)
    try:
        row=con.execute("SELECT rollout_path,cwd FROM threads WHERE id=? AND thread_source='cloud_threads.create' AND originator='Codex Desktop' AND archived=0",(sid,)).fetchone()
    finally:con.close()
    if not row:return False
    p=Path(row[0]).resolve(strict=True)
    if not p.is_relative_to((root/'sessions').resolve()) or not p.name.endswith(sid+'.jsonl'):return False
    if ev.get('transcript_path') and Path(ev['transcript_path']).resolve()!=p:return False
    if not source_file(p,sid):return False
    return Path(row[1]).resolve()==Path(ev['cwd']).resolve()
def native_notice(ev):
    tag='ca_'+secrets.token_hex(16)
    req=BASE/(tag+'.req');sent=BASE/(tag+'.sent')
    code='%08d'%secrets.randbelow(100000000)
    text=f"【Codex 提醒】编号 {code}，会话 {ev['session_id'][:8]} 的请求无法在消息里完整安全展示。请在 Codex 原会话审核，回复此编号无效。"
    try:
        publish(req,dict(code=code,end=time.time()+20,text=text))
        stop=time.monotonic()+8
        while not sent.exists() and time.monotonic()<stop and online():time.sleep(.2)
        audit('native-notified' if sent.exists() else 'native-only',tag)
    finally:
        req.unlink(missing_ok=True);sent.unlink(missing_ok=True)
def display(ev):
    # Forward only short, literal commands with known syntax. Never forward clipboard contents, URLs or free-form model reasons.
    if ev.get('tool_name')!='Bash':return None
    cmd=ev['tool_input'].get('command','')
    if not isinstance(cmd,str) or not 1<=len(cmd)<=220 or cmd.strip()!=cmd:return None
    if not re.fullmatch(r'''[a-zA-Z0-9 _.+/@~'"一-鿿-]+''',cmd):return None
    if re.search(r'(?i)支付|密码|口令|凭证|密钥|验证码|授权码|secret|token|passwd|password|bearer|cookie|private|keychain|\.ssh|\.env|\.aws|\.gnupg|\.netrc|credentials|/etc/|[0-9]{7}|[a-zA-Z0-9_]{24}|\.\.|@',cmd):return None
    # Allow explicit file operations, but no substitutions or hidden script bodies.
    import shlex
    try:argv=shlex.split(cmd)
    except ValueError:return None
    if not argv or not re.fullmatch(r'(?:(?:/usr)?/bin/)?(?:pwd|date|whoami|sw_vers|uname|uptime|id|ls|stat|file|du|df|wc|which|head|tail|cat|echo|true|false|arch|system_profiler|plutil|mdls|git|alipay-bot|mkdir|touch|cp|mv|rmdir|open|ditto|unzip|zip|md5|shasum|realpath|readlink|basename|dirname|diff|sort|uniq|cut|xattr)',argv[0]):return None
    prog=Path(argv[0]).name
    args=argv[1:]
    if any(not re.fullmatch(r'[a-zA-Z0-9 _./~一-鿿+-]+',arg) for arg in args):return None
    if prog=='open' and (len(args)!=1 or not args[0].startswith(('/', './','~/')) or args[0].lower().endswith(('.app','.command','.workflow','.scpt','.webloc'))):return None
    if prog=='git' and args not in (['status'],['status','--short'],['diff','--stat'],['--version']):return None
    if prog=='alipay-bot' and args not in (['--version'],['--help']):return None
    if prog=='plutil' and args[:1]!=['-lint']:return None
    if prog=='date' and args and args!=['-u']:return None
    if prog=='echo' and cmd!='echo CODEX-CHECK':return None
    wd=Path(ev['cwd']).resolve()
    if not wd.is_relative_to(Path.home()/'Documents/Codex') or not re.fullmatch('[a-zA-Z0-9_./ 一-鿿-]{1,130}',str(wd)):return None
    if re.search('(?i)密码|密钥|支付|secret|token|password|cookie|keychain|credentials',str(wd)):return None
    return f"会话 {ev['session_id'][:8]}｜目录 {str(wd).replace(str(Path.home()),'~')}｜申请额外权限执行「{cmd}」"
def message(kind,code,deadline,detail):
    when=time.strftime('%H:%M:%S',time.localtime(deadline))
    if kind=='pair':return f'【Codex 配对】仅绑定此 Friday 单聊，不执行命令。请在 {when} 前回复「绑定 {code}」。'
    title='测试' if kind=='test' else '审批'
    return f'【Codex {title}】{detail}。请在 {when} 前回复「同意 {code}」或「拒绝 {code}」。仅本次有效。'
def signed_reader(peer):
    # macOS LOCAL_PEERPID. Reject connections from other executables even under the same login.
    pid=struct.unpack('i',peer.getsockopt(0,2,4))[0]
    buf=ctypes.create_string_buffer(4096)
    if ctypes.CDLL('/usr/lib/libproc.dylib').proc_pidpath(pid,buf,len(buf))<=0:return False
    if os.fsdecode(buf.value)!=str(APP/'Contents/MacOS/Verifier'):return False
    req='=identifier "app.maceventhub.verifier" and certificate leaf = H"'+SIGNER+'"'
    return subprocess.run(['/usr/bin/codesign','--verify','--strict','-R',req,str(APP)],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=4).returncode==0
def publish(p,obj):
    tmp=p.with_suffix('.tmp')
    try:
        with tmp.open('x') as f:json.dump(obj,f,ensure_ascii=False)
        os.replace(tmp,p)
    finally:tmp.unlink(missing_ok=True)
def ask(kind,detail='',ttl=300):
    # Avoid ambiguous simultaneous replies.
    with (BASE/'active.lock').open('a') as handle:
        try:fcntl.flock(handle,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:return 'busy'
        if (BASE/'paused').exists():return 'paused'
        try:return exchange(kind,detail,ttl)
        except socket.timeout:return 'reader-timeout'
        except (OSError,subprocess.SubprocessError):return 'reader-error'
def exchange(kind,detail,ttl):
    if not online():return 'offline'
    if kind!='pair' and not (BASE/'conversation').is_file():return 'unpaired'
    if kind=='pair' and (BASE/'conversation').exists():return 'paired'
    tag='ca_'+secrets.token_hex(16)
    lock=BASE/(tag+'.sock');sent=BASE/(tag+'.sent');req=BASE/(tag+'.req')
    code='%08d'%secrets.randbelow(100000000)
    now=time.time();end=now+ttl;limit=time.monotonic()+ttl
    note=dict(code=code,start=now,end=end,kind=kind,text=message(kind,code,end,detail))
    try:
        with socket.socket(socket.AF_UNIX,socket.SOCK_STREAM) as sock:
            sock.bind(str(lock));sock.listen(3);sock.settimeout(9)
            subprocess.run(['/usr/bin/open','-gj',str(APP)],check=True,timeout=5,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            with sock.accept()[0] as peer:
                if not signed_reader(peer):return 'unknown-peer'
                peer.settimeout(4)
                peer.sendall(json.dumps(note,ensure_ascii=False).encode()+b'\n')
                with peer.makefile('rb',buffering=0) as f:
                    if f.readline(32)!=b'ready\n':return 'reader-error'
                    lock.unlink(missing_ok=True)
                    publish(req,note)
                    audit(kind+'-queued',tag)
                    if kind!='live':print('已排队，请留意 Friday 原 iMessage 私聊。按原消息回复，勿在终端输入。',file=sys.stderr,flush=True)
                    while time.time()<end and time.monotonic()<limit:
                        import select
                        if not select.select([peer],[],[],.5)[0]:
                            if not sent.exists() and (time.time()-now>55 or not online()):return 'delivery-failed'
                            if (BASE/'paused').exists():return 'paused'
                            continue
                        result=f.readline(32)
                        if time.time()>=end or time.monotonic()>=limit or (BASE/'paused').exists():return 'expired'
                        if result==b'deny\n':return 'deny'
                        if not sent.is_file():return 'unconfirmed'
                        if result==b'paired\n' and kind=='pair':return 'paired'
                        if result==b'allow\n' and kind in ('test','live'):return 'allow'
                        return 'invalid'
                    return 'timeout'
    finally:
        for path in [req,lock,sent]:path.unlink(missing_ok=True)
def output(result):
    if result not in ('allow','deny'):return {}
    decision={'behavior':result}
    if result=='deny':decision['message']='用户在 Friday 单聊拒绝了这一次请求。请勿重试同一操作。'
    return {'hookSpecificOutput':{'hookEventName':'PermissionRequest','decision':decision}}
def hook(ev):
    if ev.get('hook_event_name')!='PermissionRequest' or not online() or (BASE/'paused').exists():return {}
    if not (BASE/'conversation').is_file() or not (BASE/'enabled').is_file() or not friday(ev):return {}
    text=display(ev)
    if text is None:
        native_notice(ev);return {}
    result=ask('live',text)
    audit(result)
    return output(result)
def main():
    os.umask(0o077)
    # Unconfigured source is documentation only and cannot participate in approvals.
    if not re.fullmatch(UUID, SOURCE) or not re.fullmatch(r'[a-f0-9]{40}', SIGNER):
        print('{}')
        return
    signal.signal(signal.SIGTERM,lambda *_:sys.exit(0))
    if sys.argv[1:]==['pair']:print(ask('pair',ttl=600));return
    if sys.argv[1:]==['test']:
        result=ask('test','无害回执演练，不运行命令',ttl=300)
        if result in ('allow','deny') and not (BASE/'paused').exists():(BASE/'enabled').touch(mode=0o600)
        print(result);return
    try:
        ev=json.loads(sys.stdin.buffer.read(1048576))
        print(json.dumps(hook(ev),ensure_ascii=False))
    except Exception as e:
        audit(type(e).__name__);print('{}')
if __name__=='__main__':main()
