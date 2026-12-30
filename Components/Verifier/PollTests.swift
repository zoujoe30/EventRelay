import Foundation
@main struct PollTests {
    static func main() throws {
        let q=Request(text:"【Codex 审批】读取时间。请在 12:00:00 前回复「同意 00123456」或「拒绝 00123456」。仅本次有效。",code:"00123456",kind:"live",start:50,end:195)
        let p="any;-;sample"
        let card=Bubble(row:3,time:60,fromMe:false,body:q.pollText,peer:p)
        func payload(_ o: [String:Any]) -> [[String:Any]] {
            let json=try! JSONSerialization.data(withJSONObject:["item":o,"version":1])
            let d=try! PropertyListSerialization.data(fromPropertyList:["$objects":["data:application/json;base64,"+json.base64EncodedString()]],format:.binary,options:0)
            return PollCodec.parse(d)
        }
        let orig=PollRecord(row:4,time:65,mine:false,sent:false,clean:true,kind:0,poll:true,guid:"123",parent:"",items:payload(["orderedPollOptions":[["text":"同意 "+q.code,"optionIdentifier":"A"],["text":"拒绝 "+q.code,"optionIdentifier":"B"]]]))
        func v(_ ids:[String],_ me:Bool=true,_ par:String="123",_ clean:Bool=true,_ sent:Bool=true,_ row:Int64=5)->PollRecord {
            PollRecord(row:row,time:68,mine:me,sent:sent,clean:clean,kind:4000,poll:true,guid:"abc",parent:par,items:payload(["votes":ids.map{["voteOptionIdentifier":$0]}]))
        }
        func vote(_ a:[PollRecord],_ c:[Bubble]?=nil,_ now:Double=70)->PollCandidate? {
            VoteGate.check(q,c ?? [card],a,pin:p,now:now).0
        }
        let yes=v(["A"]),no=v(["B"])
        assert(vote([orig,yes])?.answer=="allow")
        assert(vote([orig,no])?.answer=="deny")
        assert(vote([orig,yes],[])==nil)
        assert(vote([orig,yes],[card,card])==nil)
        assert(vote([orig,yes],nil,196)==nil)
        assert(vote([orig,yes],[Bubble(row:1,time:60,fromMe:false,body:"另一命令",peer:p)])==nil)
        assert(vote([orig,yes],[Bubble(row:3,time:60,fromMe:false,body:q.pollText,peer:"different")])==nil)
        for a in [[orig],[yes],[orig,orig,yes],[orig,v(["A","B"])],[orig,v(["X"])],[orig,v(["A"],false)],[orig,v(["A"],true,"x")],[orig,v(["A"],true,"123",false)],[orig,v(["A"],true,"123",true,false)],[orig,v(["A"],true,"123",true,true,2)],[orig,yes,v([])]] {
            assert(vote(a)==nil)
        }
        var timer=VoteGate()
        assert(timer.receive(vote([orig,yes]),uptime:1)==nil)
        assert(timer.receive(vote([orig,yes]),uptime:4.9)==nil)
        assert(timer.receive(vote([orig,yes,v([])]),uptime:5)==nil)
        assert(timer.receive(vote([orig,no]),uptime:6)==nil)
        assert(timer.receive(vote([orig,no]),uptime:10)=="deny")
        print("PASS 23 poll checks: allow, deny, exact card, origin, transport, associations, ambiguity, expiration and stability")
    }
}
