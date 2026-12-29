import Foundation
@main struct Tests {
 static func main() throws {
    var window=L2RecordWindow()
    window.insert(1,data:Data([1]),now:0)
    try l2Require(window.pop(now:0.001)==nil,"wait for earlier record")
    window.insert(0,data:Data([0]),now:0.002)
    try l2Require(window.pop(now:0.002)==Data([0]),"recover order")
    try l2Require(window.pop(now:0.002)==Data([1]),"deliver held packet")
    window.insert(1,data:Data([1]),now:0.003)
    window.insert(3,data:Data([3]),now:0.003)
    try l2Require(window.pop(now:0.007)==Data([3]) && window.gaps==1,"bounded gap recovery")
    let source=try l2MAC("02:00:00:00:00:01"),destination=try l2MAC("02:00:00:00:00:02"),session=Data(0..<16)
    let payload=Data((0..<61440).map{UInt8(truncatingIfNeeded:$0)})
    let frames=try l2Frames(destination:destination,source:source,kind:4,session:session,sequence:42,payload:payload,stamp:123)
    let r=L2Reassembler()
    var result:Data?
    for frame in frames.reversed() {result=try r.add(L2Fragment(frame),now:1) ?? result}
    try l2Require(result==payload && r.bytes==0,"Reordering reconstruction")
    let duplicate=L2Reassembler(),f=try L2Fragment(frames[0])
    _=try duplicate.add(f,now:1);_=try duplicate.add(f,now:1)
    try l2Require(duplicate.duplicates==1,"Duplicate handling")
    var corrupt=frames[0];corrupt[70]^=1
    do {_=try L2Fragment(corrupt);throw L2Failure("Accepted bad CRC")}catch let e as L2Failure {try l2Require(e.description=="L2 CRC mismatch","CRC rejection")}
    duplicate.expire(1.051);try l2Require(duplicate.expired==1 && duplicate.bytes==0,"50ms expiry")
    let bounded=L2Reassembler()
    let large=Data(repeating:1,count:600000)
    for seq in 0..<20 {
      let first=try l2Frames(destination:destination,source:source,kind:4,session:session,sequence:UInt64(seq),payload:large,stamp:123)[0]
      _=try bounded.add(L2Fragment(first),now:2)
    }
    try l2Require(bounded.pending.count<=16 && bounded.bytes<=8*1024*1024 && bounded.evicted>0,"Reassembly memory cap")
    let small=try l2Frames(destination:destination,source:source,kind:4,session:session,sequence:99,payload:Data([1,2,3]),stamp:123)[0]
    try l2Require(try bounded.add(L2Fragment(small),now:2)==Data([1,2,3]),"Incomplete older records must not block")
    // Retain the previous result while a same-sized record reuses the slot.
    let reuse=L2Reassembler()
    var retained:Data?
    for frame in frames { retained=try reuse.add(L2Fragment(frame),now:3) }
    let changed=Data(repeating:77,count:payload.count)
    let nextFrames=try l2Frames(destination:destination,source:source,kind:4,session:session,sequence:43,payload:changed,stamp:124)
    var reused:Data?
    for frame in nextFrames.reversed() { reused=try reuse.add(L2Fragment(frame),now:3.01) }
    try l2Require(retained==payload && reused==changed && reuse.bytes==0,"Reused buffer isolation")
    print("PASS native L2 framing, CRC, reorder, duplicates, expiry, memory cap and buffer reuse")
    guard CommandLine.arguments.count > 1 else { return }
    try l2Require(CommandLine.arguments.count == 3, "Expected input and output fixture paths")
    let fixture=try JSONSerialization.jsonObject(with:Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))) as! [String:Any]
    let cross=L2Reassembler();var crossResult:Data?
    for text in fixture["frames"] as! [String] {crossResult=try cross.add(L2Fragment(Data(base64Encoded:text)!),now:3) ?? crossResult}
    try l2Require(crossResult==Data(base64Encoded:fixture["payload"] as! String),"Python to Swift framing")
    let out:[String:Any]=["frames":frames.map{$0.base64EncodedString()},"payload":payload.base64EncodedString()]
    try JSONSerialization.data(withJSONObject:out).write(to:URL(fileURLWithPath:CommandLine.arguments[2]))
    print("PASS external frame compatibility")
 }
}
