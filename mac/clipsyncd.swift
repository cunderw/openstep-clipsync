// clipsyncd - Mac side of the OPENSTEP clipboard sync.
//
// It listens on 127.0.0.1:PORT (default 7071). In the guest, QEMU user
// networking maps 10.0.2.2 to the Mac's 127.0.0.1, so the guest daemon
// (nxpbsync) connects out to 10.0.2.2:PORT. No hostfwd port is necessary.
//
// The guest sends "K <token>\n" first. The token must match the first line
// of the token file (default ~/Library/Application Support/clipsync/token).
// Then both sides send frames: "T <n>\n" followed by n bytes of
// NEXTSTEP-encoded text.
//
// It polls the Mac pasteboard change count once per second and sends new
// plain text to the guest. It puts text from the guest on the Mac pasteboard.
// It does not send back text that it just received (no echo loop).
// One guest connection at a time: a new connection replaces the old one.
//
// Build: swiftc -O -o clipsyncd clipsyncd.swift -liconv
// Run:   clipsyncd [-port N] [-token FILE]

import AppKit
import Darwin

setvbuf(stderr, nil, _IONBF, 0)

func log(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    FileHandle.standardError.write("\(f.string(from: Date())) clipsyncd: \(s)\n".data(using: .utf8)!)
}

// Convert bytes between encodings with iconv. Unconvertible input becomes "?".
func convert(_ input: [UInt8], from: String, to: String, utf8Input: Bool) -> [UInt8] {
    let cd = iconv_open(to, from)
    if cd == iconv_t(bitPattern: -1) { return [] }
    defer { iconv_close(cd) }
    var out = [UInt8]()
    var inBuf = input
    var outBuf = [UInt8](repeating: 0, count: 4096)
    var inPos = 0
    while inPos < inBuf.count {
        var inLeft = inBuf.count - inPos
        var outLeft = outBuf.count
        let r = inBuf.withUnsafeMutableBytes { ip -> Int in
            outBuf.withUnsafeMutableBytes { op -> Int in
                var ipp: UnsafeMutablePointer<CChar>? = ip.baseAddress!.advanced(by: inPos).assumingMemoryBound(to: CChar.self)
                var opp: UnsafeMutablePointer<CChar>? = op.baseAddress!.assumingMemoryBound(to: CChar.self)
                return iconv(cd, &ipp, &inLeft, &opp, &outLeft)
            }
        }
        let err = errno
        out.append(contentsOf: outBuf[0..<(outBuf.count - outLeft)])
        inPos = inBuf.count - inLeft
        if r == -1 {
            if err == E2BIG { continue }
            // EILSEQ or EINVAL: replace one character with "?" and go on.
            out.append(0x3F)
            inPos += 1
            if utf8Input {
                while inPos < inBuf.count && (inBuf[inPos] & 0xC0) == 0x80 { inPos += 1 }
            }
        }
    }
    return out
}

func toNextstep(_ s: String) -> [UInt8] {
    let lf = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    return convert(Array(lf.utf8), from: "UTF-8", to: "NEXTSTEP//TRANSLIT", utf8Input: true)
}

func fromNextstep(_ b: [UInt8]) -> String {
    let u = convert(b, from: "NEXTSTEP", to: "UTF-8", utf8Input: false)
    return String(decoding: u, as: UTF8.self)
}

// Options.
var port: UInt16 = 7071
var tokenPath = NSHomeDirectory() + "/Library/Application Support/clipsync/token"
var argv = Array(CommandLine.arguments.dropFirst())
while !argv.isEmpty {
    let a = argv.removeFirst()
    if a == "-port", let v = argv.first, let n = UInt16(v) { port = n; argv.removeFirst() }
    else if a == "-token", let v = argv.first { tokenPath = v; argv.removeFirst() }
    else { log("usage: clipsyncd [-port N] [-token FILE]"); exit(64) }
}
guard let tokenText = try? String(contentsOfFile: tokenPath, encoding: .utf8),
      let token = tokenText.split(separator: "\n").first.map(String.init), !token.isEmpty else {
    log("cannot read token file \(tokenPath)")
    exit(1)
}

let pb = NSPasteboard.general
var lastCount = pb.changeCount          // main thread only
var lastReceived: String? = nil         // main thread only
var conn: Int32 = -1                    // main thread only

// Set the Mac pasteboard to text from the guest.
@Sendable func receive(_ bytes: [UInt8]) {
    let s = fromNextstep(bytes)
    DispatchQueue.main.async {
        pb.clearContents()
        pb.setString(s, forType: .string)
        lastCount = pb.changeCount
        lastReceived = s
        log("guest -> mac, \(bytes.count) bytes")
    }
}

@Sendable func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    var off = 0
    while off < bytes.count {
        let n = bytes[off...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if n < 0 { if errno == EINTR { continue }; return false }
        off += n
    }
    return true
}

// Read the hello line and then frames until EOF. Runs on a background thread.
func serve(_ fd: Int32) {
    var buf = [UInt8]()
    var chunk = [UInt8](repeating: 0, count: 65536)
    var authed = false
    defer {
        close(fd)
        DispatchQueue.main.async { if conn == fd { conn = -1; log("guest disconnected") } }
    }
    while true {
        let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return }
        buf.append(contentsOf: chunk[0..<n])
        while let nl = buf.firstIndex(of: 0x0A) {
            let head = String(decoding: buf[0..<nl], as: UTF8.self)
            if !authed {
                guard head == "K \(token)" else { log("bad token, connection closed"); return }
                authed = true
                buf.removeFirst(nl + 1)
                DispatchQueue.main.async {
                    if conn >= 0 { shutdown(conn, SHUT_RDWR) }
                    conn = fd
                    lastCount = pb.changeCount
                    log("guest connected")
                }
                continue
            }
            guard head.hasPrefix("T "), let size = Int(head.dropFirst(2)), size >= 0 else {
                log("bad frame header")
                return
            }
            if buf.count < nl + 1 + size { break }
            receive(Array(buf[(nl + 1)..<(nl + 1 + size)]))
            buf.removeFirst(nl + 1 + size)
        }
        if !authed && buf.count > 512 { return }
    }
}

// Send new Mac pasteboard text to the guest. Main thread.
func poll() {
    let c = pb.changeCount
    if c == lastCount { return }
    lastCount = c
    guard let types = pb.types, types.contains(.string),
          let s = pb.string(forType: .string) else { return }
    if s == lastReceived { return }
    lastReceived = nil
    if conn < 0 { return }
    let b = toNextstep(s)
    var frame = Array("T \(b.count)\n".utf8)
    frame.append(contentsOf: b)
    if writeAll(conn, frame) {
        log("mac -> guest, \(b.count) bytes")
    } else {
        log("write failed: \(String(cString: strerror(errno)))")
        shutdown(conn, SHUT_RDWR)
    }
}

signal(SIGPIPE, SIG_IGN)
let lfd = socket(AF_INET, SOCK_STREAM, 0)
var one: Int32 = 1
setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
var addr = sockaddr_in()
addr.sin_family = sa_family_t(AF_INET)
addr.sin_port = port.bigEndian
addr.sin_addr.s_addr = inet_addr("127.0.0.1")
let bound = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
}
if bound != 0 || listen(lfd, 4) != 0 {
    log("cannot listen on 127.0.0.1:\(port): \(String(cString: strerror(errno)))")
    exit(1)
}
log("listening on 127.0.0.1:\(port)")
Thread.detachNewThread {
    while true {
        let fd = accept(lfd, nil, nil)
        if fd < 0 { continue }
        Thread.detachNewThread { serve(fd) }
    }
}
let timer = Timer(timeInterval: 1.0, repeats: true) { _ in poll() }
timer.tolerance = 0.2
RunLoop.main.add(timer, forMode: .common)
RunLoop.main.run()
