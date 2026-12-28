import Foundation
import Darwin

/// No JSON/crypto/renderer work is performed by the socket-draining thread.
struct PackedRecord {
    let header:Data
    let payload:Data
    let kind:Int
    let sequence:UInt64
    let arrived:Double
    var readerIdleMS:Double=0
}

/// Fixed-capacity FIFO with O(1) push/pop. Producers never wait for consumers.
private final class RecordBuffer<T>: @unchecked Sendable {
    struct Item {
        let value:T
        let bytes:Int
        let received:Double
        let stream:String?
        let frames:Int64
    }
    let condition=NSCondition()
    private var slots:[Item?]
    private var head=0,tail=0,count=0,bytes=0,audioCount=0
    private var frames=[String:Int64]()
    private var error:Error?,terminalError:Error?,ended=false
    let limit:Int
    init(capacity:Int,bytes:Int) { slots=Array(repeating:nil,count:capacity); limit=bytes }
    func push(_ value:T,bytes weight:Int,received:Double,stream:String?=nil,frames blockFrames:Int64=0) throws {
        condition.lock(); defer { condition.unlock() }
        if let error { throw error }; try require(!ended,"OST queue is closed")
        try require(count<slots.count && bytes+weight<=limit,"OST bounded receive queue exhausted")
        slots[tail]=Item(value:value,bytes:weight,received:received,stream:stream,frames:blockFrames)
        tail=(tail+1)%slots.count; count += 1; bytes += weight
        if let stream { frames[stream,default:0] += blockFrames; audioCount += 1 }
        condition.signal()
    }
    func next() throws -> (T,Int,Double,Double) {
        condition.lock(); defer { condition.unlock() }
        while count==0 && !ended && error==nil { condition.wait() }
        if let error { throw error }
        if count==0 { throw terminalError ?? Failure("OST queue ended without record") }
        let item=slots[head]!; slots[head]=nil; head=(head+1)%slots.count; count -= 1; bytes -= item.bytes
        if let stream=item.stream {
            frames[stream,default:0] -= item.frames; audioCount -= 1
            if frames[stream]==0 { frames.removeValue(forKey:stream) }
        }
        let queueMS=Double(frames.values.max() ?? 0)/48
        let ageMS=max(0,(ProcessInfo.processInfo.systemUptime-item.received)*1000)
        return (item.value,audioCount,queueMS,ageMS)
    }
    func finish(_ failure:Error?=nil) { condition.lock(); terminalError=failure; ended=true; condition.broadcast(); condition.unlock() }
    func fail(_ failure:Error) { condition.lock(); if error==nil { error=failure }; condition.broadcast(); condition.unlock() }
}

final class RecordInbox: @unchecked Sendable {
    private let packets=RecordBuffer<PackedRecord>(capacity:128,bytes:8*1024*1024)
    private let decoded=RecordBuffer<RawRecord>(capacity:256,bytes:16*1024*1024)
    private let state=NSLock()
    private var cancelled=false
    private let wire:Wire
    init(_ wire:Wire) {
        self.wire=wire
        if wire.isL2 {return}
        let reader=Thread { [self] in
            var lastCompletion=ProcessInfo.processInfo.systemUptime
            do {
                while !isCancelled {
                    let begin=ProcessInfo.processInfo.systemUptime
                    var packet=try wire.readEnvelope()
                    packet.readerIdleMS=max(0,(begin-lastCompletion)*1000)
                    lastCompletion=packet.arrived
                    try packets.push(packet,bytes:20+packet.payload.count,received:packet.arrived)
                    if packet.kind==3 || packet.kind==4 { packets.finish(); return }
                }
            } catch {
                // Preserve record order: a complete received packet must be authenticated
                // before a later EOF/read error can replace its failure reason.
                if String(describing:error).contains("bounded receive queue") { abort(error) }
                else { packets.finish(error) }
            }
        }
        reader.name="OST TCP reader"; reader.qualityOfService = .userInteractive
        let decoder=Thread { [self] in
            var count=0
            do {
                while !isCancelled {
                    let (packet,_,_,queueMS)=try packets.next()
                    // Test-only fault injection proves socket reads continue while decoding pauses.
                    if count==2,let text=argument("--test-decode-stall-ms"),let delay=Double(text),delay>0,delay<=1000 { Thread.sleep(forTimeInterval:delay/1000) }
                    count += 1
                    var record=try wire.decodeEnvelope(packet)
                    record.socketQueueMS=max(queueMS,(ProcessInfo.processInfo.systemUptime-packet.arrived)*1000-record.decodeMS)
                    record.readerIdleMS=packet.readerIdleMS
                    let j=record.decoded!.1
                    var stream:String?,frames:Int64=0
                    if record.kind==2,let id=j["stream_id"] as? String,let n=j["frames"] as? NSNumber,n.int64Value>0,n.int64Value<=2048 { stream=id; frames=n.int64Value }
                    try decoded.push(record,bytes:record.storageBytes,received:record.arrived,stream:stream,frames:frames)
                    if record.kind==3 || record.kind==4 { decoded.finish(); return }
                }
            } catch { abort(error) }
        }
        decoder.name="OST authenticated decoder"; decoder.qualityOfService = .userInitiated
        decoder.start(); reader.start()
    }
    private var isCancelled:Bool { state.lock(); defer { state.unlock() }; return cancelled }
    private func abort(_ error:Error) {
        packets.fail(error); decoded.fail(error)
        if !wire.isL2 {shutdown(wire.fd,SHUT_RD)}
    }
    func next() throws -> (RawRecord,Int,Double) {
        if wire.isL2 {
            var record=try wire.rawRecord()
            record.socketQueueMS=max(0,(ProcessInfo.processInfo.systemUptime-record.arrived)*1000-record.decodeMS)
            return (record,0,record.socketQueueMS)
        }
        let (record,pending,queueMS,_)=try decoded.next()
        return (record,pending,queueMS)
    }
    func cancel() {
        state.lock(); cancelled=true; state.unlock()
        abort(Failure("OST receiver cancelled"))
    }
}
