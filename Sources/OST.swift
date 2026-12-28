import Foundation
import CryptoKit
import Security
import Darwin
import CZlib

func hexData(_ text:String,bytes:Int) throws -> Data {
    try require(text.count==bytes*2 && text.allSatisfy { "0123456789abcdef".contains($0) },"Invalid lowercase hexadecimal value")
    let a=Array(text.utf8); var out=Data(); out.reserveCapacity(bytes)
    for i in stride(from:0,to:a.count,by:2) { out.append(UInt8(String(bytes:a[i...i+1],encoding:.utf8)!,radix:16)!) }; return out
}
func hexString(_ data:Data) -> String { data.map{String(format:"%02x",$0)}.joined() }
func lanIPv4(_ host:String) -> Bool {
    var a=in_addr(); guard inet_pton(AF_INET,host,&a)==1 else { return false }
    let n=UInt32(bigEndian:a.s_addr), x=n>>24,y=(n>>16)&255
    return x==10 || x==127 || (x==172 && (16...31).contains(y)) || (x==192 && y==168) || (x==169 && y==254)
}
enum PairingStore {
    static let service="local.spatial-audio.receiver.ost"
    static func key(_ device:String) -> String? {
        let query:[String:Any]=[kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:service,kSecAttrAccount as String:device,kSecReturnData as String:true,kSecMatchLimit as String:kSecMatchLimitOne]
        var result:CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary,&result)==errSecSuccess,let data=result as? Data else { return nil }; return String(data:data,encoding:.utf8)
    }
}
func argument(_ name:String) -> String? { let a=CommandLine.arguments; guard let i=a.firstIndex(of:name),i+1<a.count else { return nil }; return a[i+1] }
func suppliedPairingKey() throws -> String? {
    if CommandLine.arguments.contains("--key-stdin") {
        guard let line=readLine(strippingNewline:true),line.utf8.count<=128 else { throw Failure("Missing pairing key on private stdin pipe") }
        let key=line.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        if key.isEmpty { return nil }; _=try hexData(key,bytes:32); return key
    }
    if isatty(STDIN_FILENO)==1, let p=getpass("OST 配对密钥（64 hex，留空读取钥匙串）: ") {
        let key=String(cString:p).trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        if !key.isEmpty { _=try hexData(key,bytes:32); return key }
    }
    return nil
}
extension Wire {
    func sendAll(_ data:Data) throws {
        try data.withUnsafeBytes { p in
            var offset=0
            while offset<data.count {
                let n=send(fd,p.baseAddress!.advanced(by:offset),data.count-offset,0)
                if n<0 && errno==EINTR { continue }
                try require(n>0,"OST handshake write failed"); offset += n
            }
        }
    }
    func pairingMessage() throws -> [String:Any] {
        let prefix=try read(4); let size=prefix.reduce(0){($0<<8)|Int($1)}
        try require((1...2048).contains(size),"Invalid OST pairing message size")
        guard let message=try JSONSerialization.jsonObject(with:read(size)) as? [String:Any] else { throw Failure("Invalid OST pairing JSON") }; return message
    }
    func authenticate(secret:String?,expectedDevice:String?) throws -> SymmetricKey {
        let hello=try pairingMessage()
        guard hello["protocol"] as? String=="OST/1",let device=hello["device_id"] as? String,let ns=hello["nonce"] as? String,let proof=hello["proof"] as? String else { throw Failure("Invalid OST server challenge") }
        _=try hexData(device,bytes:16); _=try hexData(ns,bytes:32)
        if let expectedDevice { try require(device==expectedDevice,"OST sender identity mismatch") }
        guard let value=secret ?? PairingStore.key(device) else { throw Failure("OST pairing key required; paste Windows pairing key in the app") }
        let key=SymmetricKey(data:try hexData(value,bytes:32))
        let context=Data((device+":"+ns).utf8)
        try require(HMAC<SHA256>.isValidAuthenticationCode(try hexData(proof,bytes:32),authenticating:Data("server:".utf8)+context,using:key),"OST sender authentication failed")
        var random=[UInt8](repeating:0,count:32)
        try check(SecRandomCopyBytes(kSecRandomDefault,random.count,&random),"secure random nonce")
        let nc=hexString(Data(random)), transcript=context+Data((":"+nc).utf8)
        let clientProof=hexString(Data(HMAC<SHA256>.authenticationCode(for:Data("client:".utf8)+transcript,using:key)))
        let json=try JSONSerialization.data(withJSONObject:["nonce":nc,"proof":clientProof])
        var length=UInt32(json.count).bigEndian
        try sendAll(withUnsafeBytes(of:&length){Data($0)}+json)
        let accepted=try pairingMessage()
        guard accepted["accepted"] as? Bool==true,let acceptedProof=accepted["proof"] as? String else { throw Failure("OST pairing rejected") }
        try require(HMAC<SHA256>.isValidAuthenticationCode(try hexData(acceptedProof,bytes:32),authenticating:Data("accepted:".utf8)+transcript,using:key),"OST accepted proof invalid")
        log("OST authenticated device_id=\(device); integrity=HMAC-SHA256 encryption=none")
        return SymmetricKey(data:Data(HMAC<SHA256>.authenticationCode(for:Data("session:".utf8)+transcript,using:key)))
    }
}
// Validate before stale-block rejection and transport-only verification.
// The mixer can then address each mono plane by index without trusting offsets.
func validatePCMLayout(_ objects:[[String:Any]],frames:Int,byteCount:Int) throws {
    try require((1...2048).contains(frames) && objects.count<=capacity &&
                objects.count*frames*4==byteCount,"Invalid PCM layout size")
    let bytes=frames*4
    for (i,o) in objects.enumerated() {
        try require(try integer(o,"pcm_offset")==i*bytes && integer(o,"pcm_bytes")==bytes,"Non-contiguous PCM layout")
    }
}

func decodeOST(_ body:Data,kind:Int,rawOnly:Bool=false) throws -> (Int,[String:Any],Data) {
    try require(body.count>=4,"Invalid OST body")
    let jsonSize=body.prefix(4).reduce(0){($0<<8)|Int($1)}
    try require(jsonSize<=body.count-4,"OST metadata outside record")
    guard var metadata=try JSONSerialization.jsonObject(with:body.subdata(in:4..<4+jsonSize)) as? [String:Any],let transport=metadata.removeValue(forKey:"_ost") as? [String:Any],let codec=transport["codec"] as? String,let digest=transport["sha256"] as? String else { throw Failure("Missing OST codec metadata") }
    if rawOnly {try require(codec=="raw","OST-L2 requires raw PCM")}
    let count=Int(try integer(transport,"pcm_bytes")); try require(count<=4*1024*1024 && count%4==0,"Invalid OST decoded PCM size")
    if kind != 2 { try require(codec=="raw" && count==0,"Invalid OST control PCM codec") }
    let packed=body.subdata(in:4+jsonSize..<body.count)
    let pcm:Data
    if codec=="raw" { try require(packed.count==count,"OST raw PCM size mismatch"); pcm=packed }
    else if codec=="shuffle32-zlib1" {
        var stream=z_stream()
        try require(inflateInit_(&stream,ZLIB_VERSION,Int32(MemoryLayout<z_stream>.size))==Z_OK,"OST zlib initialization failed")
        defer { inflateEnd(&stream) }
        var shuffled=Data(count:count+1)
        let status:Int32=packed.withUnsafeBytes { input in shuffled.withUnsafeMutableBytes { output in
            stream.next_in=UnsafeMutablePointer(mutating:input.baseAddress?.assumingMemoryBound(to:Bytef.self)); stream.avail_in=uInt(packed.count)
            stream.next_out=output.baseAddress!.assumingMemoryBound(to:Bytef.self); stream.avail_out=uInt(count+1)
            return inflate(&stream,Z_FINISH)
        } }
        try require(status==Z_STREAM_END && stream.total_out==count && stream.avail_in==0,"Invalid OST compressed PCM: size, trailing data or incomplete stream")
        var restored=Data(count:count)
        restored.withUnsafeMutableBytes { dst in shuffled.withUnsafeBytes { src in
            let a=src.bindMemory(to:UInt8.self),b=dst.bindMemory(to:UInt8.self),words=count/4
            for lane in 0..<4 { for i in 0..<words { b[4*i+lane]=a[lane*words+i] } }
        } }; pcm=restored
    } else { throw Failure("Unsupported OST Lossless codec") }
    let expected=try hexData(digest,bytes:32)
    try require(Data(SHA256.hash(data:pcm))==expected,"OST PCM checksum mismatch")
    try require(kind==2 || pcm.isEmpty,"Unexpected OST control PCM")
    if rawOnly && kind==2 {
        guard let objects=metadata["objects"] as? [[String:Any]] else { throw Failure("Missing PCM layout") }
        try validatePCMLayout(objects,frames:Int(try integer(metadata,"frames")),byteCount:pcm.count)
    }
    return (kind,metadata,pcm)
}
func verifyOST(host:String,port:UInt16,key:String?) throws {
    let wire=try Wire(host:host,port:port,secret:key)
    var digest=SHA256(),bytes:Int64=0,quanta:Int64=0
    let (first,hello,_)=try wire.record()
    try require(first==1 && hello["protocol"] as? String=="OST/1","OST HELLO must be first")
    let inbox=RecordInbox(wire); defer { inbox.cancel() }
    while true {
        let (record,_,_)=try inbox.next()
        let (kind,j,pcm)=try record.decode()
        if kind==2 { digest.update(data:pcm); bytes += Int64(pcm.count); quanta += 1 }
        else if kind==4 { throw Failure("OST sender ERROR") }
        else if kind==3 {
            let sum=hexString(Data(digest.finalize()))
            try require(j["clean"] as? Bool==true && integer(j,"quanta")==quanta && integer(j,"pcm_bytes")==bytes && j["pcm_sha256"] as? String==sum,"OST END mismatch")
            log("OST VERIFIED quanta=\(quanta) pcm_bytes=\(bytes) sha256=\(sum)"); return
        }
    }
}

func verifyL2Pipe() throws {
    let wire=Wire(l2Stdin:true)
    var digest=SHA256(),bytes:Int64=0,quanta:Int64=0
    let (kind,hello,_)=try wire.record()
    try require(kind==1 && hello["protocol"] as? String=="OST/2" && hello["compression"] as? String=="raw","Invalid L2 HELLO")
    while true {
        let (kind,j,pcm)=try wire.record()
        if kind==2 {digest.update(data:pcm);bytes+=Int64(pcm.count);quanta+=1}
        else if kind==4 {throw Failure("L2 sender ERROR")}
        else if kind==3 {
            let actual=hexString(Data(digest.finalize()))
            let match=try integer(j,"quanta")==quanta && integer(j,"pcm_bytes")==bytes && j["pcm_sha256"] as? String==actual
            log("L2 VERIFIED hash_match=\(match) quanta=\(quanta) pcm_bytes=\(bytes) sha256=\(actual)");return
        }
    }
}
