import Foundation
import AVFoundation
import AudioToolbox
import Darwin
import CryptoKit

final class Stream {
    // The source time and output position of the same submitted sample.
    var anchor:(seconds:Double,frame:Int64)?
    var previousSourceTime:Double?
    var previousTimedArrival:Double?
    var lastArrival = 0.0
    let mixer: Mixer
    var next: Int64 = 0, quantum: Int64 = 0
    var started=false, nextOutput: Int64=0
    var resumeLocally=false
    func resetClock() {
        anchor=nil
        started=false
        resumeLocally=false
        lowBufferActive=false
        rate=1
        phase=0
        previous=Array(repeating:0,count:outputChannels)
    }
    var lowBufferActive=false
    var rate: Double=1, phase: Double=0
    var previous = Array(repeating:Float(0),count:outputChannels)
    init() throws { mixer=try Mixer() }
    var samples=[Float](repeating:0,count:outputChannels*(Int(ceil(2048*outputSampleRate/(48000*0.997)))+4))
    func resample(_ buffer:AVAudioPCMBuffer)->Int {
        let count=previous.count,step=rate*48000/outputSampleRate
        let frames=Int(buffer.frameLength),channels=buffer.floatChannelData!
        var n=0
        samples.withUnsafeMutableBufferPointer { dest in
            while phase < Double(frames-1) {
                let i=Int(floor(phase)),t=Float(phase-Double(i))
                for c in 0..<count {
                    let a=i<0 ? previous[c] : channels[c][i]
                    dest[n*count+c]=a+(channels[c][i+1]-a)*t
                }
                n+=1; phase+=step
            }
        }
        phase-=Double(frames)
        for c in 0..<count {previous[c]=channels[c][frames-1]}
        return n
    }
}

// start_frame is always measured at the sender's 48 kHz.
func canConcealSourceGap(_ frames:Int64)->Bool { frames <= 48_000 / 4 }

func recoveryLead(target:Double,queued:Double) -> Double {
    // Leave a scheduling margin even when several blocks are already waiting.
    min(target,max(0.012,target-max(0,queued)))
}

final class Receiver {
    var output: CoreOutput!
    var streams: [String:Stream] = [:]
    private var ended = Set<String>()
    private var endedOrder = [String]()
    private var oldestEnd = 0
    private func markEnded(_ id:String) {
        guard ended.insert(id).inserted else { return }
        if endedOrder.count < 4096 { endedOrder.append(id); return }
        ended.remove(endedOrder[oldestEnd])
        endedOrder[oldestEnd] = id
        oldestEnd = (oldestEnd+1) % endedOrder.count
    }
    private func refreshOutput(_ next:OutputConfiguration) throws {
        // Only the render thread changes the format. HAL callbacks use their own ring.
        output=nil
        meters=InputMeters()
        configuration=next
        output=try CoreOutput()
        epochQPC=nil
        drainingUntil=0
        for id in Array(streams.keys) {
            guard let old=streams[id] else {continue}
            let fresh=try Stream()
            fresh.next=old.next
            fresh.quantum=old.quantum
            fresh.lastArrival=old.lastArrival
            streams[id]=fresh
        }
        log("Output reconfigured device=\(next.device) rate=\(next.deviceRate) labels=\(next.labels)")
    }
    // Rendered samples belong to CoreOutput. Only their drain deadline survives stream end.
    private var drainingUntil: Int64 = 0
    private var scheduledEnd: Int64 {
        streams.values.reduce(drainingUntil) { max($0, $1.nextOutput) }
    }
    var digest = SHA256()
    var bytes: Int64 = 0, quanta: Int64 = 0
    var frequency: UInt64 = 0, epochQPC: UInt64?, epochFrame: Int64 = 0
    // Match the time carried by the first PCM sample, not its later packet arrival.
    private var pcmReadAge=0.010
    private var syncSamples=0
    private var maxSyncFrames:Int64=0
    private var meters=InputMeters()
    private var margin=BufferMargin()
    private let baseBuffer:Double = {
        let isL2=CommandLine.arguments.contains("--l2-stdin")
        let fallback=isL2 ? Double(OutputBuffer.defaultPlaybackMS) : 100.0
        let requested=Double(argument("--buffer-ms") ?? "") ?? fallback
        return (requested.isFinite ? max(isL2 ? 5 : 20,min(200,requested)) : fallback)/1000
    }()
    var targetBuffer:Double {baseBuffer+Double(margin.extraMS)/1000}
    private func missedDeadline(l2:Bool, fallback:Double)->Double {
        underruns+=1
        guard l2 && !strictPlayout else {return fallback}
        margin.missed(now:ProcessInfo.processInfo.systemUptime,baseMS:Int((baseBuffer*1000).rounded()))
        log("Diagnostics target_buffer_ms=\(Int((targetBuffer*1000).rounded())) adaptive_extra_ms=\(margin.extraMS)")
        return targetBuffer
    }
    var playoutLimit:Double {CommandLine.arguments.contains("--l2-stdin") ? max(0.08,targetBuffer+0.04) : 0.30}
    var rebuffers = 0
    var transportBaseline: Double?, previousArrival: Double?
    var maxProcessMS: Double = 0, maxArrivalGapMS: Double = 0, maxIngressMS: Double = 0
    var maxDecodeMS:Double=0,maxSocketQueueMS:Double=0,maxReaderIdleMS:Double=0
    var statsStart=ProcessInfo.processInfo.systemUptime, statsBytes=0, statsQuanta=0
    var underruns=0, overruns=0, lowBufferEvents=0
    var playoutSkippedFrames:Int64=0
    var staleSourceFrames:Int64=0
    var catchUpMS=0.0
    var skipMetrics:String {
        let staleMS=Double(staleSourceFrames)/48
        return String(format:"playout_skipped_ms=%.1f stale_source_ms=%.1f catch_up_ms=%.1f",catchUpMS+staleMS,staleMS,catchUpMS)
    }
    // Mixed samples cannot be unmixed. Preserve the other streams and append
    // after any frames already submitted by this stream.
    func recover(_ stream:Stream, local:Bool, lead:Double, reason:String) {
        guard local else { reanchor(reason); return }
        stream.resetClock()
        stream.nextOutput=max(stream.nextOutput,output.position()+Int64(lead*outputSampleRate))
        stream.started=true
        log("Stream recovery: \(reason)")
    }
    let strictPlayout=CommandLine.arguments.contains("--strict-playout")
    func reanchor(_ reason: String) {
        rebuffers += 1
        output.retainBridge(frames:Int(targetBuffer*outputSampleRate))
        for st in streams.values { st.resetClock(); st.nextOutput=0 }
        drainingUntil=0
        epochQPC=nil
        log("Reanchor #\(rebuffers): \(reason); target=\(Int((targetBuffer*1000).rounded()))ms")
    }
    func clear() { streams.removeAll(); output=nil }
    func run(host: String,port: UInt16,key:String? = nil) throws {
        defer { clear() }
        // Prepare mixer before connecting: sender starts capture immediately on accept.
        // Create both spatial mixers before the first packet deadline.
        var spares=[try Stream()]
        if CommandLine.arguments.contains("--l2-stdin") { spares.append(try Stream()) }
        output = try CoreOutput()
        log("Playback target_ms=\(Int((targetBuffer*1000).rounded())) limit_ms=\(Int(playoutLimit*1000)); local buffer only, not end-to-end delay")
        log("AUSpatialMixer ready: 48kHz, default speaker layout \(outputChannels) channels, distance attenuation/reverb off; LFE discrete")
        let wire = try CommandLine.arguments.contains("--l2-stdin") ? Wire(l2Stdin:true) : Wire(host:host,port:port,secret:key); log(wire.isL2 ? "雷电 L2 渲染器就绪，等待 BPF 发现及 Windows 确认" : "Connected \(host):\(port); 等待发送端确认（HELLO 前不播放，等待不限时）")
        let (type,hello,_) = try wire.record(); try require(type == 1,"HELLO must be first")
        try require(hello["protocol"] as? String == (wire.isL2 ? "OST/2" : "OST/1"),"HELLO protocol mismatch")
        do {
            try require(hello["compression"] as? String == (wire.isL2 ? "raw" : "OST-Lossless/1") && hello["silent_object_pruning"] as? Bool == false,"OST requires lossless all-captured-blocks mode")
        }
        try require(try integer(hello,"sample_rate") == 48000,"Only 48000 Hz supported")
        try require(try integer(hello,"object_channels") == 1,"Only mono objects supported")
        let independent = wire.isL2 && (hello["independent_pcm_stream"] as? Int)==1
        if independent { log("Independent PCM lane 1; shared QPC timeline") }
        frequency = try decimal(hello,"qpc_frequency"); try require(frequency > 0,"Zero QPC frequency")
        // Sender format spellings are checked from the real HELLO before accepting PCM.
        guard let format = hello["pcm_format"] as? String else { throw Failure("Missing PCM format") }
        try require(["f32le","float32le","float32_le","float32-le"].contains(format.lowercased()),"Unsupported PCM format: \(format)")
        log("HELLO \(hello)")
        var timeout = timeval(tv_sec:10,tv_usec:0)
        setsockopt(wire.fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
        let inbox=RecordInbox(wire)
        defer { inbox.cancel() }
        let monitor=OutputMonitor()
        if wire.isL2 { log(AudioScheduling.playback.enable()) }
        while true {
            let (record,pending,receiveQueueMS)=try inbox.next()
            statsBytes += 20+record.payload.count
            maxDecodeMS=max(maxDecodeMS,record.decodeMS)
            maxSocketQueueMS=max(maxSocketQueueMS,record.socketQueueMS)
            maxReaderIdleMS=max(maxReaderIdleMS,record.readerIdleMS)
            let processingStart=ProcessInfo.processInfo.systemUptime
            let (kind,j,pcm) = try record.decode()
            switch kind {
            case 1: throw Failure("Duplicate HELLO")
            case 2:
                let id = try identity(j,"stream_id"); try require(!ended.contains(id),"Quantum after stream end")
                if let next=monitor.take(),
                   next.device != configuration.device || next.deviceRate != outputSampleRate || next.layout != configuration.layout {
                    spares.removeAll()
                    try refreshOutput(next)
                }
                if streams[id] == nil {
                    if wire.isL2 && streams.count >= 8 {
                        let cursor=output.position()
                        // A lost END leaves no proof of termination. Reclaim only drained,
                        // idle mixers under pressure. A later full snapshot can restore one.
                        if let idle=streams.filter({ record.arrived-$0.value.lastArrival >= 0.5 && $0.value.nextOutput <= cursor })
                            .min(by: { $0.value.lastArrival < $1.value.lastArrival }) {
                            streams.removeValue(forKey:idle.key)
                            log("L2 reclaimed idle stream \(idle.key)")
                        }
                    }
                    try require(streams.count < 8,"Stream capacity exceeded")
                    streams[id] = try spares.popLast() ?? Stream()
                }
                let s = streams[id]!
                let isolate=wire.isL2 && streams.count>1
                s.lastArrival=record.arrived
                let start = try integer(j,"start_frame"), frames = Int(try integer(j,"frames")), quantum = try integer(j,"quantum")
                try require(frames > 0 && frames <= 2048 && start >= 0 && start <= Int64.max-Int64(frames) && quantum >= 0 && quantum < Int64.max,"Invalid frame range")
                let sourceGap = start > s.next
                if wire.isL2 {
                    // Full QUANTUM snapshots restore properties even when lifecycle events were lost.
                    if start<s.next || quantum<s.quantum {log("L2 late quantum discarded stream=\(id) start_frame=\(start)");continue}
                    if start>s.next {
                        let gap=start-s.next
                        log("L2 missing_frames=\(gap) stream=\(id); silence, no PCM replay")
                        if independent && id != "1" {
                            // Empty object periods are deliberately omitted. Rejoin the
                            // current timeline without advancing or clearing the PCM lane.
                            s.resetClock()
                        } else if s.started && canConcealSourceGap(gap) {s.nextOutput += Int64(Double(gap)*outputSampleRate/48000/s.rate)}
                        else if s.started {recover(s,local:isolate,lead:targetBuffer,reason:"L2 source gap exceeds bounded concealment")}
                    }
                    s.next=start;s.quantum=quantum
                } else {try require(start == s.next && quantum == s.quantum,"Stream frame/quantum discontinuity")}
                try require(try integer(j,"sample_rate") == 48000,"Rate changed")
                let qpc = try decimal(j,"qpc")
                var captureAge:Double?
                if j["capture_qpc"] != nil {
                    let captured=try decimal(j,"capture_qpc")
                    if independent && captured>=qpc {
                        let age=Double(captured-qpc)/Double(frequency)
                        if age<=0.030 {
                            captureAge=age
                            if id=="1" { pcmReadAge=age }
                        }
                    }
                }
                let senderQueueMS: Float?
                if j["sender_queue_age_ms"] != nil {
                    let age=try number(j,"sender_queue_age_ms"); try require(age >= 0,"Negative sender queue age"); senderQueueMS=age
                } else { senderQueueMS=nil }
                statsQuanta += 1
                guard let objects = j["objects"] as? [[String:Any]], let events = j["events"] as? [[String:Any]] else { throw Failure("Missing objects/events") }
                margin.advance(now:processingStart)
                for e in events where e["event"] as? String == "object_begin" { s.mixer.retire(try identity(e,"object_id")) }
                func finishObjects() throws {
                    for o in objects where o["end_after_block"] as? Bool == true { s.mixer.retire(try identity(o,"object_id")) }
                    for e in events where e["event"] as? String == "object_end" { s.mixer.retire(try identity(e,"object_id")) }
                }
                if !wire.isL2 {try validatePCMLayout(objects,frames:frames,byteCount:pcm.count)}
                let ingressAge=ProcessInfo.processInfo.systemUptime-record.arrived
                maxIngressMS=max(maxIngressMS,ingressAge*1000)
                if wire.isL2 && ingressAge>playoutLimit {
                    staleSourceFrames+=Int64(frames)
                    log("L2 Diagnostics stale quantum discarded \(skipMetrics) age_ms=\(ingressAge*1000) start_frame=\(start)")
                    // Verify received PCM even when it misses the playback deadline.
                    s.next=start+Int64(frames)
                    s.quantum=quantum+1
                    s.resetClock()
                    s.resumeLocally=s.nextOutput>0
                    try finishObjects()
                    digest.update(data:pcm);bytes+=Int64(pcm.count);quanta+=1
                    continue
                }
                if !wire.isL2 {try require(ingressAge <= 0.15 && receiveQueueMS <= (strictPlayout ? 150 : 750),"OST receiver processing stalled or bounded queue exceeded; no transport PCM dropped")}
                let buffer = try s.mixer.render(objects:objects,pcm:pcm,frames:frames,meters:meters,stream:id)
                try finishObjects()
                let sourceSeconds=Double(qpc)/Double(frequency)
                if let prev=s.previousSourceTime,let priorArrival=s.previousTimedArrival,record.arrived-priorArrival>0.019 && record.arrived-priorArrival>1.5*Double(frames)/48000 {
                    let gap=(record.arrived-priorArrival)*1000, sourceGap=(sourceSeconds-prev)*1000
                    log("Timing gap stream=\(id) seq=\(record.sequence) arrival_ms=\(String(format:"%.2f",gap)) source_qpc_gap_ms=\(String(format:"%.2f",sourceGap)) ingress_ms=\(String(format:"%.2f",ingressAge*1000))")
                }
                s.previousSourceTime=sourceSeconds;s.previousTimedArrival=record.arrived
                let offset=record.arrived-sourceSeconds
                transportBaseline=min(transportBaseline ?? offset,offset)
                let transportExcessMS=max(0,(offset-transportBaseline!)*1000)
                if let last=previousArrival { maxArrivalGapMS=max(maxArrivalGapMS,(record.arrived-last)*1000) }
                previousArrival=record.arrived
                digest.update(data:pcm); bytes += Int64(pcm.count); quanta += 1
                if let buffer {
                    let cursor=output.position()
                    var anchorLead=targetBuffer
                    let recovery=wire.isL2 && streams.count==1
                        ? recoveryLead(target:targetBuffer,queued:max(receiveQueueMS/1000,ingressAge)) : targetBuffer
                    // Use a recent peer, never a session-start clock that has drifted.
                    // Prefer PCM as the master; fall back to a live object lane on resume.
                    var peerFrame:Int64?
                    var peerRate=1.0
                    var followsPCM=false
                    var peerDrained=false
                    if independent {
                        for (key,peer) in streams where key != id && peer.started {
                            // A drained lane still maps recent source times to device
                            // frames. Bound both clocks and validate the projected frame.
                            guard let ref=peer.anchor, abs(sourceSeconds-ref.seconds)<=0.25,
                                  abs(record.arrived-peer.lastArrival)<=0.25 else {continue}
                            let offset=(sourceSeconds-ref.seconds)*outputSampleRate/peer.rate
                            let frame=ref.frame+Int64(offset.rounded())
                            let lead=Double(frame-cursor)/outputSampleRate
                            guard lead>=0.002 && lead<min(playoutLimit,targetBuffer+0.030) else {continue}
                            if key=="1" || peerFrame==nil {
                                peerFrame=frame
                                peerRate=peer.rate
                                followsPCM=key=="1"
                                peerDrained=peer.nextOutput<=cursor
                            }
                        }
                    }
                    if s.resumeLocally && !independent {
                        recover(s,local:true,lead:recovery,reason:"resume after stale PCM")
                    }
                    if independent && (!s.started || s.nextOutput<=cursor) {
                        let resume=s.started
                        if resume {
                            anchorLead=missedDeadline(l2:true,fallback:recovery)
                            s.resetClock()
                        }
                        // When objects arrive first, leave space for the older PCM
                        // sample timestamp. Never delay the PCM producer to wait for it.
                        var startAt=peerFrame ?? (cursor+Int64(anchorLead*outputSampleRate))
                        if (peerFrame==nil || peerDrained) && id != "1", let age=captureAge {
                            // Rebase both lanes after idle. A first-sample PCM stamp can
                            // precede this object by an entire WASAPI packet.
                            let headroom=min(0.015,max(0,pcmReadAge-age))
                            startAt=max(startAt,cursor+Int64((anchorLead+headroom)*outputSampleRate))
                        }
                        s.nextOutput=max(s.nextOutput,startAt)
                        s.started=true
                        s.rate=peerRate
                        log("Dual start stream=\(id) peer=\(peerFrame != nil) gap=\(sourceGap) frame=\(s.nextOutput) qpc=\(qpc)")
                    } else if s.started {
                        let lead=Double(s.nextOutput-cursor)/outputSampleRate
                        if lead>0 && lead<min(0.015,targetBuffer*0.75) {
                            if !s.lowBufferActive { lowBufferEvents += 1; log("Low buffer warning lead_ms=\(String(format:"%.2f",lead*1000)); no underrun and no reset") }
                            s.lowBufferActive=true
                        } else { s.lowBufferActive=false }
                        if lead <= 0 { anchorLead=missedDeadline(l2:wire.isL2,fallback:recovery); recover(s,local:isolate,lead:anchorLead,reason:"underrun lead=\(String(format:"%.3f",lead))s") }
                        else if lead > playoutLimit {
                            overruns += 1
                            if strictPlayout { throw Failure("OST playback queue exceeds \(Int(playoutLimit*1000))ms; session ended (strict mode)") }
                            let pendingEnd=scheduledEnd
                            let skipped=max(0,pendingEnd-cursor-Int64(targetBuffer*outputSampleRate))
                            catchUpMS+=Double(skipped)/outputSampleRate*1000
                            playoutSkippedFrames += skipped
                            reanchor("playout-only catch-up skipped_output_frames=\(skipped); complete received PCM verified")
                        }
                        else {
                            // Filter packet jitter before changing source/device clock ratio.
                            // Correct slowly without skipping or repeating PCM samples.
                            let error=followsPCM ? Double(s.nextOutput-(peerFrame ?? s.nextOutput))/outputSampleRate : lead-targetBuffer
                            // Correct persistent excursions faster than ordinary clock drift.
                            let excess=error-max(-0.006,min(0.006,error))
                            let target=max(0.997,min(1.003,(followsPCM ? peerRate : 1)+error*0.03+excess*0.16))
                            let alpha=1-exp(-Double(frames)/48000/0.45)
                            s.rate += (target-s.rate)*alpha
                        }
                    }
                    if epochQPC == nil { epochQPC=qpc; epochFrame=output.position()+Int64(anchorLead*outputSampleRate) }
                    if !s.started {
                        let delta = qpc >= epochQPC! ? Double(qpc-epochQPC!)/Double(frequency) : -Double(epochQPC!-qpc)/Double(frequency)
                        s.nextOutput=epochFrame+Int64(delta*outputSampleRate)
                        s.started=true
                        log("Stream \(id) started; objects=\(objects.count)")
                    }
                    if independent, let ref=peerFrame {
                        syncSamples+=1
                        maxSyncFrames=max(maxSyncFrames,abs(s.nextOutput-ref))
                    }
                    let produced=s.resample(buffer)
                    if s.phase < 0 && s.nextOutput == epochFrame {
                        for n in 0..<min(240,produced) {for c in 0..<outputChannels {s.samples[n*outputChannels+c] *= Float(n)/240}}
                    }
                    do { try output.writeInterleaved(s.samples,count:produced,at:s.nextOutput) }
                    catch {
                        // A hardware callback can advance the cursor between the lead check
                        // and submission. Recover that genuine deadline miss without ending TCP.
                        if s.nextOutput < output.position() {
                            let recovery=missedDeadline(l2:wire.isL2,fallback:recovery)
                            recover(s,local:isolate,lead:recovery,reason:"audio submission missed device cursor")
                            if !isolate {
                                epochQPC=qpc; epochFrame=output.position()+Int64(recovery*outputSampleRate)
                                s.nextOutput=epochFrame; s.started=true
                            }
                            try output.writeInterleaved(s.samples,count:produced,at:s.nextOutput)
                        } else { throw error }
                    }
                    if independent {s.anchor=(sourceSeconds,s.nextOutput)}
                    s.nextOutput += Int64(produced)
                    if processingStart-statsStart >= 1 {
                        let now=ProcessInfo.processInfo.systemUptime, elapsed=max(0.001,now-statsStart)
                        _ = output.reportCallbacks()
                        let senderAgeText=senderQueueMS.map{String(format:"%.2f",$0)} ?? "unknown"
                        log("Diagnostics session=\(hello["session_id"] ?? "unknown") seq=\(record.sequence) stream=\(id) start_frame=\(start) sender_queue_age_ms=\(senderAgeText) receive_queue_ms=\(String(format:"%.1f",receiveQueueMS)) network_bytes_per_sec=\(Int(Double(statsBytes)/elapsed)) quantum_hz=\(String(format:"%.1f",Double(statsQuanta)/elapsed)) objects=\(objects.count) underruns=\(underruns) low_buffer_events=\(lowBufferEvents) overruns=\(overruns) \(skipMetrics)")
                        statsStart=now; statsBytes=0; statsQuanta=0
                        let leadMS=Double(s.nextOutput-output.position())/outputSampleRate*1000
                        if independent {
                            log("Dual sync samples=\(syncSamples) max_skew_frames=\(maxSyncFrames) pcm_read_ms=\(String(format:"%.2f",pcmReadAge*1000))")
                            syncSamples=0;maxSyncFrames=0
                        }
                        let peaks=output.takePeaks()
                        let channels=peaks.map{String(format:"%.6f",$0)}.joined(separator:",")
                        log("Diagnostics \(meters.report(output:peaks,labels:configuration.labels))")
                        log("Latency stream=\(id) target_buffer_ms=\(Int((targetBuffer*1000).rounded())) playout_ms=\(String(format:"%.1f",leadMS)) ingress_max_ms=\(String(format:"%.1f",maxIngressMS)) decode_ms=\(String(format:"%.2f",record.decodeMS)) decode_max_ms=\(String(format:"%.2f",maxDecodeMS)) socket_queue_max_ms=\(String(format:"%.2f",maxSocketQueueMS)) reader_idle_max_ms=\(String(format:"%.2f",maxReaderIdleMS)) \(wire.tcpDiagnostics()) source_transport_excess_ms=\(String(format:"%.1f",transportExcessMS)) arrival_gap_max_ms=\(String(format:"%.1f",maxArrivalGapMS)) process_max_ms=\(String(format:"%.2f",maxProcessMS)) pending=\(wire.isL2 ? "n/a" : String(pending)) transport_dropped=\(wire.isL2 ? "see_l2_counters" : "0") playout_skipped_frames=\(playoutSkippedFrames) rate=\(s.rate) device_peak=\(peaks.max() ?? 0) channel_peaks=\(channels)")
                        maxIngressMS=0; maxArrivalGapMS=0; maxProcessMS=0; maxDecodeMS=0; maxSocketQueueMS=0; maxReaderIdleMS=0
                    }
                }
                s.next += Int64(frames); s.quantum += 1
                maxProcessMS=max(maxProcessMS,(ProcessInfo.processInfo.systemUptime-processingStart)*1000)
                if quanta % 500 == 0 { log("Receiving quanta=\(quanta) PCM=\(bytes) streams=\(streams.count) objects=\(objects.count)") }
            case 3:
                let actual = digest.finalize().map{String(format:"%02x",$0)}.joined()
                try require(j["clean"] as? Bool == true,"Sender END failed: \(j)")
                let hashMatch = try integer(j,"quanta")==quanta && integer(j,"pcm_bytes")==bytes && j["pcm_sha256"] as? String==actual
                if wire.isL2 {log("L2 END hash_match=\(hashMatch) \(skipMetrics) received_quanta=\(quanta) received_pcm_bytes=\(bytes); false indicates loss, not full lossless acceptance")}
                else {try require(hashMatch,"END quantum/PCM count or SHA256 mismatch")}
                // Allow scheduled audio to drain; hard bound prevents a malformed future timeline hanging shutdown.
                let finalFrame=max(output.position(),scheduledEnd)
                let wait=max(0,min(2,Double(finalFrame-output.position())/outputSampleRate+0.05)); Thread.sleep(forTimeInterval:wait)
                log("\(wire.isL2 ? "Session END" : "Clean END"); quanta=\(quanta) PCM=\(bytes) transport_dropped=\(wire.isL2 ? "see_l2_counters" : "0") playout_skipped_frames=\(playoutSkippedFrames) SHA256=\(actual)"); return
            case 4: throw Failure("Sender ERROR: \(j)")
            case 5: break
            case 6:
                let id = try identity(j,"stream_id"); let event = j["event"] as? String
                if event == "end" {
                    markEnded(id)
                    if let finished = streams.removeValue(forKey:id) {
                        drainingUntil = max(drainingUntil, finished.nextOutput)
                    }
                    log("Stream \(id) ended; buffered audio draining")
                }
                else { try require(event == "begin" && streams[id] == nil && !ended.contains(id),"Invalid stream lifecycle") }
            default: throw Failure("Unsupported record")
            }
        }
    }
}
