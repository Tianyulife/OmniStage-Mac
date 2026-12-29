import Foundation

/// Application-owned log files only. File I/O and retention work run off the UI/audio threads.
final class ReceiverLogStore: @unchecked Sendable {
    static let shared=ReceiverLogStore(directory:FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SpatialAudioReceiver"))
    let directory:URL
    let fileURL:URL
    private let queue=DispatchQueue(label:"local.spatial-audio.receiver.log-store",qos:.utility)
    private let fileLimit:Int
    private let totalLimit:Int
    private let retentionDays:Int
    private let now:()->Date
    private var handle:FileHandle?
    private var archiveBytes:Int?
    private var bytes=0
    private var openedDay:Date?
    private var timer:DispatchSourceTimer?
    private let fm=FileManager.default
    init(directory:URL,fileLimit:Int=2*1024*1024,totalLimit:Int=10*1024*1024,retentionDays:Int=7,automatic:Bool=true,now:@escaping ()->Date=Date.init) {
        self.directory=directory; self.fileURL=directory.appendingPathComponent("interface.log")
        self.fileLimit=max(128,fileLimit); self.totalLimit=max(fileLimit,totalLimit); self.retentionDays=max(1,retentionDays); self.now=now
        queue.async { [weak self] in self?.maintain() }
        if automatic {
            let t=DispatchSource.makeTimerSource(queue:queue)
            t.schedule(deadline:.now()+3600,repeating:3600)
            t.setEventHandler { [weak self] in self?.maintain() }
            timer=t; t.resume()
        }
    }
    deinit { timer?.cancel(); try? handle?.close() }
    func append(_ line:String) {
        var data=Data((line+"\n").utf8)
        if data.count>fileLimit {
            data=Data((String(decoding:data.prefix(fileLimit-100),as:UTF8.self)+" [日志过长，已截断]\n").utf8)
        }
        let entry=data
        queue.async { [weak self] in
            guard let self else { return }
            do {
                try self.prepare()
                if self.bytes+entry.count>self.fileLimit { try self.rotate(); try self.prepare() }
                try self.handle?.write(contentsOf:entry); self.bytes += entry.count
                // Archives only change on rotation or maintenance.
                if self.bytes + (self.archiveBytes ?? self.totalLimit) > self.totalLimit {
                    try self.prune()
                }
            } catch {
                // Logging failure must not stop audio or repeatedly publish UI errors.
                try? self.handle?.close(); self.handle=nil
            }
        }
    }
    func performMaintenance() { queue.async { [weak self] in self?.maintain() } }
    func waitUntilIdle() { queue.sync {} }
    private func maintain() {
        do { try prepare(); if bytes>fileLimit { try rotate(); try prepare() }; try prune() }
        catch { try? handle?.close(); handle=nil }
    }
    private func prepare() throws {
        let date=now()
        if handle==nil {
            try fm.createDirectory(at:directory,withIntermediateDirectories:true)
            archiveBytes=nil
            if !fm.fileExists(atPath:fileURL.path) { guard fm.createFile(atPath:fileURL.path,contents:nil) else { throw CocoaError(.fileWriteUnknown) } }
            let attrs=try fm.attributesOfItem(atPath:fileURL.path)
            bytes=(attrs[.size] as? NSNumber)?.intValue ?? 0
            openedDay=attrs[.creationDate] as? Date ?? attrs[.modificationDate] as? Date ?? date
            handle=try FileHandle(forWritingTo:fileURL); _=try handle?.seekToEnd()
        }
        if let openedDay,!Calendar.current.isDate(openedDay,inSameDayAs:date) {
            if bytes>0 { try rotate(); try prepare() }
            else { self.openedDay=date }
        }
    }
    private func rotate() throws {
        try handle?.close(); handle=nil
        guard fm.fileExists(atPath:fileURL.path) else { return }
        let formatter=DateFormatter(); formatter.locale=Locale(identifier:"en_US_POSIX"); formatter.dateFormat="yyyy-MM-dd"
        let day=formatter.string(from:openedDay ?? now())
        let archive=directory.appendingPathComponent("archive-\(day)-\(UUID().uuidString).log")
        try fm.moveItem(at:fileURL,to:archive)
        bytes=0; openedDay=nil
    }
    private func prune() throws {
        let calendar=Calendar.current
        let cutoff=calendar.date(byAdding:.day,value:-(retentionDays-1),to:calendar.startOfDay(for:now()))!
        let formatter=DateFormatter(); formatter.locale=Locale(identifier:"en_US_POSIX"); formatter.dateFormat="yyyy-MM-dd"
        var archives=[(url:URL,date:Date,size:Int)]()
        for url in try fm.contentsOfDirectory(at:directory,includingPropertiesForKeys:[.isRegularFileKey,.fileSizeKey,.creationDateKey]) {
            let name=url.lastPathComponent
            guard name.hasPrefix("archive-"),name.hasSuffix(".log"),name.count>19 else { continue }
            let values=try url.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey,.creationDateKey])
            guard values.isRegularFile==true,let day=formatter.date(from:String(name.dropFirst(8).prefix(10))) else { continue }
            if day<cutoff { try fm.removeItem(at:url); continue }
            archives.append((url,values.creationDate ?? day,values.fileSize ?? 0))
        }
        var total=bytes+archives.reduce(0){$0+$1.size}
        for file in archives.sorted(by:{$0.date<$1.date}) where total>totalLimit {
            try fm.removeItem(at:file.url); total -= file.size
        }
        archiveBytes=total-bytes
    }
}
