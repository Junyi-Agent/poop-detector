// Root helper. Runs Apple's eslogger, keeps only writes to watched paths, records who did them.
// Deliberately tiny: it takes no commands, opens no socket and changes no user file.
import Foundation
import PoopCore

setvbuf(stdout, nil, _IOLBF, 0)
var home = "", uid: uid_t = 0, out = HelperPaths.dir, stdinMode = false
var it = CommandLine.arguments.dropFirst().makeIterator()
while let a = it.next() {
    switch a {
    case "--home": home = it.next() ?? ""
    case "--uid": uid = uid_t(it.next() ?? "") ?? 0
    case "--out": out = it.next() ?? out
    case "--stdin": stdinMode = true   // replay recorded eslogger output, for tests
    default: FileHandle.standardError.write(Data("unknown option \(a)\n".utf8)); exit(64)
    }
}
guard home.hasPrefix("/") else { FileHandle.standardError.write(Data("--home is required\n".utf8)); exit(64) }
home = realPath(home)
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])

/// The log names files in the user's home, so only that user may read it.
func openPrivate(_ path: String, _ flags: Int32) -> Int32 {
    let fd = open(path, flags | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o400)
    if fd >= 0 { fchmod(fd, 0o400); if getuid() == 0 { fchown(fd, uid, gid_t(bitPattern: -1)) } }
    return fd
}

let logFD = openPrivate(out + "/events.jsonl", O_WRONLY | O_APPEND)
guard logFD >= 0 else { perror("events.jsonl"); exit(73) }

let rules = TargetRules(home: home)
let lock = NSLock()
var index = TargetIndex(rules: rules)
let parser = ESLogParser(home: home, systemDirs: rules.systemDirs + index.aliasRoots) { p in
    lock.withLock { index.match(p) != nil }
}
let encoder = JSONEncoder()

func writeStatus(_ state: HelperStatus.State, _ message: String) {
    guard let d = try? encoder.encode(HelperStatus(state: state, message: message, updated: Date(), dropped: parser.dropped)) else { return }
    let tmp = out + "/status.json.tmp"
    unlink(tmp)
    let fd = openPrivate(tmp, O_WRONLY | O_EXCL)
    guard fd >= 0 else { return }
    _ = d.withUnsafeBytes { write(fd, $0.baseAddress, d.count) }
    close(fd)
    rename(tmp, out + "/status.json")
}

func consume(_ fd: Int32) {
    var pending = Data(), chunk = [UInt8](repeating: 0, count: 1 << 18)
    var lastStatus = Date.distantPast
    while true {
        let n = read(fd, &chunk, chunk.count)
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return }
        pending.append(contentsOf: chunk[0..<n])
        var start = pending.startIndex
        while let nl = pending[start...].firstIndex(of: 10) {
            let line = pending.subdata(in: start..<nl)
            start = nl + 1
            parser.noteSequence(line)
            for e in parser.parse(line) {
                guard var d = try? encoder.encode(e) else { continue }
                d.append(10)
                var st = stat()
                if fstat(logFD, &st) == 0, st.st_size > 4 << 20 { ftruncate(logFD, 0) }
                _ = d.withUnsafeBytes { write(logFD, $0.baseAddress, d.count) }
            }
        }
        pending = pending.subdata(in: start..<pending.endIndex)
        if Date().timeIntervalSince(lastStatus) > 10 { lastStatus = Date(); writeStatus(.running, "运行中") }
    }
}

if stdinMode { consume(0); exit(0) }
guard getuid() == 0 else { FileHandle.standardError.write(Data("must run as root\n".utf8)); exit(77) }

// Symlink aliases change rarely; refresh them in the background.
Thread.detachNewThread {
    while true {
        sleep(60)
        let fresh = TargetIndex(rules: rules)
        lock.withLock { index = fresh }
    }
}

while true {
    let p = Process(), stdoutPipe = Pipe(), stderrPipe = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/eslogger")
    p.arguments = ["create", "rename", "unlink", "clone", "copyfile", "link", "truncate", "close", "exec"]
    p.standardOutput = stdoutPipe
    p.standardError = stderrPipe
    do { try p.run() } catch { writeStatus(.failed, "无法启动 eslogger：\(error.localizedDescription)"); sleep(30); continue }
    var err = Data()
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread { err = stderrPipe.fileHandleForReading.readDataToEndOfFile(); done.signal() }
    consume(stdoutPipe.fileHandleForReading.fileDescriptor)
    p.waitUntilExit()
    done.wait()
    let message = String(decoding: err.prefix(400), as: UTF8.self)
    let denied = message.contains("NOT_PERMITTED") || message.localizedCaseInsensitiveContains("full disk access")
    writeStatus(denied ? .noFullDiskAccess : .failed, denied ? "需要完全磁盘访问权限" : "eslogger 已退出：\(message)")
    sleep(15)
}
