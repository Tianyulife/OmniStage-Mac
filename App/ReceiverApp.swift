import CAuthorization
import SwiftUI
import AppKit
import CoreAudio
import Darwin

private let playbackBufferOptions = [5,10,20,30,40,60,100]

struct OutputInfo {
    var name="读取默认输出…", labels=[String](), rate:Double=48000
    static let names:[UInt32:String]=[1:"L",2:"R",3:"C",4:"LFE",5:"Ls",6:"Rs",10:"Ls",11:"Rs",33:"Lrs",34:"Rrs",13:"Ltf",15:"Rtf",16:"Ltr",18:"Rtr",49:"Ltm",51:"Rtm"]
    static func read() -> OutputInfo {
        var info=OutputInfo(), device:UInt32=0, size:UInt32=4
        var a=AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultOutputDevice,mScope:kAudioObjectPropertyScopeGlobal,mElement:0)
        guard AudioObjectGetPropertyData(1,&a,0,nil,&size,&device)==0 else { info.name="未找到默认播放设备"; return info }
        a.mSelector=kAudioObjectPropertyName
        var name:Unmanaged<CFString>?; size=UInt32(MemoryLayout.size(ofValue:name))
        if AudioObjectGetPropertyData(device,&a,0,nil,&size,&name)==0, let name { info.name=name.takeUnretainedValue() as String }
        a.mSelector=kAudioDevicePropertyNominalSampleRate; size=8
        _=AudioObjectGetPropertyData(device,&a,0,nil,&size,&info.rate)
        a.mSelector=kAudioDevicePropertyPreferredChannelLayout; a.mScope=kAudioObjectPropertyScopeOutput
        if AudioObjectGetPropertyDataSize(device,&a,0,nil,&size)==0 {
            let p=UnsafeMutableRawPointer.allocate(byteCount:Int(size),alignment:8); defer { p.deallocate() }
            if AudioObjectGetPropertyData(device,&a,0,nil,&size,p)==0 {
                let layout=p.assumingMemoryBound(to:AudioChannelLayout.self).pointee
                if layout.mChannelLayoutTag > 65535 {
                    let count=Int(layout.mChannelLayoutTag & 0xffff)
                    info.labels=count == 2 ? ["L","R"] : (0..<count).map { "CH\($0+1)" }
                } else if layout.mChannelLayoutTag==0 {
                    let descriptions=p.advanced(by:12).assumingMemoryBound(to:AudioChannelDescription.self)
                    info.labels=(0..<Int(layout.mNumberChannelDescriptions)).map { names[descriptions[$0].mChannelLabel] ?? "CH\($0+1)" }
                }
            }
        }
        if info.labels.isEmpty { info.labels=["系统默认布局"] }
        return info
    }
}
struct LogLine: Identifiable { let id=UUID(); let text:String; let error:Bool }
@MainActor final class ReceiverModel: ObservableObject {
    private static let fieldPattern=try! NSRegularExpression(pattern:"([a-z][a-z0-9_]*)=([^ ]+)")
    @Published var reconnect=false
    @Published var catchupPlayout=true
    @Published var deviceFrames:Int = OutputBuffer.restored(UserDefaults.standard.integer(forKey:"OST.L2.deviceFrames")) {
        didSet { UserDefaults.standard.set(deviceFrames,forKey:"OST.L2.deviceFrames") }
    }
    @Published var actualFrames:Int?
    @Published var callbackSummary=""
    @Published var callbackWarning=false
    @Published var bufferMS:Int = {
        let value=UserDefaults.standard.integer(forKey:"OST.L2.bufferMS")
        return playbackBufferOptions.contains(value) ? value : OutputBuffer.defaultPlaybackMS
    }()
    @Published var l2Devices=(try? l2Interfaces()) ?? []
    @Published var selectedInterface=UserDefaults.standard.string(forKey:"OST.L2.interface") ?? ""
    @Published var peerMAC=""
    @Published var localMAC=""
    func discover() {
        guard !running else {return}
        do {
            l2Devices=try l2Interfaces()
            if !l2Devices.contains(where:{$0.name==selectedInterface}) { selectedInterface=l2Devices.first(where:{$0.name.hasPrefix("en")})?.name ?? l2Devices.first?.name ?? "" }
        } catch { validationFailure("读取雷电接口失败：\(error)") }
    }
    @Published var state="未连接"
    @Published var detail="连接 Windows 发送端，接收空间对象音频"
    @Published var running=false
    @Published var playing=false
    @Published var output=OutputInfo.read()
    @Published var values=[String:String]()
    @Published var logs=[LogLine]()
    @Published var lastError=""
    @Published var showValidationError=false
    @Published var started:Date?
    @Published var updated:Date?
    private var process:Process?
    private var pending=Data()
    private var retry:DispatchWorkItem?
    private var generation=0
    private var stagedValues=[String:String]()
    private var bufferedLogs=[LogLine]()
    private var refreshTimer:Timer?
    init() {
        discover()
        refreshTimer=Timer.scheduledTimer(withTimeInterval:2,repeats:true) { [weak self] _ in
            Task { @MainActor in self?.refreshUI() }
        }
    }
    private func refreshUI() {
        if values != stagedValues { values=stagedValues; updated=Date() }
        if !bufferedLogs.isEmpty {
            logs=Array((logs+bufferedLogs).suffix(120))
            bufferedLogs.removeAll(keepingCapacity:true)
        }
    }
    private let logStore=ReceiverLogStore.shared
    func displayedMAC(_ device:L2Interface)->String {
        if device.name==selectedInterface && !localMAC.isEmpty {return localMAC}
        return device.mac=="02:00:00:00:00:00" ? "连接后读取 MAC" : device.mac
    }
    var target:String { "⚡ 雷电 L2 · \(selectedInterface)" }
    var statusColor:Color { playing ? .green : running ? .cyan : lastError.isEmpty ? .gray : .orange }
    func metric(_ key:String,_ fallback:String="—") -> String { values[key] ?? fallback }
    func append(_ line:String) {
        bufferedLogs.append(LogLine(text:line,error:line.contains("STOP:") || line.contains("ERROR")))
        if bufferedLogs.count>120 { bufferedLogs.removeFirst(bufferedLogs.count-120) }
        logStore.append(line)
    }
    func validationFailure(_ message:String) {
        lastError=message; detail=message; state="需要检查配置"; showValidationError=true
        append("[配置校验] "+message)
    }
    func start() {
        guard process==nil else {return}
        discover()
        guard l2Devices.contains(where:{$0.name==selectedInterface}) else {validationFailure("请连接雷电线并选择已启用的雷电接口");return}
        UserDefaults.standard.set(selectedInterface,forKey:"OST.L2.interface")
        UserDefaults.standard.set(bufferMS,forKey:"OST.L2.bufferMS")
        generation+=1;running=true;playing=false;lastError="";values=[:];stagedValues=[:];peerMAC="";localMAC="";started=Date();updated=nil
        launch(generation)
    }
    private func launch(_ token:Int) {
        guard running,token==generation else {return}
        values=[:];stagedValues=[:];localMAC="";peerMAC=""
        state="正在请求 BPF 权限";detail="系统将请求管理员授权，仅用于雷电原始帧收发";output=OutputInfo.read()
        guard let helper=Bundle.main.url(forAuxiliaryExecutable:"ost-receiver"),
              let capture=Bundle.main.url(forAuxiliaryExecutable:"ost-l2-capture") else {validationFailure("接收引擎缺失，请重新构建");running=false;return}
        let task=Process(),pipe=Pipe(),input=Pipe()
        actualFrames=nil; callbackSummary=""; callbackWarning=false
        task.executableURL=helper;task.arguments=["--l2-stdin","--buffer-ms",String(bufferMS),"--device-frames",String(deviceFrames)]+(catchupPlayout ? [] : ["--strict-playout"])
        task.standardOutput=pipe;task.standardError=pipe;task.standardInput=input
        pending=Data();process=task
        pipe.fileHandleForReading.readabilityHandler={ [weak self] handle in
            let data=handle.availableData
            if data.isEmpty {handle.readabilityHandler=nil;return}
            Task { @MainActor in guard let self,self.generation==token else {return};self.consume(data) }
        }
        task.terminationHandler={ [weak self] task in
            Task { @MainActor in
                guard let self,self.generation==token else {return}
                self.process=nil;self.playing=false
                if !self.pending.isEmpty {self.consume(Data([10]))}
                guard self.running else {return}
                if task.terminationStatus==0 {self.running=false;self.state="会话已结束";self.detail="收到 END，查看日志中的 hash_match 核验完整性"}
                else if self.reconnect {
                    self.state="等待重连";self.detail="2 秒后重新发现雷电发送端，Windows 需要再次确认"
                    let work=DispatchWorkItem { [weak self] in
                        guard let self,self.running,self.generation==token else {return}
                        self.generation+=1
                        self.launch(self.generation)
                    };self.retry=work
                    DispatchQueue.main.asyncAfter(deadline:.now()+2,execute:work)
                } else {self.running=false;self.state="连接已断开";self.detail=self.lastError.isEmpty ? "查看日志了解原因" : self.lastError}
            }
        }
        do {
            // A renderer exit should make the relay write throw EPIPE, never kill the UI.
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno))
            }
            try task.run()
            var communication:UnsafeMutablePointer<FILE>?
            let strings=["--interface",selectedInterface,"--parent",String(task.processIdentifier)].map{strdup($0)}
            defer {for p in strings {free(p)}}
            var args=strings+[nil]
            let status=args.withUnsafeMutableBufferPointer { ost_authorized_capture(capture.path,$0.baseAddress,&communication) }
            guard status==errAuthorizationSuccess,let communication else {
                throw NSError(domain:"BPF 管理员授权",code:Int(status),userInfo:[NSLocalizedDescriptionKey:"BPF 授权未完成（\(status)），未修改系统网络或设备权限"])
            }
            let fd=dup(fileno(communication));fclose(communication)
            guard fd>=0 else {throw NSError(domain:"BPF relay",code:Int(errno))}
            let source=FileHandle(fileDescriptor:fd,closeOnDealloc:true),destination=input.fileHandleForWriting
            state="发现雷电发送端";detail="⚡ OST-L2/1 · 无 IP / 端口 / 密钥"
            let bridge = Thread {
                ReceiverLogStore.shared.append(AudioScheduling.bridge.enable())
                defer {try? source.close();try? destination.close()}
                do {
                    var buffer=[UInt8](repeating:0,count:65536)
                    while true {
                        let count=Darwin.read(source.fileDescriptor,&buffer,buffer.count)
                        if count<0 && errno==EINTR {continue}
                        if count<=0 {break}
                        try buffer.withUnsafeBytes { raw in
                            var offset=0
                            while offset<count {
                                let n=Darwin.write(destination.fileDescriptor,raw.baseAddress!.advanced(by:offset),count-offset)
                                if n<0 && errno==EINTR {continue}
                                guard n>0 else {throw NSError(domain:NSPOSIXErrorDomain,code:Int(n==0 ? EPIPE : errno))}
                                offset+=n
                            }
                        }
                    }
                } catch { }
            }
            bridge.name = "OST L2 bridge"
            bridge.qualityOfService = .userInteractive
            bridge.start()
        } catch {
            task.terminationHandler=nil;task.terminate();process=nil;running=false;state="启动失败";lastError=error.localizedDescription;detail=lastError
            try? input.fileHandleForWriting.close()
        }
    }
    private func consume(_ data:Data) {
        pending.append(data)
        while let end=pending.firstIndex(of:10) {
            let line=String(decoding:pending[..<end],as:UTF8.self); pending.removeSubrange(...end)
            append(line)
            if line.contains("L2 BPF interface="),let mac=line.components(separatedBy:"local_mac=").last?.components(separatedBy:";").first {localMAC=mac}
            if line.contains("L2 connected peer_mac="),let mac=line.components(separatedBy:"peer_mac=").last?.components(separatedBy:" ").first {peerMAC=mac}
            if line.contains("等待发送端确认") { state="等待 Windows 确认"; detail="请在 Windows 点击「确认连接并发送」" }
            if line.contains("HAL callbacks ") {
                let fields=line.split(separator:" ")
                func number(_ key:String) -> Int {
                    fields.first(where:{$0.hasPrefix(key)}).flatMap {Int($0.dropFirst(key.count))} ?? 0
                }
                let latest=number("frames="), count=number("count="), misses=number("mismatches=")
                callbackWarning=count==0 || misses>0 || latest != deviceFrames
                callbackSummary=count==0 ? "未检测到输出回调" : "实测 \(latest) 帧 · \(count) 次回调 · \(misses) 次不符"
            }
            if line.contains("HAL latency ") {
                callbackSummary=""
                actualFrames=line.split(separator:" ").first(where:{$0.hasPrefix("hal_buffer_frames=")}).flatMap {Int($0.dropFirst("hal_buffer_frames=".count))}
            }
            if line.contains("Output reconfigured") { output=OutputInfo.read() }
            if line.contains("Stream ") && line.contains("started;") { state="正在接收"; playing=true; lastError=""; detail="Spatial Mixer → Core Audio → 系统默认输出" }
            if line.contains("Diagnostics ") || line.contains("Latency ") {
                let regex=Self.fieldPattern
                for match in regex.matches(in:line,range:NSRange(line.startIndex...,in:line)) {
                    if let k=Range(match.range(at:1),in:line),let v=Range(match.range(at:2),in:line) { stagedValues[String(line[k])]=String(line[v]) }
                }
            }
            if line.contains("STOP:") { lastError=line.components(separatedBy:"STOP: ").last ?? line; detail=lastError; playing=false }
        }
    }
    func stop() {
        generation += 1; running=false; playing=false; retry?.cancel(); retry=nil
        process?.terminationHandler=nil; process?.terminate(); process=nil
        values=[:];stagedValues=[:];localMAC="";peerMAC=""
        state="已断开"; detail="音频输出与会话状态已清理"
    }
    func showLogs() { NSWorkspace.shared.open(logStore.directory) }
}

let bg=Color(red:0.035,green:0.055,blue:0.08)
let panel=Color(red:0.075,green:0.10,blue:0.135)
let accent=Color(red:0.24,green:0.88,blue:0.82)
struct MetricCard:View {
    let title:String, value:String, unit:String, caption:String
    var body:some View {
        VStack(alignment:.leading,spacing:9) {
            Text(title).font(.system(size:12)).foregroundStyle(.secondary)
            HStack(alignment:.firstTextBaseline,spacing:5) { Text(value).font(.system(size:29,weight:.semibold,design:.rounded)).monospacedDigit(); Text(unit).font(.caption).foregroundStyle(.secondary) }
            Text(caption).font(.system(size:10)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }.frame(maxWidth:.infinity,alignment:.leading).padding(17).background(panel,in:RoundedRectangle(cornerRadius:14))
    }
}
struct ReceiverView:View {
    @ObservedObject var model:ReceiverModel
    func number(_ key:String) -> String { guard let d=Double(model.metric(key)) else { return "—" }; return String(format:"%.1f",d) }
    var body:some View {
        HStack(spacing:0) {
            ScrollView { VStack(alignment:.leading,spacing:18) {
                HStack(spacing:10) {
                    Image(systemName:"waveform.path").font(.system(size:27)).foregroundStyle(accent)
                    VStack(alignment:.leading,spacing:2) { Text("OmniStage spatial receiver").font(.system(size:13,weight:.bold,design:.rounded)); Text("Spatial audio over Thunderbolt").font(.system(size:11)).foregroundStyle(.secondary) }
                }.padding(.bottom,12)
                VStack(alignment:.leading,spacing:10) {
                    Label("雷电 L2 直连",systemImage:"bolt.fill").font(.system(size:14,weight:.bold)).foregroundStyle(Color.cyan)
                    Text("OST-L2/1 · 原始以太帧 · 0x88B5").font(.system(size:10,design:.monospaced)).foregroundStyle(.secondary)
                    Button("刷新雷电接口") {model.discover()}.disabled(model.running)
                    ForEach(model.l2Devices) { device in
                        Button {model.selectedInterface=device.name} label: {
                            HStack {
                                Image(systemName:"bolt.fill").foregroundStyle(Color.cyan)
                                VStack(alignment:.leading,spacing:4) {
                                    Text(device.name.hasPrefix("bridge") ? "雷电网桥 · \(device.name)" : "雷电接口 · \(device.name)").font(.system(size:12,weight:.semibold))
                                    Text(model.displayedMAC(device)).font(.system(size:10,design:.monospaced)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if model.selectedInterface==device.name {Image(systemName:"checkmark.circle.fill").foregroundStyle(Color.cyan)}
                            }.padding(10).background(Color.cyan.opacity(0.08),in:RoundedRectangle(cornerRadius:9))
                        }.buttonStyle(.plain).disabled(model.running)
                    }
                    if model.l2Devices.isEmpty {Text("未检测到已连接的雷电接口").foregroundStyle(.orange).font(.caption)}
                    if !model.localMAC.isEmpty {Text("本机 MAC · \(model.localMAC)").font(.system(size:10,design:.monospaced)).foregroundStyle(Color.cyan)}
                    if !model.peerMAC.isEmpty {Text("Windows MAC · \(model.peerMAC)").font(.system(size:10,design:.monospaced)).foregroundStyle(Color.cyan)}
                    Text(model.localMAC.isEmpty ? "连接时需要管理员授权，随后在 Windows 确认发送。" : model.playing ? "雷电接口已授权，正在接收音频。" : "雷电接口已授权，请在 Windows 核对本机 MAC 并确认发送。").font(.system(size:11)).foregroundStyle(.secondary)
                    Text("雷电直连，无需 IP 或配对密钥。链路不加密。").font(.system(size:10)).foregroundStyle(.secondary)
                }
                VStack(alignment:.leading,spacing:6) {
                    Text("播放缓冲 · 毫秒").font(.system(size:12,weight:.semibold))
                    Picker("播放缓冲",selection:$model.bufferMS) {
                        ForEach(playbackBufferOptions,id: \.self) { ms in Text("\(ms)").tag(ms) }
                    }.pickerStyle(.segmented).labelsHidden().controlSize(.small).frame(maxWidth:.infinity).disabled(model.running)
                    Text("连接后生效 · 低缓冲对抖动更敏感").font(.system(size:10)).foregroundStyle(.secondary)
                }
                VStack(alignment:.leading,spacing:6) {
                    Text("Mac 输出缓冲 · 帧").font(.system(size:12,weight:.semibold))
                    Picker("Mac 输出缓冲",selection:$model.deviceFrames) {
                        ForEach(OutputBuffer.options,id: \.self) { frames in Text("\(frames)").tag(frames) }
                    }.pickerStyle(.segmented).labelsHidden().controlSize(.small).disabled(model.running)
                    if model.running,!model.callbackSummary.isEmpty {
                        Text(model.callbackSummary).font(.system(size:11)).foregroundStyle(model.callbackWarning ? Color.orange : Color.secondary).lineLimit(1).minimumScaleFactor(0.8)
                    } else if model.running,let actual=model.actualFrames {
                        Text("启动时设备报告 \(actual) 帧").font(.system(size:11)).foregroundStyle(actual==model.deviceFrames ? Color.secondary : Color.orange)
                    } else {
                        Text("帧数越低，回调越频繁。断音时请调高。").font(.system(size:10)).foregroundStyle(.secondary)
                    }
                }
                Toggle("自适应缓冲与积压追赶",isOn:$model.catchupPlayout).font(.system(size:12)).toggleStyle(.switch).controlSize(.small).disabled(model.running)
                Text("缺片补静音，不重复旧音频；完整收到的 PCM 校验 SHA256").font(.system(size:10)).foregroundStyle(.secondary)
                Toggle("异常断线后自动重连",isOn:$model.reconnect).font(.system(size:12)).toggleStyle(.switch).controlSize(.small)
                Button { model.running ? model.stop() : model.start() } label: {
                    Label(model.running ? "断开连接" : "连接发送端",systemImage:model.running ? "stop.fill" : "play.fill").font(.system(size:13,weight:.semibold)).foregroundStyle(model.running ? Color.white : Color.black).frame(maxWidth:.infinity).padding(.vertical,12).background(model.running ? Color.white.opacity(0.13) : accent,in:RoundedRectangle(cornerRadius:10))
                }.buttonStyle(.plain)
                Divider()
                VStack(alignment:.leading,spacing:9) {
                    Text("播放路由").font(.system(size:11)).foregroundStyle(.secondary)
                    Text("⚡ 雷电 L2 · Windows 对象 PCM").font(.system(size:12))
                    Image(systemName:"arrow.down").foregroundStyle(accent)
                    Text("Apple Spatial Mixer").font(.system(size:12))
                    Image(systemName:"arrow.down").foregroundStyle(accent)
                    Text("Core Audio · 默认设备").font(.system(size:12))
                }
                Spacer()
                Text("OST-L2/1 · Raw Float32\n每次连接读取系统默认播放配置").font(.system(size:10)).foregroundStyle(.secondary).lineSpacing(5)
            }.frame(width:252,alignment:.leading).padding(24)
                .fixedSize(horizontal:false,vertical:true)
            }.scrollIndicators(.hidden).frame(width:300).background(Color.white.opacity(0.025))
            GeometryReader { geometry in
            ScrollView {
                VStack(alignment:.leading,spacing:20) {
                    HStack {
                        VStack(alignment:.leading,spacing:6) { Text("空间音频接收").font(.system(size:28,weight:.semibold)); Text("连接、声道与实时播放诊断").font(.system(size:12)).foregroundStyle(.secondary) }
                        Spacer()
                        HStack(spacing:7) { Circle().fill(model.statusColor).frame(width:7,height:7); Text(model.state).font(.system(size:12,weight:.medium)) }.padding(.horizontal,13).padding(.vertical,9).background(model.statusColor.opacity(0.12),in:Capsule())
                    }
                    Text(model.detail).font(.system(size:12)).foregroundStyle(model.lastError.isEmpty ? .secondary : Color.orange).textSelection(.enabled)
                    if !model.lastError.isEmpty {
                        Label(model.lastError,systemImage:"exclamationmark.triangle.fill").font(.system(size:12)).foregroundStyle(Color.orange).frame(maxWidth:.infinity,alignment:.leading).padding(12).background(Color.orange.opacity(0.1),in:RoundedRectangle(cornerRadius:10)).textSelection(.enabled)
                    }
                    LazyVGrid(columns:Array(repeating:GridItem(.flexible(),alignment:.leading),count:geometry.size.width>=760 ? 4 : 2),alignment:.leading,spacing:12) {
                        MetricCard(title:"待播放缓冲",value:number("playout_ms"),unit:"ms",caption:"Mac 本地缓冲 · 目标 \(model.metric("target_buffer_ms",String(model.bufferMS))) ms")
                        MetricCard(title:"发送端队列",value:number("sender_queue_age_ms"),unit:"ms",caption:model.metric("sender_queue_age_ms")=="—" || model.metric("sender_queue_age_ms")=="unknown" ? "发送端尚未提供此指标" : "由 Windows 捕获端报告")
                        MetricCard(title:"雷电往返 RTT",value:number("l2_rtt_ms"),unit:"ms",caption:"本机 PING/PONG 回显测量")
                        MetricCard(title:"处理峰值",value:number("process_max_ms"),unit:"ms",caption:"最近区间的单块最大耗时")
                    }
                    VStack(alignment:.leading,spacing:15) {
                        HStack {
                            Label("默认播放配置",systemImage:"speaker.wave.3").font(.system(size:13,weight:.semibold))
                            Spacer(); Text("\(Int(model.output.rate)) Hz · \(model.output.labels.count) 声道").font(.system(size:11,design:.monospaced)).foregroundStyle(accent)
                        }
                        Text(model.output.name).font(.system(size:20,weight:.medium))
                        LazyVGrid(columns:[GridItem(.adaptive(minimum:52),spacing:8)],spacing:8) {
                            ForEach(Array(model.output.labels.enumerated()),id:\.offset) { _,label in
                                Text(label).font(.system(size:12,weight:.medium,design:.monospaced)).frame(maxWidth:.infinity).padding(.vertical,12).background(accent.opacity(0.08),in:RoundedRectangle(cornerRadius:7)).foregroundStyle(accent)
                            }
                        }
                        Text("LFE 对象块 \(model.metric("lfe_blocks")) · 输入峰值 \(model.metric("lfe_input")) · 增益后 \(model.metric("lfe_gain_peak")) · 输出峰值 \(model.metric("lfe_output"))")
                            .font(.system(size:11,design:.monospaced)).foregroundStyle(.secondary)
                            .help("按统计区间计数，输出受播放缓冲延迟影响。无独立低频声道时显示 n/a。")
                        DisclosureGroup("对象输入峰值") {
                            Text("流 ID · 对象 ID · 类型 · 增益前峰值").foregroundStyle(.secondary)
                            let rows=model.metric("input_peaks","").split(separator:",")
                            ForEach(rows,id:\.self) { row in
                                Text(row.split(separator:":").joined(separator:"  ·  "))
                            }
                            if model.metric("input_truncated")=="true" { Text("仅显示前 128 项") }
                        }.font(.system(size:11,design:.monospaced))
                        DisclosureGroup("各声道输出峰值") {
                            let peaks=model.metric("channel_peaks").split(separator:",")
                            ForEach(Array(model.output.labels.enumerated()),id:\.offset) { i,label in
                                Text("\(label)  \(i < peaks.count ? String(peaks[i]) : "—")")
                            }
                        }.font(.system(size:11,design:.monospaced))
                    }.padding(18).background(panel,in:RoundedRectangle(cornerRadius:14))
                    VStack(alignment:.leading,spacing:12) {
                        HStack { Text("接收状态").font(.system(size:12,weight:.medium)); Spacer(); Text(model.playing ? "实时接收 · 每 2 秒更新" : "等待音频数据").font(.system(size:10)).foregroundStyle(.secondary) }
                        LazyVGrid(columns:[GridItem(.adaptive(minimum:160),alignment:.leading)],alignment:.leading,spacing:8) {
                            Text("对象 \(model.metric("objects"))")
                            Text("周期 \(model.metric("quantum_hz")) Hz")
                            Text("欠载 \(model.metric("underruns","0")) / 低余量 \(model.metric("low_buffer_events","0")) / 超载 \(model.metric("overruns","0"))")
                            Text("解码 \(model.metric("decode_ms")) ms")
                        }.font(.system(size:10,design:.monospaced)).foregroundStyle(.secondary)
                        LazyVGrid(columns:[GridItem(.adaptive(minimum:160),alignment:.leading)],alignment:.leading,spacing:8) {
                            Text("中继队列 \(model.metric("l2_queue_depth")) / 64")
                            Text("解码峰值 \(model.metric("decode_max_ms")) ms")
                            Text("网络排队 \(model.metric("socket_queue_max_ms")) ms")
                            Text("播放跳过 \(model.metric("playout_skipped_ms","0")) ms").help("含过期音频和积压追赶，多流过期时长按流累加")
                        }.font(.system(size:10,design:.monospaced)).foregroundStyle(.secondary)
                        LazyVGrid(columns:[GridItem(.adaptive(minimum:160),alignment:.leading)],alignment:.leading,spacing:8) {
                            Text("L2 RTT \(model.metric("l2_rtt_ms")) ms")
                            Text("序号缺口 \(model.metric("l2_sequence_gaps","0"))")
                            Text("缺片超时 \(model.metric("l2_reassembly_expired","0"))")
                            Text("队列丢弃 \(model.metric("l2_queue_drops","0"))")
                        }.font(.system(size:10,design:.monospaced)).foregroundStyle(.secondary)
                        Text("驱动丢包 \(model.metric("l2_driver_drops","0")) · 无音频 ACK / 重传")
                            .font(.system(size:10,design:.monospaced)).foregroundStyle(.secondary)
                        Text("缓冲值不等于端到端听感延迟").font(.system(size:10)).foregroundStyle(.secondary)
                    }.padding(18).background(panel,in:RoundedRectangle(cornerRadius:14))
                    VStack(alignment:.leading,spacing:10) {
                        HStack { Text("会话日志").font(.system(size:12,weight:.semibold)); Text("保留 7 天 · 总量 10 MB").font(.system(size:10)).foregroundStyle(.secondary); Spacer(); Button("打开日志",action:model.showLogs).font(.system(size:11)).buttonStyle(.plain).foregroundStyle(accent) }
                        DisclosureGroup("最近日志（\(min(model.logs.count,12)) 条）") {
                            VStack(alignment:.leading,spacing:8) {
                                if model.logs.isEmpty {Text("暂无日志。连接后将在此显示会话信息。").foregroundStyle(.secondary)}
                                ForEach(Array(model.logs.suffix(12).reversed())) { line in
                                    Text(line.text).font(.system(size:10,design:.monospaced))
                                        .foregroundStyle(line.error ? Color.orange : Color.secondary)
                                        .frame(maxWidth:.infinity,alignment:.leading)
                                        .fixedSize(horizontal:false,vertical:true).lineLimit(4).textSelection(.enabled)
                                }
                            }.padding(.top,8)
                        }.font(.system(size:11)).tint(accent)

                    }.padding(18).background(panel,in:RoundedRectangle(cornerRadius:14))
                }.frame(width:max(0,geometry.size.width-40),alignment:.leading).padding(20)
            }.scrollIndicators(.hidden)
            }.frame(minWidth:0,maxWidth:.infinity)
        }.transaction { $0.animation=nil; $0.disablesAnimations=true }.background(bg).preferredColorScheme(.dark).frame(minWidth:980,minHeight:620)
        .alert("无法开始连接",isPresented:$model.showValidationError) { Button("知道了",role:.cancel) {} } message: { Text(model.lastError) }
    }
}
final class AppDelegate:NSObject,NSApplicationDelegate {
    var model:ReceiverModel?
    func fitWindow() {
        DispatchQueue.main.async {
            guard let window=NSApp.windows.first(where:{$0.isVisible}),let screen=window.screen ?? NSScreen.main else {return}
            let available=screen.visibleFrame
            var frame=window.frame
            frame.size.width=min(frame.width,available.width)
            frame.size.height=min(frame.height,available.height)
            frame.origin.x=max(available.minX,min(frame.minX,available.maxX-frame.width))
            frame.origin.y=max(available.minY,min(frame.minY,available.maxY-frame.height))
            if frame != window.frame {window.setFrame(frame,display:true)}
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool { true }
    func applicationWillTerminate(_ notification:Notification) { MainActor.assumeIsolated { model?.stop() } }
}
@main struct ReceiverApplication:App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model=ReceiverModel()
    var body:some Scene {
        WindowGroup("OmniStage spatial receiver") {
            ReceiverView(model:model).onAppear { delegate.model=model; delegate.fitWindow(); NSApp.activate(ignoringOtherApps:true); if CommandLine.arguments.contains("--autoconnect"),!model.running { model.start() } }
        }.defaultSize(width:1120,height:760).windowResizability(.contentMinSize)
        .commands { CommandGroup(replacing:.newItem) {} }
    }
}
