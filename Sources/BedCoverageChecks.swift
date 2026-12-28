import Foundation
import AudioToolbox

/// Offline native mixer checks: never creates HALOutput or plays test signals.
func testBedCoverage() throws {
    let frames=480,blocks=20
    let samples=(0..<frames).map{Float(sin(Double($0)*2*Double.pi*440/48000)*0.002)}
    let monoPCM=samples.withUnsafeBytes{Data($0)}
    func collect(_ types:[Int],gain:Float=1) throws -> [[Float]] {
        let mixer=try Mixer()
        let objects:[[String:Any]]=types.enumerated().map { index,type in
            ["object_id":String(index+1),"type":type,"position_known":false,"gain_known":true,"effective_gain":gain,"pcm_offset":index*frames*4,"pcm_bytes":frames*4]
        }
        var pcm=Data();for _ in types {pcm.append(monoPCM)}
        var result=Array(repeating:[Float](),count:outputChannels)
        for _ in 0..<blocks {
            let buffer=try mixer.render(objects:objects,pcm:pcm,frames:frames)!
            for c in 0..<outputChannels {result[c].append(contentsOf:UnsafeBufferPointer(start:buffer.floatChannelData![c],count:frames))}
        }
        return result
    }
    var singles=[Int:[[Float]]]()
    for type in bedTypes {
        let output=try collect([type]);singles[type]=output
        let energy=output.map{$0.reduce(Double(0)){$0+Double($1)*Double($1)}}
        if type != 16 || configuration.labels.contains(kAudioChannelLabel_LFEScreen) {
            try require(energy.reduce(0,+)>1e-8,"Bed type \(type) silently dropped")
        }
        if type>=8192 {
            let half=try collect([type],gain:0.5)
            var error:Float=0
            for c in 0..<outputChannels {for n in output[c].indices {error=max(error,abs(half[c][n]-output[c][n]*0.5))}}
            try require(error<0.000001,"Bed effective_gain applied incorrectly type=\(type) error=\(error)")
            if let lfe=configuration.labels.firstIndex(of:kAudioChannelLabel_LFEScreen) {try require(energy[lfe]<1e-12,"Non-LFE Bed leaked into LFE")}
        }
        print("BEDCOVERAGE type=\(type) energy=\(energy)")
    }
    let combined=try collect(bedTypes)
    var maxError:Float=0
    for c in 0..<outputChannels {for n in combined[c].indices {
        let expected=bedTypes.reduce(Float(0)){$0+singles[$1]![c][n]}
        maxError=max(maxError,abs(combined[c][n]-expected))
    }}
    try require(maxError<0.00001,"Bed mixed twice or cross-channel corruption: \(maxError)")
    for type in [8192,16384,32768,65536,131072] {
        let pair=try collect([type,type]),single=singles[type]!
        var error:Float=0
        for c in 0..<outputChannels {for n in pair[c].indices {error=max(error,abs(pair[c][n]-single[c][n]*2))}}
        try require(error<0.00001,"Same-type objects did not sum once: \(type)")
    }
    log("Bed coverage PASS: 17 static types, new-channel gain, discrete LFE, independent sum and same-type accumulation; max_sample_error=\(maxError)")
}

// Force actual reuse at full capacity, not just allocation of a fresh bus.
func testObjectRecovery() throws {
    let frames=480
    let mixer=try Mixer()
    let samples=[Float](repeating:0.01,count:frames)
    let mono=samples.withUnsafeBytes {Data($0)}
    var pcm=mono
    pcm.append(Data(count:(capacity-1)*frames*4))
    func dynamic(_ id:Int,_ offset:Int,_ x:Float)->[String:Any] {
        ["object_id":String(id),"type":1,"position":[x,0,-0.8660254],"position_known":true,
         "gain_known":true,"effective_gain":Float(1),"pcm_offset":offset*frames*4,"pcm_bytes":frames*4]
    }
    var objects=(0..<capacity).map {dynamic($0+1,$0,-0.5)}
    for _ in 0..<4 {_=try mixer.render(objects:objects,pcm:pcm,frames:frames)}
    let original=mixer.mapping
    _=try mixer.render(objects:[],pcm:Data(),frames:frames)
    try require(mixer.mapping==original,"Missing quantum object lost its bus")
    _=try mixer.render(objects:objects,pcm:pcm,frames:frames)
    mixer.retire("1")
    objects[0]=dynamic(65,0,0.5)
    let out=try mixer.render(objects:objects,pcm:pcm,frames:frames)!
    try require(mixer.mapping["65"]==original["1"],"Test did not reuse the old bus")
    if let l=configuration.labels.firstIndex(of:kAudioChannelLabel_Left),
       let r=configuration.labels.firstIndex(of:kAudioChannelLabel_Right),
       configuration.labels==[1,2,3,4,5,6,49,51] {
        let left=(0..<frames).reduce(Float(0)){$0+abs(out.floatChannelData![l][$1])}
        let right=(0..<frames).reduce(Float(0)){$0+abs(out.floatChannelData![r][$1])}
        try require(left<0.0001 && right>4,"Direction inherited on reuse: L=\(left) R=\(right)")
        log("First reused block: L=\(left) R=\(right)")
    }
    // Missing END, with the new object appearing before the surviving ones.
    objects[0]=dynamic(66,0,-0.5)
    _=try mixer.render(objects:objects,pcm:pcm,frames:frames)
    try require(mixer.mapping.count==capacity && mixer.mapping["65"]==nil,"Idle mapping not reclaimed")
    for i in 2...capacity {
        try require(mixer.mapping[String(i)]==original[String(i)],"Live object evicted")
    }
    let meters=InputMeters()
    let lfe:[String:Any]=["object_id":"99","type":16,"gain_known":true,"effective_gain":0.5,"pcm_offset":0,"pcm_bytes":frames*4]
    _=try mixer.render(objects:[lfe],pcm:mono,frames:frames,meters:meters,stream:"3")
    let report=meters.report(output:[0.0,0.003],labels:[1,4])
    try require(report.contains("lfe_blocks=1 lfe_input=0.01 lfe_gain_peak=0.005 lfe_output=0.003") && report.contains("3:99:16:0.01"),report)
    try require(meters.report(output:[0],labels:[1]).contains("lfe_blocks=0 lfe_input=0.0 lfe_gain_peak=0.0 lfe_output=n/a"),"LFE meter reset")
    var margin=BufferMargin()
    for i in 0...6 {margin.missed(now:Double(i),baseMS:20)}
    try require(margin.extraMS==40,"Margin cap")
    margin.advance(now:15)
    try require(margin.extraMS==40,"Premature decay")
    for i in 0..<8 {margin.advance(now:16+Double(i*5))}
    try require(margin.extraMS==0,"Margin did not return to baseline")
    margin.missed(now:60,baseMS:100)
    try require(margin.extraMS==0,"Exceeded maximum target")
    log("PASS object reuse, missing END, temporary absence, LFE metering and adaptive margin")
}
