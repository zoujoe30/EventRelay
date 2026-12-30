"""One local queue. No contact, chat text, or callback credentials in the queue."""
import os,sys,sqlite3,time,re,json,secrets,hashlib,subprocess,tempfile,base64,threading
from pathlib import Path
HOME=Path.home()/'Library/Application Support/BossDot'
CODEX='/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex'
def valid(e):return isinstance(e,str) and re.fullmatch('bd_[0-9a-f]{32}',e)
def db(root=HOME,readonly=False):
    path=root/'dual.sqlite'
    if readonly:
        cx=sqlite3.connect(path.as_uri()+'?mode=ro',uri=True,timeout=2)
    else:
        cx=sqlite3.connect(str(path),timeout=3,isolation_level=None)
        cx.executescript("""
        CREATE TABLE IF NOT EXISTS setting(k TEXT PRIMARY KEY,v TEXT);
        INSERT OR IGNORE INTO setting VALUES('primary','dot');
        CREATE TABLE IF NOT EXISTS task(
          id TEXT PRIMARY KEY, fingerprint TEXT UNIQUE, born REAL, kind TEXT, owner TEXT,
          phase TEXT DEFAULT 'assigned', dot TEXT DEFAULT 'pending', codex TEXT DEFAULT 'pending',
          attempts INTEGER DEFAULT 0, retry REAL DEFAULT 0, proof TEXT DEFAULT '', pid INTEGER DEFAULT 0);
        """)
    cx.row_factory=sqlite3.Row
    return cx

def primary(c):
    return c.execute("SELECT v FROM setting WHERE k='primary'").fetchone()[0]
def choose(c,who):
    if who not in ('dot','codex'):raise ValueError()
    c.execute("UPDATE setting SET v=? WHERE k='primary'",(who,))

def register(c,key,kind='LIVE',born=None):
    if kind not in ('LIVE','TEST','LOCAL') or not re.fullmatch('[a-f0-9]{64}',key):raise ValueError()
    c.execute('BEGIN IMMEDIATE')
    try:
        eid='bd_'+secrets.token_hex(16)
        owner=primary(c) if kind=='LIVE' else ('dot' if kind=='TEST' else 'codex')
        now=time.time()
        c.execute('DELETE FROM task WHERE born<?',(now-7*86400,))
        c.execute("INSERT OR IGNORE INTO task(id,fingerprint,born,kind,owner,dot) VALUES(?,?,?,?,?,?)",
                  (eid,key,now if born is None else born,kind,owner,'pending' if owner=='dot' else 'skipped'))
        actual=c.execute('SELECT id FROM task WHERE fingerprint=?',(key,)).fetchone()[0]
        c.commit()
        return actual
    except Exception:
        c.rollback()
        raise

def change(c,eid,who,action,synthetic=False):
    # One conditional update is the decision. Even a crash after this update cannot grant a second permit.
    if not valid(eid) or who not in ('dot','codex'):return 'denied'
    before,after={'permit':('assigned','reserved'),'complete':('reserved','done'),
                  'release':('assigned','assigned')}.get(action,('',''))
    if not before or (action=='release' and who!='dot'):return 'denied'
    new='codex' if action=='release' else who
    q=c.execute("""UPDATE task SET phase=?,owner=?,codex=CASE WHEN owner<>? THEN 'pending' ELSE codex END,
               attempts=CASE WHEN owner<>? THEN 0 ELSE attempts END,
               retry=CASE WHEN owner<>? THEN 0 ELSE retry END
               WHERE id=? AND owner=? AND phase=? AND (kind<>'LIVE')=? AND born>?""",
               (after,new,new,new,new,eid,who,before,int(synthetic),time.time()-86400))
    return {'permit':'granted_once','complete':'done','release':'released'}[action] if q.rowcount==1 else 'denied'

def details(c,eid):
    return c.execute('SELECT * FROM task WHERE id=?',(eid,)).fetchone()
def dot_next(c):
    return c.execute("""SELECT id FROM task WHERE owner='dot' AND dot='pending' AND kind='LIVE'
                       AND phase='assigned' AND born>? ORDER BY born LIMIT 1""",(time.time()-86400,)).fetchone()
def delivered(c,eid):
    c.execute("UPDATE task SET dot='delivered' WHERE id=?",(eid,))

def codex_wake(path,eid):
    # Launch a real local Codex service, with no thread/model or tools from the user's profile.
    if not valid(eid):raise ValueError()
    subprocess.run(['/usr/bin/codesign','--verify','--strict','-R',
        '=identifier "codex" and anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2"',CODEX],
        check=True,timeout=6,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    with tempfile.TemporaryDirectory(prefix='boss-codex-') as td:
        env=dict(HOME=td,CODEX_HOME=td,PATH='/usr/bin:/bin:/usr/sbin:/sbin',LANG='en_US.UTF-8',TMPDIR=td)
        p=subprocess.Popen([CODEX,'app-server','--listen','stdio://'],env=env,cwd=td,stdin=-1,stdout=-1,
                           stderr=subprocess.DEVNULL,text=True,start_new_session=True)
        def ask(method,params,rid):
            req=dict(jsonrpc='2.0',method=method,params=params)
            if rid:req['id']=rid
            p.stdin.write(json.dumps(req)+'\n');p.stdin.flush()
            if not rid:return
            for line in p.stdout:
                r=json.loads(line)
                if r.get('id')==rid:return r['result']
            raise OSError()
        timer=threading.Timer(18,lambda:p.kill() if p.poll() is None else None)
        timer.start()
        try:
            ask('initialize',{'clientInfo':{'name':'boss_inbox','version':'1.2.0'}},1)
            ask('initialized',{},None)
            cmd=['/usr/bin/python3','-IBS',str(Path(__file__).resolve()),'read-event',str(path),eid]
            out=ask('command/exec',{'command':cmd,'cwd':td,'timeoutMs':8500,
                    'sandboxPolicy':{'type':'readOnly','networkAccess':False}},2)
            if out['exitCode']!=0:raise ValueError()
            ack=json.loads(out['stdout'])
            if ack.get('id')!=eid or ack.get('role') not in ('backup','review'):raise ValueError()
            return p.pid,ack
        finally:
            timer.cancel()
            try:p.stdin.close();p.wait(timeout=2)
            except (OSError,subprocess.TimeoutExpired):
                if p.poll() is None:p.kill()
                p.wait()
            p.stdout.close()

def receive(c,row,root):
    eid=row['id']
    try:
        pid,ack=codex_wake(root,eid)
        role='backup' if row['owner']=='dot' else 'review'
        if ack['role']!=role or ack['kind']!=row['kind']:raise ValueError()
        c.execute("UPDATE task SET codex=?,proof=?,pid=? WHERE id=? AND owner=?",
                  (role,hashlib.sha256(json.dumps(ack,sort_keys=True).encode()).hexdigest(),pid,eid,row['owner']))
    except Exception:
        c.execute("UPDATE task SET attempts=attempts+1,retry=? WHERE id=? AND owner=?",
                  (time.time()+min(300,5*2**min(row['attempts'],6)),eid,row['owner']))
def next_local(c):
    return c.execute("""SELECT * FROM task WHERE codex='pending' AND retry<=? AND born>?
                      ORDER BY born LIMIT 1""",(time.time(),time.time()-86400)).fetchone()
def summary(c):
    values=dict(primary=primary(c))
    for state in ('backup','review','pending'):
        values[state]=c.execute("SELECT count(*) FROM task WHERE codex=? AND born>? AND kind='LIVE' AND phase='assigned'",
                                (state,time.time()-86400)).fetchone()[0]
    return values

def flush(c, folder, now=None):
    """Move durable detector signals into the shared idempotent ledger."""
    now = time.time() if now is None else now
    if not folder.is_dir() or folder.is_symlink(): return 0
    for file in sorted(folder.glob("*.event"))[:64]:
        if file.is_symlink() or not re.fullmatch("[0-9a-f]{64}",file.stem): continue
        try:
            if file.stat().st_size > 48 or not file.is_file(): continue
            born = float(file.read_text(encoding="ascii"))
            if not 0 <= now - born < 86400:
                if born < now - 86400: file.unlink(missing_ok=True)
                continue
            register(c,file.stem,born=born)
            file.unlink(missing_ok=True)
        except (OSError,ValueError,sqlite3.Error):
            continue
    return sum(1 for f in folder.glob("*.event") if not f.is_symlink())

def watch():
    import select
    c=db()
    def background():
        con=db()
        while True:
            row=next_local(con)
            if row:receive(con,row,HOME)
            else:time.sleep(1)
    t=threading.Thread(target=background,daemon=True);t.start()
    last=None;buf=b''
    spool=Path.home()/'Library/Application Support/MacEventHub/Friday/outbox'
    while t.is_alive():
        waiting=flush(c,spool)
        data=summary(c)
        data["outbox"]=waiting
        if last!=data:
            print(json.dumps(data),flush=True);last=data
        if select.select([0],[],[],2)[0]:
            cmd=os.read(0,4096)
            if not cmd:return
            buf+=cmd
            while b'\n' in buf:
                raw,buf=buf.split(b'\n',1);s=raw.decode('ascii')
                if s in ('dot','codex'):choose(c,s)
                elif s=='flush':pass
if __name__=='__main__':
    os.umask(0o077)
    args=sys.argv[1:]
    if args and args[0]=='read-event' and len(args)==3 and valid(args[2]):
        row=details(db(Path(args[1]),True),args[2])
        if not row or row['born']<time.time()-86400:sys.exit(1)
        print(json.dumps(dict(id=row['id'],kind=row['kind'],role='backup' if row['owner']=='dot' else 'review')))
    elif args==['watch']:watch()
    elif args==['test-local']:
        print(register(db(),secrets.token_hex(32),'LOCAL'))
    elif args==['list']:
        c=db(HOME,True)
        print(json.dumps(summary(c)))
        for r in c.execute('SELECT id,kind,owner,phase,dot,codex,pid,attempts FROM task ORDER BY born DESC LIMIT 15'):
            print(json.dumps(dict(r)))
    elif len(args)==2 and args[0] in ('permit','complete') and valid(args[1]):
        print(change(db(),args[1],'codex',args[0]))
    else:sys.exit('list | test-local | permit EVENT | complete EVENT')
