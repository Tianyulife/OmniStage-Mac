import Foundation
import AVFoundation
import AudioToolbox
import Darwin
import OSTAudio

// A bounded multichannel timeline consumed directly by Core Audio's output render callback.
final class CoreOutput {
    var unit: AudioUnit!
    let size=ringCapacity
    let timeline:UnsafeMutablePointer<OSTTimeline>
    let channelCount=outputChannels
    var callbackFrames:UInt32 {ostFrames(timeline)}
    func reportCallbacks() -> (count:UInt32, mismatches:UInt32) {
        let stats=ostTakeCallbacks(timeline)
        let count=UInt32(truncatingIfNeeded:stats), mismatches=UInt32(stats>>32)
        let latest=count == 0 ? 0 : callbackFrames
        log("HAL callbacks frames=\(latest) count=\(count) mismatches=\(mismatches) requested=\(timeline.pointee.requestedFrames)")
        return (count,mismatches)
    }
    var cursor:Int64 {
        get { position() }
        set { precondition(unit == nil); ostSeekTest(timeline,newValue) }
    }
    init(startDevice:Bool=true) throws {
        guard let storage=ostNew(Int32(size),Int32(channelCount)) else {throw Failure("CoreAudio timeline allocation")}
        timeline=storage
        if !startDevice { return }
        var desc = AudioComponentDescription(componentType:kAudioUnitType_Output,componentSubType:kAudioUnitSubType_HALOutput,componentManufacturer:kAudioUnitManufacturer_Apple,componentFlags:0,componentFlagsMask:0)
        guard let c=AudioComponentFindNext(nil,&desc) else { throw Failure("Core Audio DefaultOutput unavailable") }
        try check(AudioComponentInstanceNew(c,&unit),"create DefaultOutput")
        var device=configuration.device, deviceBytes=UInt32(MemoryLayout<AudioDeviceID>.size)
        var enabled:UInt32=1, disabled:UInt32=0
        try check(AudioUnitSetProperty(unit,kAudioOutputUnitProperty_EnableIO,kAudioUnitScope_Output,0,&enabled,4),"enable HAL output")
        try check(AudioUnitSetProperty(unit,kAudioOutputUnitProperty_EnableIO,kAudioUnitScope_Input,1,&disabled,4),"disable HAL input")
        try check(AudioUnitSetProperty(unit,kAudioOutputUnitProperty_CurrentDevice,kAudioUnitScope_Global,0,&device,deviceBytes),"bind HAL device")
        // Request the period from the process that owns the HAL output unit.
        let defaultFrames = CommandLine.arguments.contains("--l2-stdin") ? String(OutputBuffer.defaultFrames) : nil
        if let raw=argument("--device-frames") ?? defaultFrames {
            guard var requested=UInt32(raw), OutputBuffer.options.contains(Int(requested)) else {
                throw Failure("--device-frames requires 32, 64, 128, 256 or 512")
            }
            timeline.pointee.requestedFrames=requested
            var key=AudioObjectPropertyAddress(mSelector:kAudioDevicePropertyBufferFrameSize,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
            let status=AudioObjectSetPropertyData(device,&key,0,nil,4,&requested)
            if status != noErr {log("HAL buffer request \(requested) rejected (OSStatus \(status)), using device setting")}
        }
        var format=withExtendedLifetime(hardwareFormat) { $0.streamDescription.pointee }
        try check(AudioUnitSetProperty(unit,kAudioUnitProperty_StreamFormat,kAudioUnitScope_Input,0,&format,UInt32(MemoryLayout.size(ofValue:format))),"Core Audio output format")
        try configuration.layout.withUnsafeBytes { raw in
            try check(AudioUnitSetProperty(unit,kAudioUnitProperty_AudioChannelLayout,kAudioUnitScope_Input,0,raw.baseAddress!,UInt32(raw.count)),"HAL configured speaker layout")
        }
        // Identity channel map preserves the default device's configured speaker order.
        var channelMap=(0..<outputChannels).map { Int32($0) }
        try channelMap.withUnsafeMutableBytes { raw in
            try check(AudioUnitSetProperty(unit,kAudioOutputUnitProperty_ChannelMap,kAudioUnitScope_Input,0,raw.baseAddress!,UInt32(raw.count)),"HAL identity channel map")
        }
        var cb = AURenderCallbackStruct(inputProc: { ref,_,_,_,frames,data in
            if let data {ostConsume(ref.assumingMemoryBound(to:OSTTimeline.self),data,frames)}
            return noErr
        },inputProcRefCon:UnsafeMutableRawPointer(timeline))
        try check(AudioUnitSetProperty(unit,kAudioUnitProperty_SetRenderCallback,kAudioUnitScope_Input,0,&cb,UInt32(MemoryLayout.size(ofValue:cb))),"Core Audio output callback")
        try check(AudioUnitInitialize(unit),"initialize DefaultOutput")
        try check(AudioOutputUnitStart(unit),"start Core Audio device")
        var bytes=UInt32(MemoryLayout<AudioDeviceID>.size)
        try check(AudioUnitGetProperty(unit,kAudioOutputUnitProperty_CurrentDevice,kAudioUnitScope_Global,0,&device,&bytes),"current output device")
        var address=AudioObjectPropertyAddress(mSelector:kAudioObjectPropertyName,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?; bytes=UInt32(MemoryLayout.size(ofValue:name))
        let result=AudioObjectGetPropertyData(device,&address,0,nil,&bytes,&name)
        var latencyFields=[String]()
        for (key,selector,scope) in [("hal_buffer_frames",kAudioDevicePropertyBufferFrameSize,kAudioObjectPropertyScopeGlobal),("hal_safety_frames",kAudioDevicePropertySafetyOffset,kAudioObjectPropertyScopeOutput),("hal_device_latency_frames",kAudioDevicePropertyLatency,kAudioObjectPropertyScopeOutput)] {
            var value:UInt32=0,propertyBytes:UInt32=4
            var property=AudioObjectPropertyAddress(mSelector:selector,mScope:scope,mElement:kAudioObjectPropertyElementMain)
            if AudioObjectGetPropertyData(device,&property,0,nil,&propertyBytes,&value)==0 {latencyFields.append("\(key)=\(value)")}
        }
        log("HAL latency \(latencyFields.joined(separator:" ")); virtual/downstream latency not included")
        log("Core Audio output started: device=\(device) name=\(result == 0 ? (name?.takeUnretainedValue() as String? ?? "Unknown") : "Unknown") Float32 \(outputChannels) channels \(outputSampleRate)Hz labels=\(configuration.labels)")
    }
    deinit {
        if let unit { AudioOutputUnitStop(unit); AudioUnitUninitialize(unit); AudioComponentInstanceDispose(unit) }
        ostFree(timeline)
    }
    func position()->Int64 {ostPos(timeline)}
    func reset(){ostBridge(timeline,0)}
    func retainBridge(frames:Int){ostBridge(timeline,Int32(max(0,min(size,frames))))}
    func writeInterleaved(_ samples:[Float],count:Int,at start:Int64)throws{
        guard count>0 else {return}
        guard count<=size && samples.count>=count*channelCount &&
            samples.withUnsafeBufferPointer({ostWrite(timeline,start,$0.baseAddress,Int32(count))})
            else {throw Failure("Core Audio ring buffer outside bounds")}
    }
    func write(_ channels:[[Float]],at start:Int64)throws{
        try require(channels.count==channelCount && channels.allSatisfy{$0.count==channels[0].count},"Output channel count mismatch")
        let n=channels[0].count
        var flat=[Float](repeating:0,count:n*channelCount)
        for c in channels.indices {for i in 0..<n {flat[i*channelCount+c]=channels[c][i]}}
        try writeInterleaved(flat,count:n,at:start)
    }
    func takePeaks()->[Float] {(0..<channelCount).map{ostPeak(timeline,Int32($0),true)}}
    func peak()->Float {(0..<channelCount).reduce(Float(0)){max($0,ostPeak(timeline,Int32($1),false))}}
}

// Core Audio property queries can block. Only the render thread applies changes.
final class OutputMonitor: @unchecked Sendable {
    private let lock=NSLock()
    private var latest:OutputConfiguration?
    private let timer=DispatchSource.makeTimerSource(queue:DispatchQueue(label:"ost.output.monitor",qos:.utility))
    init() {
        timer.schedule(deadline:.now()+0.5,repeating:0.5)
        timer.setEventHandler { [weak self] in
            guard let self else {return}
            let snapshot=try? OutputConfiguration.load(quiet:true)
            self.lock.lock()
            self.latest=snapshot
            self.lock.unlock()
        }
        timer.resume()
    }
    deinit { timer.cancel() }
    func take() -> OutputConfiguration? {
        guard lock.try() else {return nil}
        defer { latest=nil; lock.unlock() }
        return latest
    }
}
