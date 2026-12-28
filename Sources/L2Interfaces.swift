import Foundation
struct L2Interface:Identifiable {
    var name:String
    var mac:String
    var id:String { name }
}
func l2Command(_ path:String,_ args:[String]) throws -> String {
    let p=Process(),out=Pipe(); p.executableURL=URL(fileURLWithPath:path);p.arguments=args;p.standardOutput=out;p.standardError=FileHandle.nullDevice
    try p.run();let data=out.fileHandleForReading.readDataToEndOfFile();p.waitUntilExit()
    guard p.terminationStatus==0 else { throw NSError(domain:"OST-L2 interface inventory",code:Int(p.terminationStatus)) }
    return String(decoding:data,as:UTF8.self)
}
func l2Matches(_ pattern:String,_ text:String)->[String] {
    let r=try! NSRegularExpression(pattern:pattern)
    return r.matches(in:text,range:NSRange(text.startIndex...,in:text)).compactMap { m in Range(m.range(at:1),in:text).map{String(text[$0])} }
}
func l2Interfaces() throws -> [L2Interface] {
    let ports=try l2Command("/usr/sbin/networksetup",["-listallhardwareports"])
    var allowed=Set<String>()
    for block in ports.components(separatedBy:"\n\n") where block.contains("Thunderbolt") {
        for name in l2Matches("Device: (en[0-9]+)",block) { allowed.insert(name) }
    }
    let names=try l2Command("/sbin/ifconfig",["-l"]).split(whereSeparator:{$0.isWhitespace}).map(String.init)
    var records=[String:String]()
    for name in names { records[name]=try l2Command("/sbin/ifconfig",[name]) }
    let physical=allowed
    for (name,info) in records {
        let members=l2Matches("\\bmember: (\\S+)",info)
        if !members.isEmpty && Set(members).isSubset(of:physical) { allowed.insert(name) }
    }
    return allowed.sorted().compactMap { name in
        guard let info=records[name],info.contains("status: active"),let mac=l2Matches("\\bether ([0-9a-f:]{17})",info).first else { return nil }
        return L2Interface(name:name,mac:mac)
    }
}
