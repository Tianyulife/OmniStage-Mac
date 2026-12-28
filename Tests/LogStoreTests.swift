import Foundation
final class Clock { var date=Date(); func now()->Date { date } }
@main struct LogStoreTests {
    static func main() throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("OST-log-tests-\(UUID().uuidString)")
        try fm.createDirectory(at:root,withIntermediateDirectories:true); defer { try? fm.removeItem(at:root) }
        func files(_ dir:URL)throws->[URL] { try fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil) }
        func size(_ url:URL)throws->Int { (try fm.attributesOfItem(atPath:url.path)[.size] as! NSNumber).intValue }
        func check(_ condition:Bool,_ message:String) { if !condition { fatalError(message) } }
        do {
            let dir=root.appendingPathComponent("bounded"),clock=Clock()
            let store=ReceiverLogStore(directory:dir,fileLimit:256,totalLimit:1024,automatic:false,now:clock.now)
            for i in 0..<100 { store.append("\(i):"+String(repeating:"x",count:100)) }
            store.waitUntilIdle(); let all=try files(dir)
            check(try all.map(size).reduce(0,+)<=1024,"total log cap exceeded")
            check(try all.allSatisfy{try size($0)<=256},"per-file log cap exceeded")
            check(try String(contentsOf:store.fileURL,encoding:.utf8).contains("99:"),"latest log entry lost")
            print("PASS log size rotation, total cap and latest-entry preservation")
        }
        do {
            let dir=root.appendingPathComponent("retention"),clock=Clock()
            let store=ReceiverLogStore(directory:dir,automatic:false,now:clock.now)
            store.append("old sentinel"); store.waitUntilIdle()
            clock.date=Calendar.current.date(byAdding:.day,value:1,to:clock.date)!
            store.append("new day"); store.waitUntilIdle()
            check(try files(dir).count==2,"daily rotation did not archive low-volume logs")
            clock.date=Calendar.current.date(byAdding:.day,value:8,to:clock.date)!
            store.performMaintenance(); store.waitUntilIdle()
            let content=try files(dir).map{try String(contentsOf:$0,encoding:.utf8)}.joined()
            check(!content.contains("sentinel") && !content.contains("new day"),"expired log content retained")
            print("PASS daily rotation and seven-day cleanup without new writes")
        }
        do {
            let dir=root.appendingPathComponent("oversize")
            try fm.createDirectory(at:dir,withIntermediateDirectories:true)
            try Data(repeating:120,count:2000).write(to:dir.appendingPathComponent("interface.log"))
            let untouched=dir.appendingPathComponent("unrelated.txt"); try Data("keep".utf8).write(to:untouched)
            let store=ReceiverLogStore(directory:dir,fileLimit:256,totalLimit:1024,automatic:false)
            store.append(String(repeating:"测",count:2000)); store.waitUntilIdle()
            let own=try files(dir).filter{$0.pathExtension=="log"}
            check(try own.map(size).reduce(0,+)<=1024,"oversized preexisting log not cleaned")
            check(try String(contentsOf:store.fileURL,encoding:.utf8).contains("已截断"),"oversized entry not safely truncated")
            check(try String(contentsOf:untouched,encoding:.utf8)=="keep","unrelated file modified")
            print("PASS oversized existing logs, UTF-8 truncation and unrelated-file protection")
        }
    }
}
