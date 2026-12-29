import Foundation
import AVFoundation
import AudioToolbox
import CryptoKit
import Darwin

struct Failure: Error, CustomStringConvertible { let description: String; init(_ s: String) { description = s } }
func require(_ yes: Bool, _ why: String) throws { if !yes { throw Failure(why) } }
func check(_ s: OSStatus, _ operation: String) throws { if s != 0 { throw Failure("\(operation): OSStatus \(s)") } }
import OSTAudio
private let logQueue=DispatchQueue(label:"ost.log",qos:.utility)
private let logSlots=DispatchSemaphore(value:128)
private let logClock=ISO8601DateFormatter()
func log(_ s:String) {
    let stamp=Date()
    if s.hasPrefix("STOP:") {logQueue.sync{}}
    guard logSlots.wait(timeout:.now()) == .success else {return}
    logQueue.async {
        print("[\(logClock.string(from: stamp))] \(s)")
        fflush(stdout)
        logSlots.signal()
    }
}
func finishProcess(_ code:Int32)->Never {logQueue.sync{};Darwin.exit(code)}
func integer(_ j: [String:Any], _ key: String) throws -> Int64 {
    guard let n = j[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite,
          n.doubleValue >= 0, n.doubleValue < Double(Int64.max), n.doubleValue.rounded() == n.doubleValue else { throw Failure("Invalid integer \(key)") }
    return n.int64Value
}
func decimal(_ j: [String:Any], _ key: String) throws -> UInt64 {
    guard let s = j[key] as? String, !s.isEmpty, s.allSatisfy({ $0.isASCII && $0.isNumber }), let n = UInt64(s) else { throw Failure("Invalid decimal string \(key)") }; return n
}
func identity(_ j: [String:Any], _ key: String) throws -> String { _ = try decimal(j,key); return j[key] as! String }
func number(_ j: [String:Any], _ key: String) throws -> Float { guard let n = j[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite, abs(n.doubleValue) <= Double(Float.greatestFiniteMagnitude) else { throw Failure("Invalid \(key)") }; return n.floatValue }

final class Wire {
    let fd: Int32
    var sequence: UInt64 = 0
    var sessionKey: SymmetricKey?
    var isL2=false
    init(l2Stdin:Bool) { fd=STDIN_FILENO;isL2=true }
    init(host: String, port: UInt16, secret:String? = nil) throws {
        try require(lanIPv4(host),"OST requires LAN IPv4")
        fd = socket(AF_INET, SOCK_STREAM, 0); try require(fd >= 0,"socket")
        var connectionTimeout:UInt32=3
        setsockopt(fd,IPPROTO_TCP,TCP_CONNECTIONTIMEOUT,&connectionTimeout,4)
        var addr = sockaddr_in(); addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian
        try require(inet_pton(AF_INET, host, &addr.sin_addr) == 1,"IPv4 address required")
        let rc = withUnsafePointer(to: &addr) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd,$0,socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if rc != 0 { let why = String(cString: strerror(errno)); close(fd); throw Failure("connect: \(why)") }
        var serviceType:Int32=NET_SERVICE_TYPE_RV
        let serviceStatus=setsockopt(fd,SOL_SOCKET,SO_NET_SERVICE_TYPE,&serviceType,4)
        var noDelay:Int32=1; setsockopt(fd,IPPROTO_TCP,TCP_NODELAY,&noDelay,4)
        var receiveBuffer:Int32=1024*1024
        let bufferStatus=setsockopt(fd,SOL_SOCKET,SO_RCVBUF,&receiveBuffer,4)
        var frequentACK:Int32=1
        let ackStatus=setsockopt(fd,IPPROTO_TCP,TCP_SENDMOREACKS,&frequentACK,4)
        var actualBuffer:Int32=0,bufferSize=socklen_t(4)
        getsockopt(fd,SOL_SOCKET,SO_RCVBUF,&actualBuffer,&bufferSize)
        log("TCP tuning receive_buffer_bytes=\(actualBuffer) receive_buffer_status=\(bufferStatus) responsive_av=\(serviceStatus==0 ? "enabled" : "unavailable") sendmoreacks=\(ackStatus==0 ? "enabled" : "unavailable")")
        var noSigPipe:Int32=1; setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&noSigPipe,4)
        var timeout = timeval(tv_sec: 3,tv_usec: 0); setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
        log("OST authenticating; credentials are never logged"); sessionKey=try authenticate(secret:secret,expectedDevice:argument("--device-id"))
        timeout.tv_sec=0
        setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
    }
    deinit { if !isL2 {close(fd)} }
    func read(_ count: Int) throws -> Data {
        var d = Data(count: count); var done = 0
        try d.withUnsafeMutableBytes { p in
            while done < count { let n = recv(fd,p.baseAddress!.advanced(by: done),count-done,0)
                if n < 0 && errno == EINTR { continue }
                try require(n > 0, n == 0 ? "Incomplete session: TCP disconnected without clean END" : "TCP read: \(String(cString: strerror(errno)))"); done += n
            }
        }; return d
    }
    func readEnvelope() throws -> PackedRecord {
        if isL2 {
            func pipeRead(_ count:Int) throws -> Data {
                var d=Data(count:count),offset=0
                try d.withUnsafeMutableBytes { p in
                    while offset<count {
                        let n=Darwin.read(fd,p.baseAddress!.advanced(by:offset),count-offset)
                        if n<0 && errno==EINTR {continue}
                        try require(n>0,"L2 capture relay closed before END");offset+=n
                    }
                };return d
            }
            while true {
                let h=try pipeRead(8),type=h.l2BE(0,4),size=Int(h.l2BE(4,4))
                try require(size<=l2MaxRecord+8,"Invalid L2 relay size")
                let data=try pipeRead(size)
                if type==1 {log(String(decoding:data,as:UTF8.self));continue}
                if type==2 {throw Failure(String(decoding:data,as:UTF8.self))}
                try require(type==0 && size>=32,"Invalid L2 relay record")
                // Skip the local timestamp in place. Keep the OST/2 header and payload zero-based.
                try require(data.l2BE(8,4)==0x4f535432 && data.l2BE(12,2)==2,"Invalid OST/2 record")
                let kind=Int(data.l2BE(14,2)),length=Int(data.l2BE(16,4)),seq=data.l2BE(20,8)
                try require((1...6).contains(kind) && length>=4 && length<=4194304 && length+28==data.count,"Invalid OST/2 payload")
                return PackedRecord(header:data.subdata(in:8..<28),payload:data.subdata(in:28..<data.count),kind:kind,sequence:seq,arrived:Double(data.l2BE(0,8))/1e9)
            }
        }
        let h=try read(20)
        func be(_ a:Int,_ b:Int)->UInt64 { h[a..<b].reduce(UInt64(0)){($0<<8)|UInt64($1)} }
        try require(h.prefix(4)==Data("OST1".utf8),"Bad magic"); try require(be(4,6)==1,"Unknown version")
        let kind=Int(be(6,8)),size=Int(be(8,12)); try require((1...6).contains(kind),"Unknown message type")
        try require(size>=36 && size<=4_194_304,"Invalid payload size")
        try require(be(12,20)==sequence,"Sequence gap at \(sequence)")
        let payload=try read(size)
        let packet=PackedRecord(header:h,payload:payload,kind:kind,sequence:sequence,arrived:ProcessInfo.processInfo.systemUptime)
        sequence += 1; return packet
    }
    func decodeEnvelope(_ packet:PackedRecord) throws -> RawRecord {
        let start=ProcessInfo.processInfo.systemUptime
        if isL2 {
            var record=RawRecord(kind:packet.kind,payload:packet.payload,arrived:packet.arrived,sequence:packet.sequence)
            // The L2 worker runs for the whole session. Drain Foundation's
            // temporary JSON objects after each record, retaining the decoded result.
            record.decoded=try autoreleasepool { try decodeOST(packet.payload,kind:packet.kind,rawOnly:true) }
            record.decodeMS=(ProcessInfo.processInfo.systemUptime-start)*1000
            return record
        }
        guard let sessionKey else { throw Failure("OST authentication required") }
        let body=Data(packet.payload.dropLast(32)),tag=Data(packet.payload.suffix(32))
        try require(HMAC<SHA256>.isValidAuthenticationCode(tag,authenticating:packet.header+body,using:sessionKey),"OST record authentication failed")
        var record=RawRecord(kind:packet.kind,payload:packet.payload,arrived:packet.arrived,sequence:packet.sequence)
        record.decoded=try decodeOST(body,kind:packet.kind)
        record.decodeMS=(ProcessInfo.processInfo.systemUptime-start)*1000
        return record
    }
    func rawRecord() throws -> RawRecord { try decodeEnvelope(readEnvelope()) }
    func tcpDiagnostics()->String {
        if isL2 {return "transport=OST-L2/1"}
        var info=tcp_connection_info(),size=socklen_t(MemoryLayout<tcp_connection_info>.size)
        guard getsockopt(fd,IPPROTO_TCP,TCP_CONNECTION_INFO,&info,&size)==0 else { return "tcp_info=unavailable" }
        return "tcp_rtt_ms=\(info.tcpi_rttcur) tcp_srtt_ms=\(info.tcpi_srtt) tcp_receive_window_bytes=\(info.tcpi_rcv_wnd) tcp_rx_out_of_order_bytes=\(info.tcpi_rxoutoforderbytes)"
    }
    func record() throws -> (Int,[String:Any],Data) { try rawRecord().decode() }

}

struct RawRecord {
    let kind: Int
    let payload: Data
    let arrived: Double
    var sequence: UInt64 = 0
    var decoded: (Int,[String:Any],Data)? = nil
    var decodeMS: Double = 0
    var socketQueueMS:Double=0
    var readerIdleMS:Double=0
    var storageBytes: Int { payload.count + (decoded?.2.count ?? 0) }
    func decode() throws -> (Int,[String:Any],Data) {
        guard let decoded else { throw Failure("OST record must be authenticated and decoded before use") }
        return decoded
    }
}

struct OutputConfiguration {
    let device: AudioDeviceID
    let layout: Data
    let labels: [AudioChannelLabel]
    let format: AVAudioFormat
    let deviceRate: Double
    var channels: Int { Int(format.channelCount) }
    static func load(quiet:Bool=false) throws -> OutputConfiguration {
        var device:UInt32=0, bytes:UInt32=4
        var address=AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultOutputDevice,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&address,0,nil,&bytes,&device),"read default playback device")
        address.mSelector=kAudioDevicePropertyStreamConfiguration; address.mScope=kAudioObjectPropertyScopeOutput
        try check(AudioObjectGetPropertyDataSize(device,&address,0,nil,&bytes),"read output channel count")
        let buffers=UnsafeMutableRawPointer.allocate(byteCount:Int(bytes),alignment:8); defer { buffers.deallocate() }
        try check(AudioObjectGetPropertyData(device,&address,0,nil,&bytes,buffers),"read output streams")
        let count=UnsafeMutableAudioBufferListPointer(buffers.assumingMemoryBound(to:AudioBufferList.self)).reduce(0) { $0+Int($1.mNumberChannels) }
        try require(count > 0 && count <= 32,"Unsupported default output channel count: \(count)")
        address.mSelector=kAudioDevicePropertyPreferredChannelLayout
        let result=AudioObjectGetPropertyDataSize(device,&address,0,nil,&bytes)
        var layout:Data
        if result == 0 {
            layout=Data(count:Int(bytes))
            try layout.withUnsafeMutableBytes { try check(AudioObjectGetPropertyData(device,&address,0,nil,&bytes,$0.baseAddress!),"read preferred speaker layout") }
        } else {
            try require(count <= 2,"Multichannel default device has no speaker layout; configure it in Audio MIDI Setup")
            var acl=AudioChannelLayout(); acl.mChannelLayoutTag=count == 2 ? kAudioChannelLayoutTag_Stereo : kAudioChannelLayoutTag_Mono
            layout=withUnsafeBytes(of:&acl) { Data($0) }
        }
        var header=layout.withUnsafeBytes { $0.loadUnaligned(as:AudioChannelLayout.self) }
        if header.mChannelLayoutTag != kAudioChannelLayoutTag_UseChannelDescriptions {
            var size:UInt32=0
            let property=header.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelBitmap ? kAudioFormatProperty_ChannelLayoutForBitmap : kAudioFormatProperty_ChannelLayoutForTag
            var spec=header.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelBitmap ? header.mChannelBitmap.rawValue : header.mChannelLayoutTag
            try check(AudioFormatGetPropertyInfo(property,4,&spec,&size),"expand default channel layout")
            layout=Data(count:Int(size))
            try layout.withUnsafeMutableBytes { try check(AudioFormatGetProperty(property,4,&spec,&size,$0.baseAddress!),"expand channel labels") }
            header=layout.withUnsafeBytes { $0.loadUnaligned(as:AudioChannelLayout.self) }
        }
        try require(Int(header.mNumberChannelDescriptions) == count,"Device channel count disagrees with configured speaker layout")
        try require(layout.count >= 12+count*MemoryLayout<AudioChannelDescription>.size,"Truncated device layout")
        let labels:[AudioChannelLabel]=layout.withUnsafeBytes { raw in (0..<count).map { raw.loadUnaligned(fromByteOffset:12+$0*MemoryLayout<AudioChannelDescription>.size,as:AudioChannelDescription.self).mChannelLabel } }
        let format=layout.withUnsafeBytes { raw in AVAudioFormat(standardFormatWithSampleRate:48000,channelLayout:AVAudioChannelLayout(layout:raw.baseAddress!.assumingMemoryBound(to:AudioChannelLayout.self))) }
        var deviceRate:Double=0; bytes=8
        address.mSelector=kAudioDevicePropertyNominalSampleRate; address.mScope=kAudioObjectPropertyScopeGlobal
        try check(AudioObjectGetPropertyData(device,&address,0,nil,&bytes,&deviceRate),"read device sample rate")
        try require(deviceRate.isFinite && deviceRate >= 8000 && deviceRate <= 192000,"Unsupported output device sample rate")
        if !quiet { log("Default playback configuration: device=\(device) channels=\(count) hardware_rate=\(deviceRate) labels=\(labels)") }
        return OutputConfiguration(device:device,layout:layout,labels:labels,format:format,deviceRate:deviceRate)
    }
}
var configuration: OutputConfiguration = {
    do { return try OutputConfiguration.load() } catch { log("STOP: \(error)"); finishProcess(1) }
}()
var outputFormat: AVAudioFormat { configuration.format }
var outputChannels: Int { configuration.channels }
var outputSampleRate: Double { configuration.deviceRate }
var hardwareFormat: AVAudioFormat { configuration.layout.withUnsafeBytes { raw in AVAudioFormat(standardFormatWithSampleRate:outputSampleRate,channelLayout:AVAudioChannelLayout(layout:raw.baseAddress!.assumingMemoryBound(to:AudioChannelLayout.self))) } }
var ringCapacity: Int { Int(outputSampleRate*2) }

let mono = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
let capacity = 64
// Wine-compatible labels plus explicit bottom-speaker coordinates from
// winecoreaudio.drv spatial_transport_speaker_to_coordinates(). Core Audio uses
// +Y front, unlike Windows +Z back: these are layout coordinates, not dynamic XYZ.
let bedTypes:[Int]=[2,4,8,16,32,64,128,256,512,1024,2048,4096,8192,16384,32768,65536,131072]
let bedLabels:[AudioChannelLabel]=[kAudioChannelLabel_Left,kAudioChannelLabel_Right,kAudioChannelLabel_Center,kAudioChannelLabel_LFEScreen,kAudioChannelLabel_LeftSideSurround,kAudioChannelLabel_RightSideSurround,kAudioChannelLabel_LeftBackSurround,kAudioChannelLabel_RightBackSurround,kAudioChannelLabel_LeftTopFront,kAudioChannelLabel_RightTopFront,kAudioChannelLabel_LeftTopRear,kAudioChannelLabel_RightTopRear,kAudioChannelLabel_UseCoordinates,kAudioChannelLabel_UseCoordinates,kAudioChannelLabel_UseCoordinates,kAudioChannelLabel_UseCoordinates,kAudioChannelLabel_CenterSurround]
let bedCoordinates:[Int:[Float]]=[
    8192:[-0.3535534,0.6123724,-0.7071068],
    16384:[0.3535534,0.6123724,-0.7071068],
    32768:[-0.3535534,-0.6123724,-0.7071068],
    65536:[0.3535534,-0.6123724,-0.7071068]
]
let bedLayout:Data = {
    var data=Data(count:12+bedLabels.count*MemoryLayout<AudioChannelDescription>.size)
    data.withUnsafeMutableBytes { raw in
        raw.storeBytes(of:kAudioChannelLayoutTag_UseChannelDescriptions,toByteOffset:0,as:UInt32.self)
        raw.storeBytes(of:UInt32(bedLabels.count),toByteOffset:8,as:UInt32.self)
        for (i,label) in bedLabels.enumerated() {
            var d=AudioChannelDescription(); d.mChannelLabel=label
            if let xyz=bedCoordinates[bedTypes[i]] {
                d.mChannelFlags = .rectangularCoordinates
                d.mCoordinates=(xyz[0],xyz[1],xyz[2])
            }
            raw.storeBytes(of:d,toByteOffset:12+i*MemoryLayout<AudioChannelDescription>.size,as:AudioChannelDescription.self)
        }
    }; return data
}()
let bedFormat=bedLayout.withUnsafeBytes { AVAudioFormat(standardFormatWithSampleRate:48000,channelLayout:AVAudioChannelLayout(layout:$0.baseAddress!.assumingMemoryBound(to:AudioChannelLayout.self))) }
func windowsSpatialParameters(_ position:[Float])->(azimuth:Float,elevation:Float,distance:Float) {
    let x=Double(position[0]),y=Double(position[1]),z=Double(position[2])
    let horizontal=hypot(x,z),radius=hypot(horizontal,y)
    return (Float(atan2(x,-z)*180 / .pi),Float(atan2(y,horizontal)*180 / .pi),Float(min(radius,10000)))
}
final class Mixer {
    var unit: AudioUnit!
    var inputs=(0..<capacity).map { _ in [Float](repeating:0,count:2048) }
    var bedInputs=bedTypes.map { _ in [Float](repeating:0,count:2048) }
    private var scratch=[Float](repeating:0,count:2048)
    private var seen=Set<String>()
    private var lastUse=Array(repeating:Int64(-1),count:capacity)
    private(set) var mapping: [String:Int] = [:]

    private func inputBus(for id:String) throws -> Int {
        if let bus=mapping[id] { lastUse[bus]=rendered; return bus }
        let occupied=Set(mapping.values)
        var choice=lastUse.indices.filter { !occupied.contains($0) }.min { lastUse[$0]<lastUse[$1] }
        if choice == nil {
            // A lost END must not exhaust the pool. Never evict a current object.
            guard let victim=mapping.filter({ !seen.contains($0.key) }).min(by:{lastUse[$0.value]<lastUse[$1.value]})
                else { throw Failure("Object capacity exceeded") }
            mapping.removeValue(forKey:victim.key)
            choice=victim.value
        }
        guard let bus=choice else { throw Failure("No spatial input available") }
        if lastUse[bus] >= 0 {
            try check(AudioUnitReset(unit,kAudioUnitScope_Input,UInt32(bus)),"reset reused spatial input")
        }
        mapping[id]=bus
        lastUse[bus]=rendered
        return bus
    }
    private let renderBuffer=AVAudioPCMBuffer(pcmFormat:outputFormat,frameCapacity:2048)!
    var rendered: Int64 = 0
    var enabled = Array(repeating:false,count:capacity+1)
    var silentFrames=0
    var unknownStaticTypes=Set<Int>()
    var unsafeObjects=Set<String>()
    init() throws {
        var desc = AudioComponentDescription(componentType:kAudioUnitType_Mixer,componentSubType:kAudioUnitSubType_SpatialMixer,componentManufacturer:kAudioUnitManufacturer_Apple,componentFlags:0,componentFlagsMask:0)
        guard let c = AudioComponentFindNext(nil,&desc) else { throw Failure("AUSpatialMixer unavailable") }
        try check(AudioComponentInstanceNew(c,&unit),"create AUSpatialMixer")
        try prop(kAudioUnitProperty_ElementCount,kAudioUnitScope_Input,0,UInt32(capacity+1))
        try prop(kAudioUnitProperty_MaximumFramesPerSlice,kAudioUnitScope_Global,0,UInt32(2048))
        try prop(kAudioUnitProperty_StreamFormat,kAudioUnitScope_Output,0,outputFormat.streamDescription.pointee)
        try configuration.layout.withUnsafeBytes { raw in
            try check(AudioUnitSetProperty(unit,kAudioUnitProperty_AudioChannelLayout,kAudioUnitScope_Output,0,raw.baseAddress!,UInt32(raw.count)),"AUSpatialMixer default device layout")
        }
        try prop(kAudioUnitProperty_SpatialMixerOutputType,kAudioUnitScope_Global,0,UInt32(3)) // External speaker layout
        try prop(kAudioUnitProperty_UsesInternalReverb,kAudioUnitScope_Global,0,UInt32(0))
        for i in 0...capacity {
            let bus = UInt32(i)
            try prop(kAudioUnitProperty_StreamFormat,kAudioUnitScope_Input,bus,(i == capacity ? bedFormat : mono).streamDescription.pointee)
            if i == capacity { try bedLayout.withUnsafeBytes { raw in
                try check(AudioUnitSetProperty(unit,kAudioUnitProperty_AudioChannelLayout,kAudioUnitScope_Input,bus,raw.baseAddress!,UInt32(raw.count)),"Wine-compatible Bed input layout")
            } }
            try prop(kAudioUnitProperty_SpatializationAlgorithm,kAudioUnitScope_Input,bus,UInt32(7))
            try prop(kAudioUnitProperty_SpatialMixerSourceMode,kAudioUnitScope_Input,bus,UInt32(i == capacity ? 3 : 2))
            try prop(kAudioUnitProperty_SpatialMixerRenderingFlags,kAudioUnitScope_Input,bus,UInt32(i == capacity ? 0 : 1)) // no distance attenuation
            var cb = AURenderCallbackStruct(inputProc: { ref,_,_,bus,frames,data in
                let m = Unmanaged<Mixer>.fromOpaque(ref).takeUnretainedValue()
                guard let data else { return noErr }
                for (channel,b) in UnsafeMutableAudioBufferListPointer(data).enumerated() {
                    let samples=Int(bus) == capacity ? m.bedInputs[channel] : m.inputs[Int(bus)]
                    guard let dst=b.mData else {continue}
                    let n=min(samples.count,Int(frames))
                    if n>0 {samples.withUnsafeBytes { raw in _ = memcpy(dst,raw.baseAddress!,n*4) }}
                    if n<Int(frames) {memset(dst.advanced(by:n*4),0,(Int(frames)-n)*4)}
                }; return noErr
            },inputProcRefCon:Unmanaged.passUnretained(self).toOpaque())
            try check(AudioUnitSetProperty(unit,kAudioUnitProperty_SetRenderCallback,kAudioUnitScope_Input,bus,&cb,UInt32(MemoryLayout.size(ofValue:cb))),"input callback")
            try param(kSpatialMixerParam_ReverbBlend,bus,0)
            try param(kSpatialMixerParam_Enable,bus,0)
        }
        try check(AudioUnitInitialize(unit),"initialize AUSpatialMixer")
    }
    deinit { if let unit { AudioUnitUninitialize(unit); AudioComponentInstanceDispose(unit) } }
    func prop<T>(_ id: AudioUnitPropertyID,_ scope: AudioUnitScope,_ bus: UInt32,_ value: T) throws { var v=value; try withUnsafeBytes(of:&v) { raw in try check(AudioUnitSetProperty(unit,id,scope,bus,raw.baseAddress!,UInt32(raw.count)),"property \(id)") } }
    func param(_ id: AudioUnitParameterID,_ bus: UInt32,_ value: Float) throws { try check(AudioUnitSetParameter(unit,id,kAudioUnitScope_Input,bus,value,0),"parameter \(id)") }
    func retire(_ id: String) { mapping.removeValue(forKey:id) }
    func render(objects: [[String:Any]], pcm: Data, frames: Int, audible: Bool = true, meters:InputMeters?=nil, stream:String="") throws -> AVAudioPCMBuffer? {
        try require(frames>0 && frames<=2048,"Mixer slice size")
        for i in inputs.indices where !inputs[i].isEmpty {inputs[i].removeAll(keepingCapacity:true)}
        for i in bedInputs.indices where !bedInputs[i].isEmpty {bedInputs[i].removeAll(keepingCapacity:true)}
        seen.removeAll(keepingCapacity:true)
        try require(objects.count<=capacity && pcm.count==objects.count*frames*4,"Invalid PCM layout size")
        for obj in objects {
            let id=try identity(obj,"object_id")
            try require(seen.insert(id).inserted,"Duplicate object")
        }
        for (index,obj) in objects.enumerated() {
            guard let id=obj["object_id"] as? String else { throw Failure("Missing object ID") }
            let bytes=frames*4, offset=index*bytes
            let type = Int(try integer(obj,"type")); try require(type > 0 && (type & (type-1)) == 0,"Invalid object type bit mask")
            if type != 1 && !bedTypes.contains(type) {
                if unknownStaticTypes.insert(type).inserted { log("OST unknown Bed type=\(type); retained in transport verification, muted for rendering") }; continue
            }
            // Apple x64 and arm64 are little endian. Copy once without alignment assumptions.
            scratch.withUnsafeMutableBytes { dst in
                pcm.withUnsafeBytes { src in _ = memcpy(dst.baseAddress!,src.baseAddress!.advanced(by:offset),bytes) }
            }
            var peak:Float=0
            for sample in scratch.prefix(frames) {
                if !sample.isFinite { peak = .nan; break }
                peak=max(peak,abs(sample))
            }
            let known=obj["gain_known"] as? Bool == true && !(obj["effective_gain"] is NSNull)
            let effective=try known ? number(obj,"effective_gain") : nil
            meters?.observe(stream:stream,object:id,type:type,peak:peak,gain:effective)
            if !peak.isFinite {
                if unsafeObjects.insert(id).inserted { log("OST renderer muted unsafe nonfinite object; PCM checksum remains bit-exact object_id=\(id)") }; continue
            }
            guard let gain=effective else {continue}
            try require(gain >= 0,"Negative gain")
            if type != 1,let index=bedTypes.firstIndex(of:type) {
                // Keep LFE discrete: if the device has no LFE, do not mix it into front speakers.
                if type == 16 && !configuration.labels.contains(kAudioChannelLabel_LFEScreen) { continue }
                if audible {
                    if bedInputs[index].isEmpty {
                        bedInputs[index].append(contentsOf:scratch.prefix(frames))
                        bedInputs[index].withUnsafeMutableBufferPointer { p in for n in 0..<frames {p[n] *= gain} }
                    } else {
                        bedInputs[index].withUnsafeMutableBufferPointer { p in for n in 0..<frames {p[n] += scratch[n]*gain} }
                    }
                }
                continue
            }
            guard obj["position_known"] as? Bool == true else { continue }
            guard let xyz = obj["position"] as? [NSNumber], xyz.count == 3, xyz.allSatisfy({$0.doubleValue.isFinite && abs($0.doubleValue) < 1e6}) else { throw Failure("Invalid XYZ") }
            let position=xyz.map(\.floatValue)
            let bus=try inputBus(for:id)
            if audible {
                inputs[bus].append(contentsOf:scratch.prefix(frames))
                inputs[bus].withUnsafeMutableBufferPointer { p in for n in 0..<frames {p[n] *= gain} }
            }
            let spatial=windowsSpatialParameters(position)
            try param(kSpatialMixerParam_Azimuth,UInt32(bus),spatial.azimuth)
            try param(kSpatialMixerParam_Elevation,UInt32(bus),spatial.elevation)
            try param(kSpatialMixerParam_Distance,UInt32(bus),spatial.distance)
        }
        if !audible { return nil }
        for bus in 0...capacity {
            let active = bus == capacity ? bedInputs.contains{!$0.isEmpty} : !inputs[bus].isEmpty
            if enabled[bus] != active { try param(kSpatialMixerParam_Enable,UInt32(bus),active ? 1 : 0); enabled[bus]=active }
        }
        let out=renderBuffer;out.frameLength=AVAudioFrameCount(frames)
        var ts = AudioTimeStamp(); ts.mSampleTime=Double(rendered); ts.mFlags = .sampleTimeValid
        var flags = AudioUnitRenderActionFlags()
        silentFrames=(inputs.allSatisfy{$0.isEmpty} && bedInputs.allSatisfy{$0.isEmpty}) ? silentFrames+frames : 0
        if silentFrames <= 2048 {
            try check(AudioUnitRender(unit,&flags,&ts,0,UInt32(frames),out.mutableAudioBufferList),"spatial render")
        } else {
            for buffer in UnsafeMutableAudioBufferListPointer(out.mutableAudioBufferList) { if let p=buffer.mData { memset(p,0,Int(buffer.mDataByteSize)) } }
        }
        rendered += Int64(frames)
        for c in 0..<outputChannels { for n in 0..<frames { try require(out.floatChannelData![c][n].isFinite,"Mixer overflow") } }
        return out
    }
}

let args=CommandLine.arguments
// L2 reads, decodes and schedules audio on this same worker.
func runReceiverWorker() {
let host=args.count > 1 ? args[1] : "192.0.2.1"
let port=args.count > 2 ? UInt16(args[2]) ?? 47186 : 47186
 do {
    if args.contains("--verify-l2") { try verifyL2Pipe() }
    else if args.contains("--verify-only") { try verifyOST(host:host,port:port,key:args.contains("--l2-stdin") ? nil : try suppliedPairingKey()) }
    else if args.contains("--test-device-frames") {
        let output=try CoreOutput()
        let seconds=args.contains("--monitor-callbacks") ? 10 : 1
        for _ in 0..<seconds {
            Thread.sleep(forTimeInterval:1)
            let stats=output.reportCallbacks()
            try require(stats.count>0 && stats.mismatches==0,"Missing or mismatched HAL callbacks")
        }
        let actual=output.callbackFrames
        try require(actual>0 && String(actual)==argument("--device-frames"),"Unexpected callback size \(actual)")
        log("HAL callback PASS frames=\(actual)")
    }
    else if args.contains("--test-recovery") {
        try require(canConcealSourceGap(12000) && !canConcealSourceGap(12001),"250 ms source gap boundary")
        try require(recoveryLead(target:0.030,queued:0.047)==0.012,"Backlog recovery margin")
        try require(recoveryLead(target:0.030,queued:0)==0.030,"No backlog recovery")
        let output=try CoreOutput(startDevice:false),keep=4800
        output.cursor=Int64(output.size-100)
        let data=(0..<outputChannels).map { Array(repeating:Float($0+1),count:6000) }
        try output.write(data,at:output.cursor)
        output.retainBridge(frames:keep)
        for c in 0..<outputChannels { for n in 0..<output.size {
            let index=Int((output.cursor+Int64(n)) % Int64(output.size))
            let expected:Float=n>=keep ? 0 : n>=keep-240 ? Float(c+1)*Float(keep-n)/240 : Float(c+1)
            try require(abs(ostInspect(output.timeline,Int32(index),Int32(c))-expected)<0.00001,"Recovery wrap/fade/preservation mismatch")
        } }
        var timings=[Double]()
        for _ in 0..<100 {
            let start=ProcessInfo.processInfo.systemUptime; output.retainBridge(frames:keep)
            timings.append((ProcessInfo.processInfo.systemUptime-start)*1000)
        }
        timings.sort(); try require(timings[95]<5,"Recovery critical section exceeds audio callback budget")
        log("Recovery PASS wrapped ring, preserved bridge and fade; median_ms=\(timings[50]) p95_ms=\(timings[95])")
    }
    else if args.contains("--test-directions") {
        let tests:[(String,[Float])]=[
            ("front_left",[-0.5,0,-0.8660254]),("front_right",[0.5,0,-0.8660254]),
            ("front_center",[0,0,-1]),("side_left",[-1,0,0]),("side_right",[1,0,0]),
            ("back_left",[-0.5,0,0.8660254]),("back_right",[0.5,0,0.8660254]),("back_center",[0,0,1]),
            ("top_left",[-0.7071068,0.7071068,0]),("top_right",[0.7071068,0.7071068,0]),
            ("top_front_left",[-0.3535534,0.7071068,-0.6123724]),("top_front_right",[0.3535534,0.7071068,-0.6123724]),
            ("top_back_left",[-0.3535534,0.7071068,0.6123724]),("top_back_right",[0.3535534,0.7071068,0.6123724]),("origin",[0,0,0])]
        let frames=480
        let samples=(0..<frames).map { Float(sin(Double($0)*2*Double.pi*440/48000)*0.01) }
        let pcm=samples.withUnsafeBytes { Data($0) }
        for (name,position) in tests {
            let wine=windowsSpatialParameters(position)
            print("PARAMETERS \(name) azimuth=\(wine.azimuth) elevation=\(wine.elevation) distance=\(wine.distance)")
            let mixer=try Mixer()
            let obj:[String:Any]=["object_id":"1","type":1,"position":position,"position_known":true,"gain_known":true,"effective_gain":Float(1),"pcm_offset":0,"pcm_bytes":frames*4]
            var energy=Array(repeating:Double(0),count:outputChannels)
            for _ in 0..<20 {
                let buffer=try mixer.render(objects:[obj],pcm:pcm,frames:frames)!
                for c in 0..<outputChannels { for n in 0..<frames { let sample=Double(buffer.floatChannelData![c][n]); energy[c] += sample*sample } }
            }
            let row:[String:Any]=["case":name,"position":position,"labels":configuration.labels,"energy":energy]
            let data=try JSONSerialization.data(withJSONObject:row,options:.sortedKeys)
            print("DIRECTION "+String(decoding:data,as:UTF8.self)); fflush(stdout)
        }
        for type in bedTypes {
            let mixer=try Mixer()
            let obj:[String:Any]=["object_id":"2","type":type,"position_known":false,"gain_known":true,"effective_gain":Float(1),"pcm_offset":0,"pcm_bytes":frames*4]
            var energy=Array(repeating:Double(0),count:outputChannels)
            for _ in 0..<20 {
                let buffer=try mixer.render(objects:[obj],pcm:pcm,frames:frames)!
                for c in 0..<outputChannels { for n in 0..<frames { let sample=Double(buffer.floatChannelData![c][n]); energy[c] += sample*sample } }
            }
            let row:[String:Any]=["case":"bed_\(type)","labels":configuration.labels,"energy":energy]
            print("DIRECTION "+String(decoding:try JSONSerialization.data(withJSONObject:row,options:.sortedKeys),as:UTF8.self))
        }
    }
    else if args.contains("--test-object-recovery") {try testObjectRecovery()}
    else if args.contains("--test-bed-coverage") {try testBedCoverage()}
    else if args.contains("--test-layout") {
        let frames=480
        let samples=Array(repeating:Float(0.01),count:frames)
        let pcm=samples.withUnsafeBytes { Data($0) }
        let mapping=Dictionary(uniqueKeysWithValues:zip(bedLabels,bedTypes).filter{$0.0 != kAudioChannelLabel_UseCoordinates})
        for (c,label) in configuration.labels.enumerated() {
            guard let type=mapping[label] else { continue }
            let mixer=try Mixer()
            let object:[String:Any]=["object_id":"1","type":type,"position_known":false,"gain_known":true,"effective_gain":Float(1),"pcm_offset":0,"pcm_bytes":frames*4]
            let buffer=try mixer.render(objects:[object],pcm:pcm,frames:frames)!
            for channel in 0..<outputChannels { for n in 0..<frames {
                try require(abs(buffer.floatChannelData![channel][n]-(channel == c ? 0.01 : 0)) < 0.00001,"Static speaker/LFE routing mismatch at channel \(channel)")
            } }
            log("Speaker routing PASS channel=\(c+1) label=\(label)")
        }
        if let top=configuration.labels.firstIndex(of:kAudioChannelLabel_LeftTopMiddle) {
            let mixer=try Mixer()
            let obj:[String:Any]=["object_id":"99","type":1,"position":[Float(-1),1,0],"position_known":true,"gain_known":true,"effective_gain":Float(1),"pcm_offset":0,"pcm_bytes":frames*4]
            var energy=Array(repeating:Float(0),count:outputChannels)
            for _ in 0..<10 {
                let b=try mixer.render(objects:[obj],pcm:pcm,frames:frames)!
                for c in 0..<outputChannels { for n in 0..<frames { energy[c] += b.floatChannelData![c][n]*b.floatChannelData![c][n] } }
            }
            try require(energy[top] > 0 && energy[top] == energy.max(),"Elevated source did not render to configured top speaker: \(energy)")
            log("Height rendering PASS energy=\(energy)")
        }
        let output=try CoreOutput()
        var channels=Array(repeating:Array(repeating:Float(0),count:480),count:outputChannels)
        for c in 0..<outputChannels { channels[c]=Array(repeating:Float(c+1)*0.001,count:480) }
        try output.write(channels,at:output.position()+Int64(outputSampleRate*0.05))
        Thread.sleep(forTimeInterval:0.15)
        try require(output.peak() > Float(outputChannels)*0.0009,"Multichannel HAL callback did not consume signal")
        log("Default speaker layout and HAL multichannel tests passed")
    } else if args.contains("--benchmark") {
        let mixer=try Mixer(), frames=480, blocks=1000
        let samples=(0..<frames*32).map { Float(sin(Double($0)*2*Double.pi*440/48000)*0.001) }
        let pcm=samples.withUnsafeBytes { Data($0) }
        let objects:[[String:Any]]=(0..<32).map { i in ["object_id":String(i),"type":1,"position":[Float(i % 5)-2,0,-1],"position_known":true,"gain_known":true,"effective_gain":Float(1),"pcm_offset":i*frames*4,"pcm_bytes":frames*4] }
        let start=ProcessInfo.processInfo.systemUptime
        var peak:Float=0
        for _ in 0..<blocks {
            let b=try mixer.render(objects:objects,pcm:pcm,frames:frames)!
            peak=max(peak,abs(b.floatChannelData![0][0]))
        }
        let elapsed=ProcessInfo.processInfo.systemUptime-start
        log("Benchmark 32 objects: mean_quantum_ms=\(elapsed*1000/Double(blocks)) realtime_budget_ms=10 speed=\(Double(blocks)*0.01/elapsed)x peak=\(peak)")
    } else if args.contains("--test-mixer") {
        let mixer=try Mixer()
        let frames=480
        var peak:Float=0
        for block in 0..<20 {
            let samples=(0..<frames).map { Float(sin(Double(block*frames+$0)*2*Double.pi*440/48000)*0.05) }
            let pcm=samples.withUnsafeBytes { Data($0) }
            let object:[String:Any]=["object_id":"1","type":1,"position":[Float(-1),0,-1],"position_known":true,"gain_known":true,"effective_gain":Float(1),"pcm_offset":0,"pcm_bytes":frames*4]
            let buffer=try mixer.render(objects:[object],pcm:pcm,frames:frames)!
            for c in 0..<outputChannels { for n in 0..<frames { peak=max(peak,abs(buffer.floatChannelData![c][n])) } }
        }
        try require(peak > 0.001,"AUSpatialMixer produced silence")
        log("AUSpatialMixer signal test passed, peak=\(peak)")
    } else if args.contains("--test-tone") {
        let output=try CoreOutput()
        let tone=(0..<Int(outputSampleRate)).map { Float(sin(Double($0)*2*Double.pi*440/outputSampleRate)*0.05) }
        try output.write(Array(repeating:tone,count:outputChannels),at:output.position()+Int64(outputSampleRate*0.1))
        Thread.sleep(forTimeInterval:1.2)
        let peak=output.peak(); try require(peak > 0.04,"Core Audio callback did not consume test signal; cursor=\(output.position()) peak=\(peak)")
        log("Core Audio test tone delivered, device_peak=\(peak)")
    } else { try Receiver().run(host:host,port:port,key:args.contains("--l2-stdin") ? nil : try suppliedPairingKey()) }
    finishProcess(0)
} catch { log("STOP: \(error)"); finishProcess(String(describing:error).hasPrefix("connect:") ? 2 : 1) }

}
if args.contains("--l2-stdin") {
    let worker = Thread { runReceiverWorker() }
    worker.name = "OST L2 playback"
    worker.stackSize = 2 * 1024 * 1024
    worker.qualityOfService = .userInteractive
    worker.start()
} else {
    DispatchQueue.global(qos:.userInitiated).async { runReceiverWorker() }
}
CFRunLoopRun()
