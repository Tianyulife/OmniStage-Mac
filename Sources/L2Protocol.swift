import Foundation
import CZlib
struct L2Failure:Error,CustomStringConvertible { let description:String; init(_ s:String){description=s} }
func l2Require(_ condition:Bool,_ message:String) throws { if !condition { throw L2Failure(message) } }
extension Data {
    func l2BE(_ start:Int,_ count:Int)->UInt64 { self[start..<start+count].reduce(0){($0<<8)|UInt64($1)} }
    mutating func l2Append(_ n:UInt64,_ count:Int) { for i in (0..<count).reversed() { append(UInt8(truncatingIfNeeded:n >> (8*i))) } }
}
func l2MAC(_ text:String) throws -> Data {
    let parts=text.split(separator:":");try l2Require(parts.count==6,"Invalid MAC")
    let bytes=parts.compactMap{UInt8($0,radix:16)};try l2Require(bytes.count==6 && bytes[0]&1==0 && bytes.contains(where:{$0 != 0}),"Invalid unicast MAC")
    return Data(bytes)
}
func l2MACText(_ value:Data)->String { value.map{String(format:"%02x",$0)}.joined(separator:":") }
func l2CRC(_ d:Data)->UInt32 { d.withUnsafeBytes { UInt32(crc32(0,$0.bindMemory(to:Bytef.self).baseAddress,uInt(d.count))) } }
let l2MaxRecord=4*1024*1024+20
struct L2Fragment {
    let destination:Data,source:Data,session:Data,payload:Data
    let kind:Int,sequence:UInt64,total:Int,offset:Int,index:Int,count:Int,stamp:UInt64
    init(_ frame:Data) throws {
        try l2Require(frame.count>=70,"Truncated L2 frame")
        destination=frame.subdata(in:0..<6);source=frame.subdata(in:6..<12)
        kind=Int(frame[19]);session=frame.subdata(in:22..<38);sequence=frame.l2BE(38,8)
        total=Int(frame.l2BE(46,4));offset=Int(frame.l2BE(50,4));index=Int(frame.l2BE(58,2));count=Int(frame.l2BE(60,2));stamp=frame.l2BE(62,8)
        try l2Require(frame.l2BE(12,2)==0x88b5 && frame.subdata(in:14..<18)==Data("OSTL".utf8) && frame[18]==1 && frame.l2BE(20,2)==0,"Invalid L2 header")
        try l2Require((1...7).contains(kind) && (1...l2MaxRecord).contains(total) && count==(total+1443)/1444 && index<count && offset==index*1444 && (kind==4 || count==1),"Invalid L2 fragmentation")
        try l2Require(source[0]&1==0 && source.contains(where:{$0 != 0}),"Invalid source MAC")
        let size=min(1444,total-offset)
        try l2Require(frame.count>=70+size,"Truncated L2 payload")
        payload=frame[70..<70+size]
        try l2Require(l2CRC(payload)==UInt32(frame.l2BE(54,4)),"L2 CRC mismatch")
    }
}
func l2Frames(destination:Data,source:Data,kind:Int,session:Data,sequence:UInt64,payload:Data,stamp:UInt64=DispatchTime.now().uptimeNanoseconds) throws -> [Data] {
    try l2Require(destination.count==6 && source.count==6 && session.count==16 && (1...7).contains(kind) && (1...l2MaxRecord).contains(payload.count) && (kind==4 || payload.count<=1444),"Invalid L2 message")
    let count=(payload.count+1443)/1444
    return (0..<count).map { index in
        let offset=index*1444,part=payload.subdata(in:offset..<min(offset+1444,payload.count))
        var d=destination+source;d.l2Append(0x88b5,2);d.append(Data("OSTL".utf8));d.append(1);d.append(UInt8(kind));d.l2Append(0,2);d.append(session);d.l2Append(sequence,8);d.l2Append(UInt64(payload.count),4);d.l2Append(UInt64(offset),4);d.l2Append(UInt64(l2CRC(part)),4);d.l2Append(UInt64(index),2);d.l2Append(UInt64(count),2);d.l2Append(stamp,8);d.append(part);return d
    }
}
final class L2Reassembler {
    struct Key:Hashable {
        let source:Data, session:Data, sequence:UInt64, kind:Int
    }
    final class Entry {
        var first:Double=0, stamp:UInt64=0, received=0
        var data:Data
        var seen:[Bool]
        var total:Int { data.count }
        init(_ f:L2Fragment) {
            data=Data(count:f.total)
            seen=Array(repeating:false,count:f.count)
        }
    }
    // Capture thread only. Data copy-on-write protects any retained result.
    private var spare:Entry?
    var pending=[Key:Entry](),bytes=0,expired=0,evicted=0,duplicates=0
    func expire(_ now:Double) { for (key,e) in pending where now-e.first>=0.05 { bytes-=e.total;pending.removeValue(forKey:key);expired+=1 } }
    func add(_ f:L2Fragment,now:Double) throws -> Data? {
        expire(now)
        let key=Key(source:f.source,session:f.session,sequence:f.sequence,kind:f.kind)
        if pending[key]==nil {
            while pending.count>=16 || bytes+f.total>8*1024*1024 {
                guard let oldest=pending.min(by:{$0.value.first<$1.value.first}) else { break }
                bytes-=oldest.value.total;pending.removeValue(forKey:oldest.key);evicted+=1
            }
            let entry:Entry
            if let cached=spare, cached.total==f.total {
                entry=cached
                for i in entry.seen.indices { entry.seen[i]=false }
            } else {
                entry=Entry(f)
            }
            spare=nil
            entry.first=now
            entry.stamp=f.stamp
            entry.received=0
            pending[key]=entry
            bytes+=f.total
        }
        let e=pending[key]!
        try l2Require(e.total==f.total && e.seen.count==f.count && e.stamp==f.stamp,"Conflicting L2 fragments")
        let range=f.offset..<(f.offset+f.payload.count)
        if e.seen[f.index] {
            try l2Require(e.data[range]==f.payload,"Conflicting L2 duplicate")
            duplicates+=1
            return nil
        }
        e.data.replaceSubrange(range,with:f.payload)
        e.seen[f.index]=true
        e.received+=1
        guard e.received==f.count else {return nil}
        pending.removeValue(forKey:key)
        bytes-=e.total
        if e.total<=256*1024 { spare=e }
        return e.data
    }
}

// Completed records may arrive out of order even after fragment reassembly.
// Preserve the original ingress timestamp so waiting counts against playout.
struct L2RecordWindow {
    private var pending=[UInt64:(time:Double,data:Data)]()
    private var bytes=0
    private(set) var next:UInt64=0
    private(set) var gaps:UInt64=0
    mutating func insert(_ sequence:UInt64, data:Data, now:Double) {
        guard sequence>=next, sequence<UInt64.max, pending[sequence]==nil else {return}
        pending[sequence]=(now,data)
        bytes+=data.count
    }
    mutating func pop(now:Double, force:Bool=false)->Data? {
        guard !pending.isEmpty else {return nil}
        if pending[next]==nil {
            guard force || pending.count>=16 || bytes>=4*1024*1024 ||
                pending.values.contains(where:{ now-$0.time >= 0.003 }) else {return nil}
            let first=pending.keys.min()!
            gaps+=first-next
            next=first
        }
        let item=pending.removeValue(forKey:next)!
        next+=1
        bytes-=item.data.count
        return item.data
    }
}
