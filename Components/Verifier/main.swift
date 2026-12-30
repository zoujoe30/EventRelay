import Foundation
import Darwin
import AppKit
let fm=FileManager.default
let base=fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/FridayApproval")
let pinURL=base.appendingPathComponent("conversation")
let file=fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Messages/chat.db").path
func now()->Double{Date().timeIntervalSince1970}
func status(_ s:String){
    try? "\(Int(now())) \(s)\n".write(to:base.appendingPathComponent("reader.status"),atomically:true,encoding:.utf8)
}
func handle(_ name:String){
    let fd=socket(AF_UNIX,SOCK_STREAM,0)
    if fd<0{return}
    defer{close(fd)}
    var a=sockaddr_un()
    a.sun_family=sa_family_t(AF_UNIX)
    let path=base.appendingPathComponent(name).path
    guard path.utf8.count<MemoryLayout.size(ofValue:a.sun_path) else{return}
    _=withUnsafeMutableBytes(of:&a.sun_path){ dest in path.withCString{strcpy(dest.baseAddress!.assumingMemoryBound(to:CChar.self),$0)} }
    let rc=withUnsafePointer(to:&a){$0.withMemoryRebound(to:sockaddr.self,capacity:1){connect(fd,$0,socklen_t(MemoryLayout<sockaddr_un>.size))}}
    guard rc==0 else{return}
    var tv=timeval(tv_sec:3,tv_usec:0)
    setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&tv,socklen_t(MemoryLayout<timeval>.size))
    func answer(_ text:String){let b=Array((text+"\n").utf8);_=send(fd,b,b.count,0)}
    var raw=Data()
    while raw.count<8192 {
        var buf=[UInt8](repeating:0,count:4096)
        let n=recv(fd,&buf,4096,0)
        if n<=0{return}
        raw.append(contentsOf:buf.prefix(n))
        if raw.last==10 {break}
    }
    guard let q=try? JSONDecoder().decode(Request.self,from:raw), q.valid(now()) else{return}
    do {
        let pin=try? String(contentsOf:pinURL,encoding:.utf8)
        guard q.kind=="pair" ? pin == nil : pin != nil else{answer("unpaired");return}
        let db=try DB(file)
        _=try db.rows(q,pin:pin)
        if q.kind=="pair" || q.kind=="test" {
            let summary=try db.pairStatus(q,pin:pin)
            try? summary.write(to:base.appendingPathComponent(q.kind+".status"),atomically:true,encoding:.utf8)
        }
        answer("ready")
        let deadline=ProcessInfo.processInfo.systemUptime+max(0,q.end-now())
        var gate=VoteGate()
        var lastPhase=""
        func phase(_ value:String) {
            if value==lastPhase || q.kind != "live" {return}
            lastPhase=value
            try? "\(Int(now())) \(value)\n".write(to:base.appendingPathComponent("live.status"),atomically:true,encoding:.utf8)
        }
        while q.valid(now()) && ProcessInfo.processInfo.systemUptime<deadline {
            var p=pollfd(fd:fd,events:Int16(POLLIN),revents:0)
            if poll(&p,1,800) != 0 {return}
            let rows=try db.rows(q,pin:pin)
            let text=Proof.decision(q,rows,pin)
            if q.kind=="live", let pin=pin {
                let records=try db.polls(start:q.start-1,end:q.end,pin:pin)
                let (candidate,state)=VoteGate.check(q,rows,records,pin:pin,now:now())
                phase(state)
                let stable=gate.receive(candidate,uptime:ProcessInfo.processInfo.systemUptime)
                guard q.valid(now()),ProcessInfo.processInfo.systemUptime<deadline else{return}
                if text?.0=="deny" {phase("text-deny");answer("deny");return}
                if let vote=stable {phase("vote-"+vote);answer(vote);return}
                if text?.0=="allow" && candidate==nil && (state=="awaiting-vote" || state=="poll-count-0") {
                    phase("text-allow");answer("allow");return
                }
            }else if let (result,peer)=text,q.valid(now()){
                if result=="paired" {try Data(peer.utf8).write(to:pinURL,options:.withoutOverwriting)}
                answer(result);return
            }
        }
    }catch{status("read-error");answer("error")}
}
umask(0o077)
signal(SIGPIPE,SIG_IGN)
try fm.createDirectory(at:base,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
do {
    let db=try DB(file)
    _=try db.rows(Request(text:"",code:"00000000",kind:"test",start:now()+600,end:now()+601),pin:"iMessage;-;invalid")
    status(fm.fileExists(atPath:pinURL.path) ? "paired":"ready")
} catch Issue.access {status("needs-access");exit(0)}
catch {status("schema-error");exit(0)}
var running=Set<String>()
let lock=NSLock()
var last=now()
while now()-last<25 {
    let files=(try? fm.contentsOfDirectory(atPath:base.path)) ?? []
    for name in files where name.range(of:"^ca_[a-f0-9]{32}\\.sock$",options:.regularExpression) != nil {
        lock.lock()
        if running.count>=10 || !running.insert(name).inserted {lock.unlock();continue}
        lock.unlock()
        DispatchQueue.global().async {
            handle(name)
            lock.lock();running.remove(name);lock.unlock()
        }
    }
    lock.lock();if !running.isEmpty{last=now()};lock.unlock()
    Thread.sleep(forTimeInterval:0.4)
}
