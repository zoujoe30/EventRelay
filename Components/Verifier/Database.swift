import Foundation
import SQLite3
import CryptoKit
enum Issue: Error {case access, query, invalid}
struct Request: Codable {
    let text:String, code:String, kind:String
    let start:Double, end:Double
    func valid(_ now:Double)->Bool {
        ["pair","test","live"].contains(kind) && code.range(of:"^[0-9]{8}$",options:.regularExpression) != nil
        && text.hasPrefix("【Codex ") && text.contains(code) && text.count<=650
        && start<=now+2 && now<end && end-start<=610
    }
}
struct Bubble {
    var row:Int64, time:Double, fromMe:Bool, body:String, peer:String
}
struct Proof {
    // Copying from the formatted challenge may include a single corner quote on either edge.
    static func canonical(_ body:String)->String {
        var s=body[...]
        if s.first=="「" {s=s.dropFirst()}
        if s.last=="」" {s=s.dropLast()}
        return String(s)
    }
    // Only exact text in a single paired chat is valid. Neither a forwarded tool result nor a tapback is a reply.
    static func decision(_ req:Request,_ rows:[Bubble],_ pinned:String?) -> (String,String)? {
        let valid=rows.filter{$0.time >= req.start-1 && $0.time < req.end && (pinned == nil || $0.peer==pinned)}
        guard req.kind=="pair" || pinned != nil else{return nil}
        let incoming=valid.filter{!$0.fromMe && req.original($0.body)}
        guard let q=incoming.first,Set(incoming.map{$0.peer}).count==1 else{return nil}
        let replies=valid.filter{$0.fromMe && $0.row>q.row && $0.time>=q.time && $0.peer==q.peer}
        if replies.contains(where:{canonical($0.body)=="拒绝 "+req.code}) {return ("deny",q.peer)}
        let target=(req.kind=="pair" ? "绑定 ":"同意 ")+req.code
        if replies.contains(where:{canonical($0.body)==target}) {return (req.kind=="pair" ? "paired":"allow",q.peer)}
        return nil
    }
}
final class DB {
    var db:OpaquePointer?
    init(_ file:String) throws {
        guard sqlite3_open_v2(file,&db,SQLITE_OPEN_READONLY|SQLITE_OPEN_NOMUTEX,nil)==SQLITE_OK else {sqlite3_close(db);db=nil;throw Issue.access}
        sqlite3_busy_timeout(db,300)
    }
    deinit {sqlite3_close(db)}
    func rows(_ q:Request,pin:String?) throws -> [Bubble] {
        let sql="""
        SELECT m.ROWID,m.date,m.is_from_me,m.text,m.attributedBody,c.guid
          FROM message m JOIN chat_message_join j ON m.ROWID=j.message_id
          JOIN chat c ON c.ROWID=j.chat_id
          WHERE m.date>=?1 AND m.date<?2 AND m.service='iMessage' AND c.service_name IN ('iMessage','any')
          AND c.style=45 AND (c.guid LIKE 'iMessage;-;%' OR c.guid LIKE 'any;-;%')
          AND COALESCE(m.associated_message_type,0)=0 AND COALESCE(m.item_type,0)=0
          AND COALESCE(m.date_edited,0)=0 AND COALESCE(m.date_retracted,0)=0
          AND COALESCE(m.error,0)=0 AND (m.is_from_me=0 OR m.is_sent=1)
          AND (m.text LIKE '%'||?3||'%' OR (m.text IS NULL AND length(m.attributedBody)<50000 AND instr(m.attributedBody,cast(?3 AS blob))>0))
          AND (?4 IS NULL OR c.guid=?4)
          ORDER BY m.date ASC,m.ROWID ASC LIMIT 32
        """
        var st:OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&st,nil)==SQLITE_OK else {throw Issue.query}
        defer{sqlite3_finalize(st)}
        let transient=unsafeBitCast(-1,to:sqlite3_destructor_type.self)
        sqlite3_bind_int64(st,1,Int64((q.start-1-Date.timeIntervalBetween1970AndReferenceDate)*1e9))
        sqlite3_bind_int64(st,2,Int64((q.end-Date.timeIntervalBetween1970AndReferenceDate)*1e9))
        sqlite3_bind_text(st,3,q.code,-1,transient)
        if let pin=pin {sqlite3_bind_text(st,4,pin,-1,transient)}
        var result=[Bubble]()
        while true {
            let r=sqlite3_step(st)
            if r==SQLITE_DONE {return result}
            guard r==SQLITE_ROW,let p=sqlite3_column_text(st,5) else{throw Issue.query}
            let peer=String(cString:p)
            let body:String
            if let t=sqlite3_column_text(st,3) {
                body=String(cString:t)
                if body.utf8.count != sqlite3_column_bytes(st,3) {continue}
            }else if let data=sqlite3_column_blob(st,4) {
                // Apple's legacy typedstream. Read the NSString length, never instantiate archived classes.
                guard let value=Self.plain(Data(bytes:data,count:Int(sqlite3_column_bytes(st,4)))) else{continue}
                body=value
            }else{continue}
            result.append(.init(row:sqlite3_column_int64(st,0),time:Double(sqlite3_column_int64(st,1))/1e9+Date.timeIntervalBetween1970AndReferenceDate,fromMe:sqlite3_column_int(st,2)==1,body:body,peer:peer))
        }
    }
    static func plain(_ d:Data)->String? {
        guard d.count<50000,let ns=d.range(of:Data("NSString".utf8)),let head=d.range(of:Data([1,43]),in:ns.upperBound..<d.count) else{return nil}
        var i=head.upperBound
        guard i<d.count else{return nil}
        var n=Int(d[i]);i+=1
        if n==129 {
            guard i+2<=d.count else{return nil}
            n=Int(d[i])+256*Int(d[i+1]);i+=2
        } else if n>=128 {return nil}
        guard n>0,n<=3000,i+n<=d.count else{return nil}
        return String(data:d[i..<i+n],encoding:.utf8)
    }
}

extension DB {
    // Non-identifying diagnostics only for a current pairing or rehearsal challenge, never for approval text.
    func pairStatus(_ q: Request, pin: String?=nil) throws -> String {
        guard ((q.kind=="pair" && q.text.hasPrefix("【Codex 配对】")) || (q.kind=="test" && pin != nil && q.text.hasPrefix("【Codex 测试】"))),q.valid(Date().timeIntervalSince1970) else {return "inactive"}
        let sql="""
        SELECT m.is_from_me,m.is_sent,c.style,c.guid LIKE 'iMessage;-;%',c.guid LIKE 'any;-;%',
        c.service_name='iMessage',c.service_name='any',m.item_type,m.associated_message_type,
        COALESCE(m.date_edited,0)<>0,COALESCE(m.date_retracted,0)<>0,COALESCE(m.error,0)<>0,
        m.text,m.attributedBody
        FROM message m JOIN chat_message_join j ON m.ROWID=j.message_id JOIN chat c ON c.ROWID=j.chat_id
        WHERE m.service='iMessage' AND c.style=45 AND (?4 IS NULL OR c.guid=?4) AND m.date>=?1 AND m.date<?2 AND
        (m.text LIKE '%'||?3||'%' OR (length(m.attributedBody)<50000 AND instr(m.attributedBody,cast(?3 AS blob))>0))
        ORDER BY m.date ASC LIMIT 6
        """
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&s,nil)==SQLITE_OK else {throw Issue.query}
        defer{sqlite3_finalize(s)}
        sqlite3_bind_int64(s,1,Int64((q.start-1-Date.timeIntervalBetween1970AndReferenceDate)*1e9))
        sqlite3_bind_int64(s,2,Int64((q.end-Date.timeIntervalBetween1970AndReferenceDate)*1e9))
        sqlite3_bind_text(s,3,q.code,-1,unsafeBitCast(-1,to:sqlite3_destructor_type.self))
        if let pin=pin {sqlite3_bind_text(s,4,pin,-1,unsafeBitCast(-1,to:sqlite3_destructor_type.self))}
        var out=[String]()
        while sqlite3_step(s)==SQLITE_ROW {
            let flags=(0...11).map{sqlite3_column_int(s,Int32($0))}
            let raw=sqlite3_column_text(s,12).map{String(cString:$0)}
            let attributed=sqlite3_column_blob(s,13).flatMap{Self.plain(Data(bytes:$0,count:Int(sqlite3_column_bytes(s,13))))}
            let body=raw ?? attributed ?? ""
            let verb=q.kind=="pair" ? "绑定 " : (body.hasPrefix("拒绝") ? "拒绝 ":"同意 ")
            let target=flags[0]==1 ? verb+q.code:q.text
            let match=body==target ? "exact":(Proof.canonical(body)==target ? "copied-quote":(body.filter{!$0.isWhitespace}==target.filter{!$0.isWhitespace} ? "spacing":(body==q.code ? "numberOnly":(body.contains(target) ? "extra":"mismatch"))))
            out.append("flags=\(flags) plain=\(raw != nil) decoded=\(attributed != nil) \(match)")
        }
        return out.isEmpty ? "no-matching-iMessage":out.joined(separator:" | ")
    }
}
