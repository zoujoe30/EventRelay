import Foundation
import SQLite3
@main struct Verify {
static func main() throws {
    let now=Date().timeIntervalSince1970
    let q=Request(text:"【Codex 测试】\u{4e00}次 01234567",code:"01234567",kind:"test",start:now-10,end:now+5)
    let p="iMessage;-;test"
    let a=Bubble(row:1,time:now-8,fromMe:false,body:q.text,peer:p)
    let b=Bubble(row:2,time:now,fromMe:true,body:"同意 01234567",peer:p)
    assert(Proof.decision(q,[a,b],p)?.0=="allow")
    assert(Proof.decision(q,[a,b],nil)==nil)
    assert(Proof.decision(q,[b],p)==nil)
    assert(Proof.decision(q,[a,b],"different")==nil)
    var z=b;z.body="拒绝 01234567"
    assert(Proof.decision(q,[a,b,z],p)?.0=="deny")
    z=b;z.fromMe=false;assert(Proof.decision(q,[a,z],p)==nil)
    z=b;z.time=now+11;assert(Proof.decision(q,[a,z],p)==nil)
    z=b;z.peer="other";assert(Proof.decision(q,[a,z],p)==nil)
    z=b;z.time=now-9;assert(Proof.decision(q,[a,z],p)==nil)
    z=b;z.row=0;assert(Proof.decision(q,[a,z],p)==nil)
    z=b;z.body="同意";assert(Proof.decision(q,[a,z],p)==nil)
    z=b;z.body="同意 11234567";assert(Proof.decision(q,[a,z],p)==nil)
    z=b;z.body="刚才同意 01234567";assert(Proof.decision(q,[a,z],p)==nil)
    let raw=Data("NSString".utf8)+Data([1,43,UInt8(b.body.utf8.count)])+Data(b.body.utf8)
    assert(DB.plain(raw)==b.body)
    assert(DB.plain(Data(raw.dropLast()))==nil)
    let dbfile=URL(fileURLWithPath:CommandLine.arguments[1])
    var db:OpaquePointer?
    precondition(sqlite3_open(dbfile.path,&db)==SQLITE_OK)
    let t=Int64(Date().timeIntervalSinceReferenceDate*1e9)
    let sql="""
    CREATE TABLE message (date integer,is_from_me integer,text text,attributedBody blob,service text,associated_message_type integer,item_type integer,date_edited integer,date_retracted integer,error integer,is_sent integer);
    CREATE TABLE chat (guid text,style int,service_name text);
    CREATE TABLE chat_message_join (chat_id integer,message_id integer);
    INSERT INTO chat VALUES ('iMessage;-;test',45,'iMessage');
    INSERT INTO message VALUES (\(t-1000000000),0,'\(q.text)',NULL,'iMessage',0,0,0,0,0,0);
    INSERT INTO message VALUES (\(t),1,'\(b.body)',NULL,'iMessage',0,0,0,0,0,1);
    INSERT INTO chat_message_join VALUES (1,1),(1,2);
    """
    precondition(sqlite3_exec(db,sql,nil,nil,nil)==SQLITE_OK)
    sqlite3_close(db)
    let source=try DB(dbfile.path)
    let rows=try source.rows(q,pin:p)
    assert(Proof.decision(q,rows,p)?.0=="allow")
    var writer:OpaquePointer?
    precondition(sqlite3_open(dbfile.path,&writer)==SQLITE_OK)
    defer{ sqlite3_close(writer) }
    func update(_ change:String) {
        precondition(sqlite3_exec(writer,change,nil,nil,nil)==SQLITE_OK)
    }
    let more="any;-;test"
    update("UPDATE chat SET guid='any;-;test'")
    let pair=Request(text:"【Codex 配对】测试 01234567",code:q.code,kind:"pair",start:q.start,end:q.end)
    update("UPDATE message SET text='\(pair.text)' WHERE is_from_me=0; UPDATE message SET text='绑定 01234567' WHERE is_from_me=1")
    let pairRows=try source.rows(pair,pin:nil)
    assert(Proof.decision(pair,pairRows,nil)?.0=="paired")
    let diag=try source.pairStatus(pair)
    assert(!diag.contains(pair.code) && !diag.contains(more) && diag.contains("exact"))
    update("UPDATE message SET text='\(q.text)' WHERE is_from_me=0; UPDATE message SET text='同意 01234567' WHERE is_from_me=1")
    func check(_ match:Bool, _ id:String=more) throws {
        let r=try source.rows(q,pin:id)
        assert((Proof.decision(q,r,id)?.0=="allow")==match)
    }
    try check(true)
    try check(false,p)
    update("UPDATE message SET service='SMS' WHERE is_from_me=1")
    try check(false)
    update("UPDATE message SET service='iMessage'; UPDATE chat SET style=43")
    try check(false)
    update("UPDATE chat SET style=45; UPDATE message SET date_edited=1 WHERE is_from_me=1")
    try check(false)
    update("UPDATE message SET date_edited=0,date_retracted=1 WHERE is_from_me=1")
    try check(false)
    update("UPDATE message SET date_retracted=0,is_sent=0 WHERE is_from_me=1")
    try check(false)
    update("UPDATE message SET is_sent=1,error=1 WHERE is_from_me=1")
    try check(false)
    for text in ["「同意 01234567","同意 01234567」","「同意 01234567」"] {
        z=b;z.body=text;assert(Proof.decision(q,[a,z],p)?.0=="allow")
    }
    for text in ["「拒绝 01234567」同意 01234567","「同意 01234567」？","「「同意 01234567」「","「同意 01234568","不同意 01234567"] {
        z=b;z.body=text;assert(Proof.decision(q,[a,z],p)==nil)
    }
    print("PASS 34 tests · strict reply, peer, direction, challenge, ordering, deny, expiry, typedstream, SQLite, unified chat, transport, edit, retraction, delivery")
}
}
