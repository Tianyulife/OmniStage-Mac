import Foundation
import Darwin
import CPCap
final class L2Pcap {
    var rx:OpaquePointer?,tx:OpaquePointer?
    private var waitFD:Int32 = -1
    let local:Data
    init(_ interface:String) throws {
        guard let device=try l2Interfaces().first(where:{$0.name==interface}) else { throw L2Failure("只允许已连接的雷电接口或纯雷电网桥") }
        try l2Require(device.mac != "02:00:00:00:00:00","系统隐藏了网卡 MAC，无法发送；请授予网络访问权限后重试")
        local=try l2MAC(device.mac)
        do {
            for receiving in [true,false] {
                var error=[CChar](repeating:0,count:256)
                guard let h=pcap_create(interface,&error) else { throw L2Failure(String(cString:error)) }
                if receiving { rx=h } else { tx=h }
                try l2Require(pcap_set_snaplen(h,65535)==0 && pcap_set_timeout(h,1)==0 && pcap_set_buffer_size(h,4*1024*1024)==0 && pcap_set_immediate_mode(h,1)==0,"BPF immediate mode configuration failed")
                try l2Require(pcap_activate(h)>=0,"BPF 打开失败（需要管理员授权）: \(String(cString:pcap_geterr(h)))")
                try l2Require(pcap_datalink(h)==1,"BPF requires Ethernet DLT_EN10MB")
                var program=bpf_program()
                let filter=receiving ? "ether proto 0x88b5 and not ether src \(device.mac)" : "ether proto 0x0000 and ether proto 0xffff"
                try l2Require(pcap_compile(h,&program,filter,1,UInt32.max)==0,"BPF filter compilation failed")
                let status=pcap_setfilter(h,&program);pcap_freecode(&program)
                try l2Require(status==0,"BPF filter installation failed")
                if receiving {waitFD=pcap_get_selectable_fd(h)}
                try l2Require(pcap_setnonblock(h,1,&error)==0,"BPF nonblocking configuration failed")
            }
        } catch { if let rx { pcap_close(rx);self.rx=nil };if let tx {pcap_close(tx);self.tx=nil};throw error }
    }
    deinit { if let rx {pcap_close(rx)};if let tx {pcap_close(tx)} }
    func send(_ frames:[Data]) throws {
        for frame in frames {
            let rc=frame.withUnsafeBytes { pcap_sendpacket(tx,$0.bindMemory(to:UInt8.self).baseAddress,Int32(frame.count)) }
            try l2Require(rc==0,"BPF injection failed")
        }
    }
    // Only wait after draining libpcap's internal packet buffer.
    func waitForInput() {
        if waitFD<0 {usleep(250);return}
        if ostWaitReadable(waitFD)<0 && errno != EINTR {waitFD = -1}
    }
    func receive() throws -> Data? {
        var header:UnsafeMutablePointer<pcap_pkthdr>?,data:UnsafePointer<UInt8>?
        let rc=pcap_next_ex(rx,&header,&data)
        if rc==1,let header,let data,header.pointee.caplen<=65535 { return Data(bytes:data,count:Int(header.pointee.caplen)) }
        try l2Require(rc>=0,"BPF capture failed: \(String(cString:pcap_geterr(rx)))")
        return nil
    }
}
struct L2RelayItem { let type:UInt32,data:Data; let audio:Bool }
final class L2RelayQueue {
    let lock=NSCondition()
    private var slots=[L2RelayItem?](repeating:nil,count:64)
    private var head=0,count=0,bytes=0,drops=0,ended=false
    private func popLocked()->L2RelayItem {
        let item=slots[head]!
        slots[head]=nil
        head=(head+1)&63
        count-=1;bytes-=item.data.count
        return item
    }
    func push(_ item:L2RelayItem) {
        lock.lock();defer{lock.unlock()}
        guard !ended else {return}
        let limit=8*1024*1024
        if item.data.count>limit {drops+=1;return}
        while count>0 && (count==64 || bytes+item.data.count>limit) {
            _=popLocked();drops+=1
        }
        slots[(head+count)&63]=item;count+=1;bytes+=item.data.count
        if count==1 {lock.signal()}
    }
    func next()->L2RelayItem? {
        lock.lock();defer{lock.unlock()}
        while count==0 && !ended {lock.wait()}
        return count==0 ? nil : popLocked()
    }
    func finish(){lock.lock();ended=true;lock.broadcast();lock.unlock()}
    func snapshot()->(depth:Int,drops:Int) {
        lock.lock();defer{lock.unlock()}
        return (count,drops)
    }
}
@main struct L2CaptureMain {
    static func main() {
        signal(SIGPIPE,SIG_DFL)
        if CommandLine.arguments.contains("--test-relay") {
            let q=L2RelayQueue()
            for i in 0..<10000 {q.push(L2RelayItem(type:UInt32(i),data:Data([1]),audio:true))}
            precondition(q.snapshot()==(64,9936))
            q.finish()
            for i in 9936..<10000 {precondition(q.next()?.type==UInt32(i))}
            precondition(q.next()==nil)
            let bytes=L2RelayQueue()
            for i in 0..<3 {bytes.push(L2RelayItem(type:UInt32(i),data:Data(count:4*1024*1024),audio:true))}
            precondition(bytes.snapshot()==(2,1) && bytes.next()?.type==1)
            var fds=[Int32](repeating:0,count:2)
            precondition(pipe(&fds)==0 && ostWaitReadable(fds[0])==0)
            var b:UInt8=1
            precondition(write(fds[1],&b,1)==1 && ostWaitReadable(fds[0])==1)
            close(fds[0]);close(fds[1])
            print("Relay FIFO wrap, byte bound and readiness PASS")
            return
        }
        if CommandLine.arguments.contains("--list") {
            do { for i in try l2Interfaces() {print("\(i.name) \(i.mac)")} } catch {fputs("\(error)\n",stderr)}
            return
        }
        let queue=L2RelayQueue()
        let writer=Thread {
            let policy = AudioScheduling.relay.enable()
            queue.push(L2RelayItem(type:1,data:Data(policy.utf8),audio:false))
            while let item=queue.next() {
                var h=Data();h.l2Append(UInt64(item.type),4);h.l2Append(UInt64(item.data.count),4)
                // Keep header and body separate, including on short pipe writes.
                h.withUnsafeBytes { head in
                    item.data.withUnsafeBytes { body in
                        var v=[iovec(iov_base:UnsafeMutableRawPointer(mutating:head.baseAddress),iov_len:head.count),
                               iovec(iov_base:UnsafeMutableRawPointer(mutating:body.baseAddress),iov_len:body.count)]
                        var first=0
                        while first<2 {
                            let n=v.withUnsafeBufferPointer { Darwin.writev(STDOUT_FILENO,$0.baseAddress!.advanced(by:first),Int32(2-first)) }
                            if n<0 && errno==EINTR {continue}
                            if n<=0 {exit(0)}
                            var used=n
                            while first<2 && used>=v[first].iov_len {used-=v[first].iov_len;first+=1}
                            if used>0 {
                                v[first].iov_base=v[first].iov_base.advanced(by:used)
                                v[first].iov_len-=used
                            }
                        }
                    }
                }
            }
        }
        writer.name="OST L2 relay"
        writer.qualityOfService = .userInteractive
        writer.start()
        let qosResult=pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE,0)
        func status(_ text:String,_ type:UInt32=1) {queue.push(L2RelayItem(type:type,data:Data(text.utf8),audio:false))}
        if qosResult != 0 { status("L2 capture QoS request failed: \(qosResult)") }
        do {
            let args=CommandLine.arguments
            guard args.count==5,args[1]=="--interface",args[3]=="--parent",let parent=Int32(args[4]),parent>1 else {throw L2Failure("Usage: ost-l2-capture --interface enX --parent PID")}
            // Exit even if a blocked relay writer's GUI has disappeared.
            let watchdog=Thread {while true {Thread.sleep(forTimeInterval:0.25);if kill(parent,0) != 0 {exit(0)}}};watchdog.qualityOfService = .utility;watchdog.start()
            let pcap=try L2Pcap(args[2]),local=pcap.local
            status("L2 BPF interface=\(args[2]) local_mac=\(l2MACText(local)); EtherType=0x88B5 raw PCM; 无IP、端口、密钥")
            let nonce=UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased()
            let zero=Data(repeating:0,count:16),broadcast=Data(repeating:255,count:6)
            func control(_ kind:Int,_ peer:Data,_ session:Data,_ value:[String:Any]) throws {
                try autoreleasepool {
                    try pcap.send(l2Frames(destination:peer,source:local,kind:kind,session:session,sequence:0,payload:JSONSerialization.data(withJSONObject:value)))
                }
            }
            var peer:Data?,session:Data?,nextDiscover=0.0
            let discoveryEnd=ProcessInfo.processInfo.systemUptime+30
            while peer==nil {
                let now=ProcessInfo.processInfo.systemUptime
                try l2Require(now<discoveryEnd,"30 秒内未发现 OST-L2 发送端，请启动 Windows L2 版")
                if now>=nextDiscover {try control(1,broadcast,zero,["protocol":"OST-L2/1","transport":"thunderbolt","nonce":nonce]);nextDiscover=now+0.5}
                guard let raw=try pcap.receive() else {pcap.waitForInput();continue}
                guard let f=try? L2Fragment(raw),f.kind==2,f.destination==local,f.source != local,f.session != zero,
                      let j=try? JSONSerialization.jsonObject(with:f.payload) as? [String:Any],
                      j["nonce"] as? String==nonce,j["protocol"] as? String=="OST-L2/1",j["transport"] as? String=="thunderbolt",
                      j["compression"] as? String=="raw",j["record_protocol"] as? String=="OST/2",j["pcm"] as? String=="float32-le" else {continue}
                peer=f.source;session=f.session
                for _ in 0..<3 {try control(3,f.source,f.session,["nonce":nonce])}
            }
            let remote=peer!,sid=session!,reassembly=L2Reassembler()
            status("L2 connected peer_mac=\(l2MACText(remote)) session=\(sid.map{String(format:"%02x",$0)}.joined()); 等待发送端确认")
            status(AudioScheduling.capture.enable())
            var nextPing=0.0,lastPeer=ProcessInfo.processInfo.systemUptime,nextStats=lastPeer+1
            var pings=[String:Double](),window=L2RecordWindow(),invalid=0,received=0,rtt=0.0
            func drain(_ now:Double,force:Bool=false)->Bool {
                while let value=window.pop(now:now,force:force) {
                    let kind=value.l2BE(14,2)
                    queue.push(L2RelayItem(type:0,data:value,audio:kind==2))
                    if kind==3 || kind==4 {return true}
                }
                return false
            }
            while true {
                let now=ProcessInfo.processInfo.systemUptime
                if drain(now) {break}
                reassembly.expire(now)
                try l2Require(now-lastPeer<=3,"雷电链路 3 秒未收到有效 PING/PONG，已停止")
                if now>=nextPing {
                    pings=pings.filter{now-$0.value<3}
                    let echo=String(DispatchTime.now().uptimeNanoseconds);pings[echo]=now
                    try control(5,remote,sid,["echo_ns":echo]);nextPing=now+0.25
                }
                if now>=nextStats {
                    var driver=pcap_stat(); _=pcap_stats(pcap.rx,&driver)
                    let relay=queue.snapshot()
                    status("L2 Diagnostics l2_driver_drops=\(driver.ps_drop) l2_rtt_ms=\(String(format:"%.3f",rtt)) l2_sequence_gaps=\(window.gaps) l2_invalid_frames=\(invalid) l2_received_frames=\(received) l2_reassembly_expired=\(reassembly.expired) l2_reassembly_evicted=\(reassembly.evicted) l2_queue_drops=\(relay.drops) l2_queue_depth=\(relay.depth)")
                    nextStats=now+1
                }
                guard let raw=try pcap.receive() else {pcap.waitForInput();continue}
                do {
                    let f=try L2Fragment(raw)
                    guard f.source==remote,f.destination==local,f.session==sid else {continue}
                    received+=1
                    if f.kind==4 {
                        if f.sequence<window.next {continue}
                        guard let packet=try reassembly.add(f,now:now) else {continue}
                        // Bounds/sequence checked before queue admission; full JSON/SHA on renderer side.
                        try l2Require(packet.count>=24 && packet.prefix(4)==Data("OST2".utf8) && packet.l2BE(4,2)==2 && packet.l2BE(12,8)==f.sequence && packet.l2BE(8,4)+20==packet.count,"Invalid OST/2 record boundary")
                        var value=Data(capacity:8+packet.count);value.l2Append(DispatchTime.now().uptimeNanoseconds,8);value.append(packet)
                        window.insert(f.sequence,data:value,now:now)
                    } else if [5,6,7].contains(f.kind) {
                        guard let j=try autoreleasepool(invoking: { try JSONSerialization.jsonObject(with:f.payload) as? [String:Any] }) else {continue}
                        if f.kind==5,let echo=j["echo_ns"] as? String {lastPeer=now;try control(6,remote,sid,["echo_ns":echo])}
                        else if f.kind==6,let echo=j["echo_ns"] as? String,let sent=pings.removeValue(forKey:echo) {lastPeer=now;rtt=(now-sent)*1000}
                        else if f.kind==7 {if drain(now,force:true) {break};throw L2Failure("发送端结束 L2 会话")}
                    }
                } catch let error as L2Failure {
                    if error.description.contains("结束 L2") {throw error};invalid+=1
                } catch {invalid+=1}
            }
            try? control(7,remote,sid,["reason":"receiver_finished"])
        } catch {status("STOP: \(error)",2)}
        queue.finish()
        while !writer.isFinished {usleep(1000)}
    }
}
