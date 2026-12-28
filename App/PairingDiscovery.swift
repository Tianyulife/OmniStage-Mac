import Foundation
import Security
import Darwin

struct SenderDevice: Identifiable {
    var id:String
    var name:String
    var host:String
    var port:UInt16
    var priority:Int=0
    var interfaceName:String=""
    var isThunderbolt:Bool { interfaceName == "bridge0" }
}
enum PairingVault {
    static let service="local.spatial-audio.receiver.ost"
    static func read(_ device:String)->String? {
        let q:[String:Any]=[kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:service,kSecAttrAccount as String:device,kSecReturnData as String:true,kSecMatchLimit as String:kSecMatchLimitOne]
        var value:CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary,&value)==errSecSuccess,let d=value as? Data else { return nil }; return String(data:d,encoding:.utf8)
    }
    static func remove(_ device:String) {
        let q:[String:Any]=[kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:service,kSecAttrAccount as String:device]
        SecItemDelete(q as CFDictionary)
    }
    static func save(_ value:String,device:String)throws {
        let q:[String:Any]=[kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:service,kSecAttrAccount as String:device]
        let update:[String:Any]=[kSecValueData as String:Data(value.utf8)]
        var status=SecItemUpdate(q as CFDictionary,update as CFDictionary)
        if status==errSecItemNotFound { var item=q; item[kSecValueData as String]=Data(value.utf8); status=SecItemAdd(item as CFDictionary,nil) }
        if status != errSecSuccess { throw NSError(domain:NSOSStatusErrorDomain,code:Int(status)) }
    }
}
func privateIPv4(_ host:String)->Bool {
    var a=in_addr(); guard inet_pton(AF_INET,host,&a)==1 else { return false }
    let n=UInt32(bigEndian:a.s_addr),x=n>>24,y=(n>>16)&255
    return x==10 || x==127 || (x==172 && (16...31).contains(y)) || (x==192 && y==168) || (x==169 && y==254)
}
struct DiscoveryInterface {
    var name:String
    var address:String
    var broadcast:String
}
func discoveryInterfaces()->[DiscoveryInterface] {
    var result=[DiscoveryInterface](), head:UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head)==0 else { return result }; defer { freeifaddrs(head) }
    var item=head
    while let i=item {
        defer { item=i.pointee.ifa_next }
        let flags=i.pointee.ifa_flags
        guard flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_BROADCAST) != 0,
              let address=i.pointee.ifa_addr, address.pointee.sa_family==AF_INET,
              let broadcast=i.pointee.ifa_dstaddr else { continue }
        func ip(_ p:UnsafeMutablePointer<sockaddr>)->String {
            var a=p.withMemoryRebound(to:sockaddr_in.self,capacity:1){$0.pointee.sin_addr}
            var text=[CChar](repeating:0,count:Int(INET_ADDRSTRLEN))
            _=inet_ntop(AF_INET,&a,&text,socklen_t(text.count)); return String(cString:text)
        }
        result.append(DiscoveryInterface(name:String(cString:i.pointee.ifa_name),address:ip(address),broadcast:ip(broadcast)))
    }
    return result
}
final class SenderDiscovery:NSObject,NetServiceBrowserDelegate,NetServiceDelegate {
    let browser=NetServiceBrowser()
    var services=[NetService]()
    var onDevice:((SenderDevice)->Void)?
    var token=UUID()
    func scan() {
        browser.stop(); services.removeAll(); token=UUID()
        browser.delegate=self; browser.searchForServices(ofType:"_omnistage._tcp.",inDomain:"local.")
        let active=token
        for interface in discoveryInterfaces() {
        DispatchQueue.global(qos:.utility).async { [weak self] in
            let fd=socket(AF_INET,SOCK_DGRAM,0); guard fd>=0 else { return }; defer { close(fd) }
            var yes:Int32=1; setsockopt(fd,SOL_SOCKET,SO_BROADCAST,&yes,4)
            var index=if_nametoindex(interface.name)
            guard setsockopt(fd,IPPROTO_IP,IP_BOUND_IF,&index,socklen_t(MemoryLayout<UInt32>.size))==0 else { return }
            var local=sockaddr_in(); local.sin_len=UInt8(MemoryLayout<sockaddr_in>.size); local.sin_family=sa_family_t(AF_INET)
            inet_pton(AF_INET,interface.address,&local.sin_addr)
            let bound=withUnsafePointer(to:&local){$0.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.bind(fd,$0,socklen_t(MemoryLayout<sockaddr_in>.size))}}
            guard bound==0 else { return }
            var timeout=timeval(tv_sec:0,tv_usec:300000); setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
            let nonce=UUID().uuidString.lowercased()
            let data=try! JSONSerialization.data(withJSONObject:["query":"OST_DISCOVER/1","nonce":nonce])
            let destinations=Set([interface.broadcast,"255.255.255.255"])
            let deadline=Date().addingTimeInterval(4); var nextSend=Date.distantPast
            while Date()<deadline {
                if Date()>=nextSend {
                    for host in destinations {
                        var a=sockaddr_in(); a.sin_len=UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family=sa_family_t(AF_INET); a.sin_port=UInt16(47185).bigEndian
                        inet_pton(AF_INET,host,&a.sin_addr)
                        _=data.withUnsafeBytes { bytes in withUnsafePointer(to:&a) { $0.withMemoryRebound(to:sockaddr.self,capacity:1) { sendto(fd,bytes.baseAddress,data.count,0,$0,socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
                    }; nextSend=Date().addingTimeInterval(Double.random(in:0.6...1.0))
                }
                var bytes=[UInt8](repeating:0,count:1025),source=sockaddr_in(),size=socklen_t(MemoryLayout<sockaddr_in>.size)
                let n=withUnsafeMutablePointer(to:&source){$0.withMemoryRebound(to:sockaddr.self,capacity:1){recvfrom(fd,&bytes,bytes.count,0,$0,&size)}}
                guard n>0 && n<=1024,let j=try? JSONSerialization.jsonObject(with:Data(bytes.prefix(n))) as? [String:Any],j["protocol"] as? String=="OST/1",j["nonce"] as? String==nonce,let id=j["device_id"] as? String,id.count==32,id.allSatisfy({"0123456789abcdef".contains($0)}),let port=j["tcp_port"] as? UInt16,port>0 else { continue }
                var addr=source.sin_addr,text=[CChar](repeating:0,count:Int(INET_ADDRSTRLEN)); guard inet_ntop(AF_INET,&addr,&text,socklen_t(text.count)) != nil else { continue }
                let host=String(cString:text); guard privateIPv4(host) else { continue }
                let device=SenderDevice(id:id,name:j["name"] as? String ?? "Windows",host:host,port:port,priority:100,interfaceName:interface.name)
                DispatchQueue.main.async { [weak self] in guard let self,self.token==active else { return }; self.onDevice?(device) }
            }
        }
    }
    }
    func netServiceBrowser(_ browser:NetServiceBrowser,didFind service:NetService,moreComing:Bool) { services.append(service); service.delegate=self; service.resolve(withTimeout:3) }
    func netServiceDidResolveAddress(_ sender:NetService) {
        guard let data=sender.txtRecordData() else { return }; let txt=NetService.dictionary(fromTXTRecord:data)
        guard txt["protocol"].flatMap({String(data:$0,encoding:.utf8)})=="OST/1",let id=txt["device_id"].flatMap({String(data:$0,encoding:.utf8)}),id.count==32,id.allSatisfy({"0123456789abcdef".contains($0)}),sender.port>0,sender.port<=65535 else { return }
        for data in sender.addresses ?? [] {
            let host:String?=data.withUnsafeBytes { raw in
                guard raw.count>=MemoryLayout<sockaddr_in>.size,raw.loadUnaligned(as:sockaddr.self).sa_family==AF_INET else { return nil }
                var a=raw.loadUnaligned(as:sockaddr_in.self).sin_addr,text=[CChar](repeating:0,count:Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET,&a,&text,socklen_t(text.count)) != nil else { return nil }; return String(cString:text)
            }
            if let host,privateIPv4(host) { onDevice?(SenderDevice(id:id,name:txt["name"].flatMap{String(data:$0,encoding:.utf8)} ?? sender.name,host:host,port:UInt16(sender.port))) }
        }
    }
}
