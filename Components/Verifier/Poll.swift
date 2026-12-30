import Foundation
import SQLite3

// Treat Messages extension archives as untrusted data. No class instantiation.
enum PollCodec {
    static func parse(_ payload:Data)->[[String:Any]] {
        var budget=240, results=[[String:Any]]()
        func descend(_ v:Any,_ depth:Int) {
            guard depth<11,budget>0 else{return}
            budget-=1
            if let obj=v as? [String:Any] {
                if let item=obj["item"] as? [String:Any] {results.append(item)}
                for child in obj.values {descend(child,depth+1)}
            } else if let a=v as? [Any] {
                for child in a.prefix(160) {descend(child,depth+1)}
            } else if let d=v as? Data, d.count>1,d.count<=524288 {
                if let j=try? JSONSerialization.jsonObject(with:d) {descend(j,depth+1)}
                else if let p=try? PropertyListSerialization.propertyList(from:d,options:[],format:nil) {descend(p,depth+1)}
                else if let str=String(data:d,encoding:.utf8),str.hasPrefix("data:") {descend(str,depth+1)}
            } else if let str=v as? String,str.utf8.count<=524288 {
                func decode(_ raw:String) {
                    var txt=(raw.removingPercentEncoding ?? raw).replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")
                    if txt.hasPrefix("{") {descend(Data(txt.utf8),depth+1);return}
                    txt+=String(repeating:"=",count:(4-txt.count%4)%4)
                    if let decoded=Data(base64Encoded:txt) {descend(decoded,depth+1)}
                }
                if str.hasPrefix("data:"),let comma=str.firstIndex(of:","){
                    decode(String(str[str.index(after:comma)...].prefix{$0 != "?" && $0 != "#"}))
                } else if str.contains("?"),let u=URLComponents(string:str) {
                    for param in u.queryItems ?? [] where ["definition","response"].contains(param.name) {
                        if let value=param.value {decode(value)}
                    }
                } else if str.hasPrefix("{") {decode(str)}
            }
        }
        descend(payload,0)
        return results
    }
}
struct PollRecord {
    let row:Int64, time:Double, mine:Bool, sent:Bool, clean:Bool, kind:Int, poll:Bool
    let guid:String, parent:String, items:[[String:Any]]
    var options:[(id:String,label:String)] {
        guard let a=items.first?["orderedPollOptions"] as? [[String:Any]] else {return []}
        return a.compactMap{ v in
            guard let k=v["optionIdentifier"] as? String,let t=v["text"] as? String else{return nil}
            return (k,t)
        }
    }
    var vote:[String]? {
        guard let list=items.first?["votes"] as? [[String:Any]] else {return nil}
        let ids=list.compactMap{$0["voteOptionIdentifier"] as? String}
        return ids.count==list.count ? ids:nil
    }
}
extension DB {
    func polls(start:Double,end:Double,pin:String) throws -> [PollRecord] {
        guard end>start,end-start<=1800 else{throw Issue.invalid}
        let sql="""
        SELECT m.ROWID,m.date,m.is_from_me,m.is_sent,COALESCE(m.associated_message_type,0),m.guid,
        m.associated_message_guid,m.balloon_bundle_id, m.payload_data, m.message_summary_info,
        COALESCE(m.date_edited,0)=0 AND COALESCE(m.date_retracted,0)=0 AND COALESCE(m.error,0)=0 AND COALESCE(m.item_type,0)=0
        FROM message m JOIN chat_message_join j ON m.ROWID=j.message_id JOIN chat c ON c.ROWID=j.chat_id
        WHERE m.date>=?1 AND m.date<?2 AND m.service='iMessage' AND c.style=45 AND c.guid=?3
        AND (m.balloon_bundle_id LIKE '%com.apple.messages.Polls' OR m.associated_message_type=4000)
        ORDER BY m.date,m.ROWID LIMIT 33
        """
        var st:OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&st,nil)==SQLITE_OK else {throw Issue.query}
        defer{sqlite3_finalize(st)}
        sqlite3_bind_int64(st,1,Int64((start-Date.timeIntervalBetween1970AndReferenceDate)*1e9))
        sqlite3_bind_int64(st,2,Int64((end-Date.timeIntervalBetween1970AndReferenceDate)*1e9))
        sqlite3_bind_text(st,3,pin,-1,unsafeBitCast(-1,to:sqlite3_destructor_type.self))
        func txt(_ i:Int32)->String {sqlite3_column_text(st,i).map{String(cString:$0)} ?? ""}
        func num(_ i:Int32)->Int {Int(sqlite3_column_int(st,i))}
        func unpack(_ i:Int32)->[[String:Any]] {
            let size=Int(sqlite3_column_bytes(st,i))
            guard size>0,size<=524288,let ptr=sqlite3_column_blob(st,i) else{return []}
            return PollCodec.parse(Data(bytes:ptr,count:size))
        }
        var a=[PollRecord]()
        while true {
            let rc=sqlite3_step(st)
            if rc==SQLITE_DONE{return a}
            guard rc==SQLITE_ROW,a.count<32 else{throw Issue.query}
            let x=unpack(8)
            let parent=txt(6)
            a.append(PollRecord(row:sqlite3_column_int64(st,0),time:Double(sqlite3_column_int64(st,1))/1e9+Date.timeIntervalBetween1970AndReferenceDate,mine:num(2)==1,sent:num(3)==1,clean:num(10)==1,kind:num(4),poll:txt(7).split(separator:":").last=="com.apple.messages.Polls",guid:txt(5),parent:parent.hasPrefix("p:0/") ? String(parent.dropFirst(4)):parent,items:x.isEmpty ? unpack(9):x))
        }
    }
}

extension Request {
    var pollText:String {
        guard kind=="live" else{return text}
        return text.replacingOccurrences(of:"前回复「同意 "+code+"」",with:"前点选下方投票，或回复「同意 "+code+"」")
    }
    func original(_ body:String)->Bool {body==text || body==pollText}
}
struct PollCandidate:Equatable {
    let answer:String
    let voteID:String
}
struct VoteGate {
    private var previous:PollCandidate?
    private var since:Double=0
    mutating func receive(_ proposal:PollCandidate?,uptime:Double)->String? {
        if previous != proposal {
            previous=proposal;since=uptime
            return nil
        }
        if uptime-since<4 {return nil}
        return proposal?.answer
    }
    static func check(_ q:Request,_ rows:[Bubble],_ records:[PollRecord],pin:String,now:Double)->(PollCandidate?,String) {
        guard q.kind=="live",q.valid(now),q.text.hasPrefix("【Codex 审批】"),!pin.isEmpty else{return (nil,"inactive")}
        let cards=rows.filter{!$0.fromMe && q.original($0.body) && $0.peer==pin && $0.time>=q.start-1 && $0.time<=now+1 && $0.time<q.end}
        guard cards.count==1,let card=cards.first else{return (nil,"card-count-\(cards.count)-rows-\(rows.count)")}
        let labels=["同意 "+q.code,"拒绝 "+q.code]
        let roots=records.filter{$0.kind==0 && !$0.mine && $0.poll && $0.options.contains{labels.contains($0.label)}}
        guard roots.count==1,let root=roots.first else{return (nil,"poll-count-\(roots.count)")}
        guard root.row>card.row,root.time>=card.time,root.time<q.end,root.clean,!root.guid.isEmpty,root.parent.isEmpty,root.items.count==1,
              let raw=root.items.first?["orderedPollOptions"] as? [Any],raw.count==2,root.options.map({$0.label})==labels,
              Set(root.options.map{$0.id}).count==2, !root.options.contains(where:{$0.id.isEmpty}) else{return (nil,"invalid-poll")}
        let events=records.filter{$0.parent==root.guid}
        guard !events.isEmpty else{return (nil,"awaiting-vote")}
        guard events.allSatisfy({$0.mine && $0.sent && $0.poll && $0.kind==4000 && $0.items.count==1 && $0.clean && $0.row>root.row && $0.time>=root.time && $0.time<q.end && $0.time<=now+1 && !$0.guid.isEmpty && $0.options.isEmpty && $0.vote != nil}),
              let last=events.last,let ids=last.vote,ids.count==1,let index=root.options.firstIndex(where:{$0.id==ids[0]}) else{return (nil,"no-unique-valid-vote")}
        return (PollCandidate(answer:index==0 ? "allow":"deny",voteID:last.guid),"single-vote")
    }
}
