import Foundation
import Dispatch
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@main
struct CoreTests {
    static var failures = 0

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() {
            print("PASS: \(message)")
        } else {
            failures += 1
            print("FAIL: \(message)")
        }
    }

    static func main() throws {
        if CommandLine.arguments.count > 1 {
            switch CommandLine.arguments[1] {
            case "--fixture-large-stderr":
                FileHandle.standardError.write(Data(repeating: 120, count: 2 * 1_024 * 1_024))
                FileHandle.standardOutput.write(Data("{\"ok\":true}\n".utf8))
                return
            case "--fixture-wait":
                Thread.sleep(forTimeInterval: 20)
                return
            case "--fixture-ignore-term":
                _ = signal(SIGTERM, SIG_IGN)
                FileHandle.standardOutput.write(Data("READY\n".utf8))
                Thread.sleep(forTimeInterval: 20)
                return
            case "--fixture-inherited-pipe":
                let child = Process()
                child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
                child.arguments = ["--fixture-wait"]
                child.standardOutput = FileHandle.standardOutput
                child.standardError = FileHandle.standardError
                try child.run()
                FileHandle.standardOutput.write(Data("\(child.processIdentifier)\n".utf8))
                return
            default:
                exit(2)
            }
        }

        expect(SleepPreventionParser.parseSleepDisabled(from: "System-wide power settings:\n SleepDisabled\t\t1\n") == true,
               "pmset SleepDisabled 1 parses as enabled")
        expect(SleepPreventionParser.parseSleepDisabled(from: " SleepDisabled        0\n") == false,
               "pmset SleepDisabled 0 parses as disabled")
        expect(SleepPreventionParser.parseSleepDisabled(from: " sleep 1\n") == nil,
               "pmset output without SleepDisabled returns nil")
        expect(SleepPreventionParser.isUserCanceled("execution error: User canceled. (-128)") &&
               SleepPreventionParser.isUserCanceled("execution error: Cancelado (-128)") &&
               !SleepPreventionParser.isUserCanceled("pmset failed"),
               "osascript user cancel detection matches English and localized (-128) cancellation only")

        expect(ReceiveSummary.parse("moved 0/0 files\n") == ReceiveSummary(moved: 0, total: 0),
               "empty inbox is a zero-file result")
        expect(ReceiveSummary.parse("wrote a as b (10 bytes)\r\nmoved 1/1 files\r\n\r\n")
                == ReceiveSummary(moved: 1, total: 1), "CRLF summary is accepted")
        expect(ReceiveSummary.parse("moved 99/99 files\nactually not a summary\n") == nil,
               "only the final nonempty line is a summary")
        expect(ReceiveSummary.parse("wrote moved 1/1 files") == nil,
               "filenames cannot impersonate the final summary")
        expect(ReceiveSummary.parse("moved 9/1 files") == nil, "impossible receive counts are rejected")
        expect(ReceiveSummary.parse("moved 999999999999999999999999/1 files") == nil,
               "overflowed receive counts are rejected")

        let statusJSON = #"{"BackendState":"Running","AuthURL":"","Self":{"HostName":"my-mac","UserID":123},"Peer":{"p":{"HostName":"remote","DNSName":"remote.example.ts.net.","TailscaleIPs":["fd7a:115c:a1e0::1"],"UserID":123,"TaildropTarget":5}}}"#
        let status = try JSONDecoder().decode(TailscaleStatus.self, from: Data(statusJSON.utf8))
        expect(status.selfNode?.userID == 123, "Self uses the same peer model")
        expect(status.peer?["p"]?.displayName == "remote", "DNS display name is decoded")
        let receiver = TransferTarget(name: "remote", address: "fd7a:115c:a1e0::1", peerID: nil)
        expect(status.containsRecipient(receiver) && receiver.cliDestination == "[fd7a:115c:a1e0::1]:",
               "IPv6 Taildrop addresses are validated and bracketed")
        expect(!status.containsRecipient(TransferTarget(name: "remote", address: receiver.address, peerID: "old-id")),
               "a stale device identity cannot reuse the same recipient IP")
        expect(status.peer?["p"]?.taildropUnavailableReason == nil,
               "offline peers remain eligible for a real reachability attempt")
        let unsupported = try JSONDecoder().decode(PeerInfo.self, from: Data(#"{"HostName":"x","TaildropTarget":7}"#.utf8))
        expect(unsupported.taildropUnavailableReason != nil, "unsupported target is unavailable")
        let older = try JSONDecoder().decode(PeerInfo.self, from: Data(#"{"HostName":"x"}"#.utf8))
        expect(older.transferTarget == nil && older.sendUnavailableReason != nil,
               "missing IP does not fall back to an ambiguous host name")
        let ssh6 = try JSONDecoder().decode(PeerInfo.self, from: Data(#"{"TailscaleIPs":["fd7a:115c:a1e0::1"],"Online":true}"#.utf8))
        expect(ssh6.sshURL?.absoluteString == "ssh://[fd7a:115c:a1e0::1]", "IPv6-only SSH opens a valid URL")
        expect(older.taildropUnavailableReason == nil, "older peers without TaildropTarget remain compatible")
        let unknown = try JSONDecoder().decode(PeerInfo.self, from: Data(#"{"HostName":"x","TaildropTarget":0}"#.utf8))
        expect(unknown.taildropUnavailableReason != nil, "explicitly unknown target is not declared available")
        let emptyWaiting = try JSONDecoder().decode(Optional<[WaitingFile]>.self, from: Data("null".utf8))
        expect(emptyWaiting == nil, "empty long-poll response may be JSON null")
        let preferences = try JSONDecoder().decode(DaemonPreferences.self,
            from: Data(#"{"WantRunning":true,"ExitNodeID":"","ExitNodeIP":"","ExitNodeAllowLANAccess":false,"PrivateKey":"ignored"}"#.utf8))
        expect(preferences.wantRunning == true && !preferences.hasExitNode,
               "preferences decode without retaining private fields")
        expect(!preferences.advertisesExitNode, "missing AdvertiseRoutes does not advertise an exit node")
        var refresh = StatusRefreshQueue()
        var completed = [Int]()
        expect(refresh.begin { completed.append(1) }, "a status refresh starts a single worker")
        expect(!refresh.begin { completed.append(2) }, "a second caller does not start a parallel worker")
        expect(refresh.finish() == nil && completed.isEmpty, "a read predating a command cannot satisfy a fresh completion")
        expect(refresh.begin(), "the coalesced follow-up runs")
        refresh.invalidate()
        expect(refresh.finish() == nil, "an event invalidates an older in-flight snapshot")
        expect(refresh.begin() && !refresh.begin(), "ordinary refreshes share an in-flight read")
        refresh.finish()?.forEach { $0() }
        expect(completed == [1, 2] && !refresh.inFlight, "completions run once and in order after a fresh read")
        let routeCases: [([String], Bool)] = [
            ([], false), (["10.0.0.0/24"], false),
            (["0.0.0.0/0", "::/0"], true), (["0.0.0.0/0"], true), (["::/0"], true)
        ]
        for (routes, expected) in routeCases {
            let data = try JSONEncoder().encode(["AdvertiseRoutes": routes])
            let prefs = try JSONDecoder().decode(DaemonPreferences.self, from: data)
            expect(prefs.advertisesExitNode == expected, "exit node advertising for routes \(routes) is \(expected)")
        }

        var events: [IpnNotify] = []
        let streamToken = CancellationToken()
        let stream = BusStreamDecoder(cancellation: streamToken) { events.append($0) }
        stream.consume(Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r".utf8))
        stream.consume(Data("\n{\"State\":6}\n{\"Prefs\":{\"Want".utf8))
        stream.consume(Data("Running\":true}}\r\n".utf8))
        expect(events.count == 2 && events[0].state == 6 && events[1].prefs?.wantRunning == true,
               "fragmented headers and NDJSON are reassembled")
        expect(!streamToken.isCancelled && stream.outcome().error == nil,
               "valid stream stays open")
        let deniedToken = CancellationToken()
        let denied = BusStreamDecoder(cancellation: deniedToken) { _ in failures += 1 }
        denied.consume(Data("HTTP/1.1 403 Forbidden\r\n\r\nfile access denied\n".utf8))
        expect(deniedToken.isCancelled && denied.outcome().error?.contains("403") == true,
               "HTTP permission failure cancels stream with a clear diagnostic")
        let malformedToken = CancellationToken()
        let malformed = BusStreamDecoder(cancellation: malformedToken) { _ in failures += 1 }
        malformed.consume(Data("HTTP/1.1 200 OK\r\n\r\nnot JSON\n".utf8))
        expect(malformedToken.isCancelled, "malformed stream cannot silently look connected")
        let oversizedToken = CancellationToken()
        let oversized = BusStreamDecoder(cancellation: oversizedToken) { _ in failures += 1 }
        oversized.consume(Data("HTTP/1.1 200 OK\r\n\r\n".utf8))
        for _ in 0..<70 { oversized.consume(Data(repeating: 120, count: 16_384)) }
        expect(oversizedToken.isCancelled, "unterminated NDJSON has a bounded buffer")
        let hugeHeaders = CancellationToken()
        let hugeStream = BusStreamDecoder(cancellation: hugeHeaders) { _ in failures += 1 }
        hugeStream.consume(Data(("HTTP/1.1 200 OK\r\nX: " + String(repeating: "x", count: 32_740)).utf8))
        hugeStream.consume(Data("yyyyyyyyyyyyyyyyyyyy\r\n\r\n{\"State\":6}\n".utf8))
        expect(hugeHeaders.isCancelled && hugeStream.outcome().error != nil,
               "header limit is enforced even when the final chunk contains the delimiter")
        var batched = [Int]()
        let batchStream = BusStreamDecoder(cancellation: CancellationToken()) { if let state = $0.state { batched.append(state) } }
        for byte in "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\n\n\n{\"State\":6}\r\n{\"State\":3}\n".utf8 {
            batchStream.consume(Data([byte]))
        }
        expect(batched == [6, 3], "bytewise interim response and CRLF events are consumed in order")

        // Chunked NDJSON bus stream: bytewise delivery, chunk extensions, split JSON across chunks, and trailers.
        var chunkedEvents = [Int]()
        let chunkedToken = CancellationToken()
        let chunkedStream = BusStreamDecoder(cancellation: chunkedToken) { if let s = $0.state { chunkedEvents.append(s) } }
        let chunkedWire = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
            + "c;ext=1\r\n{\"State\":6}\n\r\n"
            + "6\r\n{\"Stat\r\n"
            + "6\r\ne\":3}\n\r\n"
            + "0\r\nX-End: 1\r\n\r\n"
        for byte in chunkedWire.utf8 { chunkedStream.consume(Data([byte])) }
        expect(chunkedEvents == [6, 3] && !chunkedToken.isCancelled && chunkedStream.outcome().error == nil,
               "bytewise chunked HTTP/1.1 NDJSON stream with extensions and trailers decodes cleanly")

        let badChunkToken = CancellationToken()
        let badChunkStream = BusStreamDecoder(cancellation: badChunkToken) { _ in failures += 1 }
        badChunkStream.consume(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nZZ\r\n".utf8))
        expect(badChunkToken.isCancelled && badChunkStream.outcome().error != nil,
               "malformed chunk size cancels stream with error")

        let smuggleToken = CancellationToken()
        let smuggleStream = BusStreamDecoder(cancellation: smuggleToken) { _ in failures += 1 }
        smuggleStream.consume(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n".utf8))
        expect(smuggleToken.isCancelled && smuggleStream.outcome().error != nil,
               "ambiguous Transfer-Encoding + Content-Length framing is rejected")

        let dupTEToken = CancellationToken()
        let dupTEStream = BusStreamDecoder(cancellation: dupTEToken) { _ in failures += 1 }
        dupTEStream.consume(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
        expect(dupTEToken.isCancelled && dupTEStream.outcome().error != nil,
               "duplicate Transfer-Encoding header is rejected")

        // Deterministic randomized HTTP/1.1 chunked + NDJSON fragmentation fuzz test (200 trials).
        var rngState: UInt64 = 0x1234_5678_9abc_def0
        func nextRand(_ bound: Int) -> Int {
            rngState &+= 0x9e3779b97f4a7c15
            var z = rngState
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return Int((z ^ (z >> 31)) % UInt64(bound))
        }
        var fuzzFailures = 0
        for trial in 0..<200 {
            let count = 1 + nextRand(6)
            var expectedStates: [Int] = []
            var body = Data()
            for i in 0..<count {
                let s = (trial + i) % 8
                expectedStates.append(s)
                body.append(Data("{\"State\":\(s)}\n".utf8))
            }
            var wire = Data()
            if nextRand(3) == 0 { wire.append(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
            wire.append(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
            var idx = 0
            while idx < body.count {
                let piece = min(body.count - idx, 1 + nextRand(19))
                let ext = nextRand(4) == 0 ? ";ext=\(idx)" : ""
                wire.append(Data("\(String(piece, radix: 16))\(ext)\r\n".utf8))
                wire.append(body[idx..<(idx + piece)])
                wire.append(Data("\r\n".utf8))
                idx += piece
            }
            wire.append(Data("0\r\n\r\n".utf8))
            var decoded: [Int] = []
            let tok = CancellationToken()
            let dec = BusStreamDecoder(cancellation: tok) { if let s = $0.state { decoded.append(s) } }
            var off = 0
            while off < wire.count {
                let step = min(wire.count - off, 1 + nextRand(23))
                dec.consume(Data(wire[off..<(off + step)]))
                off += step
            }
            if decoded != expectedStates || tok.isCancelled || dec.outcome().error != nil {
                fuzzFailures += 1
            }
        }
        expect(fuzzFailures == 0, "200 randomized chunked HTTP/1.1 fragmentation trials decoded identically")

        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        let executor = ProcessExecutor()
        let noisy = executor.run(executable: executable, arguments: ["--fixture-large-stderr"], timeout: 8)
        expect(noisy.succeeded, "large stderr does not deadlock stdout")
        expect(noisy.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == #"{"ok":true}"#,
               "JSON stdout stays separate from diagnostics")
        expect(noisy.outputTruncated && noisy.stderr.utf8.count <= 256 * 1_024,
               "diagnostic retention is bounded while the whole pipe drains")

        let timeoutStart = ProcessInfo.processInfo.systemUptime
        let timeout = executor.run(executable: executable, arguments: ["--fixture-wait"], timeout: 0.2)
        expect(timeout.timedOut && !timeout.succeeded, "command timeout is explicit")
        expect(ProcessInfo.processInfo.systemUptime - timeoutStart < 5,
               "timed-out subprocess returns promptly")

        let token = CancellationToken()
        let cancellationStart = ProcessInfo.processInfo.systemUptime
        let cancelled = executor.run(executable: executable, arguments: ["--fixture-ignore-term"],
                                     timeout: 8, cancellation: token, stdoutChunk: { chunk in
            if String(decoding: chunk, as: UTF8.self).contains("READY") { token.cancel() }
        })
        expect(cancelled.cancelled && !cancelled.timedOut, "cancellation differs from timeout")
        expect(ProcessInfo.processInfo.systemUptime - cancellationStart < 5,
               "SIGTERM-resistant child is stopped with bounded escalation")

        let alreadyCancelled = CancellationToken()
        alreadyCancelled.cancel()
        let skipped = executor.run(executable: executable, arguments: ["--fixture-wait"],
                                   timeout: 1, cancellation: alreadyCancelled)
        expect(skipped.cancelled, "pre-cancelled commands do not launch")

        let inheritedStart = ProcessInfo.processInfo.systemUptime
        let inherited = executor.run(executable: executable, arguments: ["--fixture-inherited-pipe"], timeout: 5)
        if let pid = Int32(inherited.stdout.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 {
            _ = kill(pid, SIGTERM)
        }
        expect(inherited.succeeded && inherited.outputTruncated,
               "descendant-held pipe is closed after the bounded drain window")
        expect(ProcessInfo.processInfo.systemUptime - inheritedStart < 5,
               "EOF cannot wait forever after the launched child exits")

        let closingExecutor = ProcessExecutor()
        let ready = DispatchSemaphore(value: 0)
        let closed = DispatchSemaphore(value: 0)
        let resultLock = NSLock()
        var closeResult: CommandResult?
        DispatchQueue.global(qos: .utility).async {
            let result = closingExecutor.run(executable: executable, arguments: ["--fixture-ignore-term"],
                                             timeout: 8, stdoutChunk: { data in
                if String(decoding: data, as: UTF8.self).contains("READY") { ready.signal() }
            })
            resultLock.lock()
            closeResult = result
            resultLock.unlock()
            closed.signal()
        }
        expect(ready.wait(timeout: .now() + 5) == .success, "shutdown fixture starts")
        closingExecutor.cancelAllAndWait(timeout: 2.5)
        expect(closed.wait(timeout: .now() + 1) == .success, "app shutdown reaps its tracked command")
        resultLock.lock()
        let shutdownWasCancelled = closeResult?.cancelled == true
        resultLock.unlock()
        expect(shutdownWasCancelled, "shutdown wakes an idle executor without polling")
        let late = closingExecutor.run(executable: executable, arguments: ["--fixture-wait"], timeout: 1)
        expect(late.cancelled, "queued work cannot launch after final shutdown")

        // New v2.5.0 network, peer, ping, profile, and timeout checks.
        expect(TailscaleNetworkHelpers.isValidIP("100.100.20.0") && TailscaleNetworkHelpers.isValidIP("fd7a:115c:a1e0::1")
               && !TailscaleNetworkHelpers.isValidIP("100.100.20.0;rm -rf /"),
               "IP validation accepts IPv4/IPv6 and rejects shell metacharacters")
        expect(TailscaleNetworkHelpers.extractHost(from: "132.145.88.53:41641") == "132.145.88.53"
               && TailscaleNetworkHelpers.extractHost(from: "[2001:db8::1]:41641") == "2001:db8::1",
               "endpoint host extraction handles IPv4 and bracketed IPv6")
        for ip in ["0.0.0.0", "10.255.255.255", "100.64.0.0", "100.127.255.255", "127.0.0.1",
                   "169.254.10.1", "172.16.0.0", "172.31.255.255", "192.0.0.2", "192.0.0.8",
                   "192.0.0.11", "192.0.0.170", "192.0.0.171", "192.88.99.2", "192.168.0.1",
                   "198.19.255.255", "224.0.0.1", "255.255.255.255", "1.1.1.1\n8.8.8.8",
                   "1.2.3.4:80", "2606:4700:4700::1111", "::ffff:1.1.1.1"] {
            expect(EgressCheckResult.publicAddress(ip, ipv6: false) == nil,
                   "IPv4 probe rejects invalid or non-public response \(ip.debugDescription)")
        }
        for ip in ["1.1.1.1", "100.63.255.255", "100.128.0.1", "172.15.255.255", "172.32.0.1",
                   "192.0.0.9", "192.0.0.10", "192.0.1.1", "198.20.0.1", "223.255.255.1"] {
            expect(EgressCheckResult.publicAddress(" \(ip)\r\n", ipv6: false) == ip,
                   "IPv4 probe accepts a single public address \(ip)")
        }
        expect(TailscaleNetworkHelpers.isPublicIP("132.145.88.53") && !TailscaleNetworkHelpers.isPublicIP("192.168.0.4")
               && !TailscaleNetworkHelpers.isPublicIP("100.100.20.0") && !TailscaleNetworkHelpers.isPublicIP("10.0.0.1")
               && !TailscaleNetworkHelpers.isPublicIP("192.0.2.1") && !TailscaleNetworkHelpers.isPublicIP("198.18.0.1")
               && !TailscaleNetworkHelpers.isPublicIP("198.51.100.1") && !TailscaleNetworkHelpers.isPublicIP("203.0.113.1")
               && TailscaleNetworkHelpers.isPublicIP("2606:4700:4700::1111")
               && !TailscaleNetworkHelpers.isPublicIP("fd7a:115c:a1e0::1")
               && !TailscaleNetworkHelpers.isPublicIP("2001:db8::1")
               && !TailscaleNetworkHelpers.isPublicIP("3fff::1")
               && !TailscaleNetworkHelpers.isPublicIP("3fff:0fff::1")
               && TailscaleNetworkHelpers.isPublicIP("3fff:1000::1")
               && !TailscaleNetworkHelpers.isPublicIP("2001:2::1")
               && !TailscaleNetworkHelpers.isPublicIP("2001:10::1")
               && !TailscaleNetworkHelpers.isPublicIP("2001:20::1"),
               "public IP classification excludes RFC1918, CGNAT, ULA, benchmark, ORCHID, and RFC3849/RFC9637 documentation ranges")
        expect(TailscaleNetworkHelpers.canonicalIP("fd7a:115c:a1e0:0000::0001") == "fd7a:115c:a1e0::1"
               && EgressCheckResult.publicAddress(" 2606:4700:4700:0000::1111\r\n", ipv6: true) == "2606:4700:4700::1111",
               "IPv6 canonicalization normalizes expanded notation")
        let badDNSPeer = try JSONDecoder().decode(PeerInfo.self, from: Data(#"{"DNSName":"bad..name.ts.net.","TailscaleIPs":["100.64.0.9"],"Online":true}"#.utf8))
        expect(badDNSPeer.sshTarget == "100.64.0.9", "malformed MagicDNS falls back to validated IP for SSH")
        let dupRecipientJSON = #"{"BackendState":"Running","Self":{"UserID":1},"Peer":{"a":{"ID":"n1","HostName":"a","UserID":1,"TailscaleIPs":["fd7a:115c:a1e0::1"]},"b":{"ID":"n2","HostName":"b","UserID":1,"TailscaleIPs":["fd7a:115c:a1e0:0::1"]}}}"#
        let dupStatus = try JSONDecoder().decode(TailscaleStatus.self, from: Data(dupRecipientJSON.utf8))
        expect(!dupStatus.containsRecipient(TransferTarget(name: "a", address: "fd7a:115c:a1e0::1", peerID: "n1")),
               "Taildrop rejects ambiguous duplicate canonical peer IPs")
        let localPing = try JSONDecoder().decode(PingResult.self, from: Data(#"{"IP":"100.64.0.1","LatencySeconds":0.001,"IsLocalIP":true}"#.utf8))
        expect(localPing.isLocalIP == true, "PingResult decodes IsLocalIP flag")
        expect(TailscaleNetworkHelpers.isValidProfileID("7f7b") && !TailscaleNetworkHelpers.isValidProfileID("7f7b;id"),
               "profile ID validator rejects unsafe characters")
        expect(!TailscaleNetworkHelpers.isValidProfileID("--list"), "profile IDs cannot be CLI flags")
        expect(!TailscaleNetworkHelpers.isValidIP("1.2.3.4\u{0}trailing") &&
               !TailscaleNetworkHelpers.isPublicIP("2606:4700::1\u{0}trailing"),
               "IP parsing rejects embedded NUL and trailing characters")
        expect(TailscaleNetworkHelpers.extractHost(from: "[2001:db8::1]oops") == nil &&
               TailscaleNetworkHelpers.extractHost(from: "132.145.88.53:65536") == nil,
               "malformed endpoint suffixes do not produce a public IP")
        let mixedPeer = try JSONDecoder().decode(PeerInfo.self, from: Data(#"{"TailscaleIPs":["bad","fd7a:115c:a1e0::1"],"Online":false,"CurAddr":"1.2.3.4:1234"}"#.utf8))
        expect(mixedPeer.primaryAddress == "fd7a:115c:a1e0::1", "a valid IPv6 target wins over an invalid first address")
        expect(mixedPeer.connectionSummary == "Offline", "an offline peer is not labeled direct using its last endpoint")

        let richPeerJSON = #"{"ID":"node-1","HostName":"box","DNSName":"box.tail.ts.net.","OS":"linux","TailscaleIPs":["100.100.1.0","fd7a:115c:a1e0::1"],"CurAddr":"132.145.88.53:41641","Addrs":["192.168.1.5:41641","132.145.88.53:41641"],"Relay":"tok","Online":true,"RxBytes":2048,"TxBytes":4096}"#
        let richPeer = try JSONDecoder().decode(PeerInfo.self, from: Data(richPeerJSON.utf8))
        expect(richPeer.ipv4Address == "100.100.1.0" && richPeer.ipv6Address == "fd7a:115c:a1e0::1"
               && richPeer.magicDNSName == "box.tail.ts.net" && richPeer.publicIP == "132.145.88.53"
               && richPeer.isSSHCapable && richPeer.sshTarget == "box.tail.ts.net"
               && richPeer.connectionSummary.contains("Direct (132.145.88.53:41641)")
               && richPeer.trafficSummary == "Rx 2.0 KB · Tx 4.0 KB",
               "rich peer metadata decodes IPv4, IPv6, MagicDNS, Public IP, SSH, and traffic")

        let directPing = try JSONDecoder().decode(PingResult.self, from: Data(#"{"LatencySeconds":0.0124,"Endpoint":"132.145.88.53:41641"}"#.utf8))
        expect(directPing.formattedSummary == "12.4 ms · Direct (132.145.88.53:41641)", "direct ping summary formats cleanly")
        let derpPing = try JSONDecoder().decode(PingResult.self, from: Data(#"{"LatencySeconds":0.0368,"DERPRegionCode":"tok"}"#.utf8))
        expect(derpPing.formattedSummary == "36.8 ms · DERP (tok)", "DERP ping summary formats cleanly")

        let profJSON = #"[{"ID":"7f7b","Name":"acct","NetworkProfile":{"DisplayName":"example.github"},"UserProfile":{"LoginName":"me@example"}}]"#
        let profs = try JSONDecoder().decode([TailscaleProfile].self, from: Data(profJSON.utf8))
        expect(profs.count == 1 && profs[0].displayLabel == "me@example (example.github)", "profile model decodes cleanly")

        let curlTimeout = CommandResult(exitCode: 28, stdout: "", stderr: "timed out", timedOut: false, cancelled: false, outputTruncated: false)
        let normalErr = CommandResult(exitCode: 1, stdout: "", stderr: "err", timedOut: false, cancelled: false, outputTruncated: false)
        expect(curlTimeout.isTransientTimeout && !normalErr.isTransientTimeout, "curl exit code 28 is detected as transient timeout")

        // Regression test for TailscaleBusWatcher semaphore signal accumulation across repeated stop() calls.
        let busLock = NSLock()
        var busAttempts = 0
        let dummyClient = TailscaleClient(configuration: RuntimeConfiguration(tailscalePath: "/usr/bin/false", socketPath: "/nonexistent"))
        let busWatcher = TailscaleBusWatcher(client: dummyClient, beforeConnection: {
            busLock.lock(); busAttempts += 1; busLock.unlock()
            throw TailscaleClientError.configuration("missing socket fixture")
        })
        for _ in 0..<25 { busWatcher.stop() }
        busWatcher.start()
        Thread.sleep(forTimeInterval: 0.45)
        busWatcher.stop()
        busLock.lock(); let observedAttempts = busAttempts; busLock.unlock()
        expect(observedAttempts >= 1 && observedAttempts <= 2,
               "repeated stop() calls while stopped do not defeat TailscaleBusWatcher retry backoff (attempts=\(observedAttempts))")

        try testServeAndExpandedPreferences()
        try testNativeUnixHTTPTransport()

        print("\n\(failures == 0 ? "All core checks passed." : "\(failures) checks failed.")")
        exit(failures == 0 ? 0 : 1)
    }

    static func testServeAndExpandedPreferences() throws {
        // Expanded DaemonPreferences decoding
        let fullPrefsJSON = #"""
        {
          "WantRunning": true,
          "CorpDNS": true,
          "RouteAll": true,
          "ShieldsUp": true,
          "RunSSH": true,
          "RunWebClient": true,
          "Hostname": "mac-studio",
          "ProfileName": "Work",
          "OperatorUser": "alice",
          "PostureChecking": true,
          "AppConnector": {"Advertise": true},
          "AutoUpdate": {"Check": true, "Apply": "unset"},
          "AdvertiseRoutes": ["0.0.0.0/0", "::/0", "192.168.1.0/24", "10.0.0.0/8"],
          "RelayServerPort": 40000
        }
        """#
        let fullPrefs = try JSONDecoder().decode(DaemonPreferences.self, from: Data(fullPrefsJSON.utf8))
        expect(fullPrefs.shieldsUp == true && fullPrefs.runSSH == true && fullPrefs.runWebClient == true,
               "expanded security preferences decode accurately")
        expect(fullPrefs.hostname == "mac-studio" && fullPrefs.profileName == "Work" && fullPrefs.relayServerPort == 40000,
               "hostname, nickname, and relay port decode accurately")
        expect(fullPrefs.advertisesAppConnector && fullPrefs.postureChecking == true &&
               fullPrefs.autoUpdateCheck == true && fullPrefs.autoUpdateApply == nil,
               "AppConnector, PostureChecking, and OptBool unset decode accurately")
        expect(fullPrefs.advertisesExitNode && fullPrefs.advertisedSubnetRoutes == ["192.168.1.0/24", "10.0.0.0/8"],
               "advertisedSubnetRoutes excludes exit node default routes")
        let autoApplyTrue = try JSONDecoder().decode(DaemonPreferences.self, from: Data(#"{"AutoUpdate":{"Check":false,"Apply":true}}"#.utf8))
        expect(autoApplyTrue.autoUpdateCheck == false && autoApplyTrue.autoUpdateApply == true,
               "AutoUpdate Apply boolean decodes true")

        // ServeConfig decoding, entry extraction, and turnOffArguments
        let serveJSON = #"""
        {
          "TCP": {
            "443": {"HTTPS": true},
            "8080": {"HTTP": true},
            "5432": {"TCPForward": "127.0.0.1:5432"},
            "8443": {"TCPForward": "127.0.0.1:9000", "TerminateTLS": "my-mac.tailnet.ts.net", "ProxyProtocol": 2}
          },
          "Web": {
            "my-mac.tailnet.ts.net:443": {
              "Handlers": {
                "/": {"Proxy": "http://127.0.0.1:3000"},
                "/docs": {"Path": "/Users/alice/site"}
              }
            },
            "my-mac.tailnet.ts.net:8080": {
              "Handlers": {
                "/": {"Text": "hello"}
              }
            }
          },
          "AllowFunnel": {
            "my-mac.tailnet.ts.net:443": true
          },
          "Foreground": {
            "sess-1": {
              "TCP": {"9999": {"HTTPS": true}},
              "Web": {
                "my-mac.tailnet.ts.net:9999": {
                  "Handlers": {"/": {"Proxy": "http://127.0.0.1:9999"}}
                }
              }
            }
          }
        }
        """#
        let serveCfg = try JSONDecoder().decode(ServeConfig.self, from: Data(serveJSON.utf8))
        let entries = serveCfg.entries(defaultHost: "my-mac.tailnet.ts.net.")
        expect(entries.count == 6 && serveCfg.hasBackgroundEntries,
               "ServeConfig decodes HTTPS, HTTP, TCP, TLS-terminated TCP, Funnel, and Foreground entries")
        let funnelRoot = entries.first { $0.isFunnel && $0.port == 443 && $0.mountPath == "/" }
        let funnelDocs = entries.first { $0.isFunnel && $0.port == 443 && $0.mountPath == "/docs" }
        let tcpEntry = entries.first { $0.protocolKind == .tcp && $0.port == 5432 }
        let tlsEntry = entries.first { $0.protocolKind == .tlsTerminatedTCP && $0.port == 8443 }
        let fgEntry = entries.first { $0.isForeground && $0.port == 9999 }
        expect(funnelRoot?.urlString == "https://my-mac.tailnet.ts.net/" &&
               funnelRoot?.turnOffArguments == ["funnel", "--yes", "--https=443", "off"],
               "Funnel root HTTPS entry formats clean URL and turnOffArguments")
        expect(funnelDocs?.urlString == "https://my-mac.tailnet.ts.net/docs" &&
               funnelDocs?.turnOffArguments == ["funnel", "--yes", "--https=443", "--set-path=/docs", "off"],
               "Funnel mounted path includes --set-path in turnOffArguments")
        expect(tcpEntry?.browsableURL == nil && tcpEntry?.turnOffArguments == ["serve", "--yes", "--tcp=5432", "off"],
               "raw TCP serve entry is non-browsable and formats --tcp off args")
        expect(tlsEntry?.proxyProtocol == 2 && tlsEntry?.turnOffArguments == ["serve", "--yes", "--tls-terminated-tcp=8443", "off"],
               "TLS-terminated TCP entry preserves ProxyProtocol and turnOffArguments")
        expect(fgEntry != nil && fgEntry?.isForeground == true,
               "Foreground CLI serve entries are surfaced and marked foreground")

        // Prevent Sleep timer input and display
        for (text, minutes) in [("90", 90), (" 1:30 ", 90), ("0:01", 1), ("168:00", 10080), ("1", 1)] {
            expect(SleepTimerFormat.minutes(from: text) == minutes, "timer input \(text) is accepted")
        }
        for text in ["", "0", "0:00", "-5", "1:60", "1:2:3", "10081", "1.5", "2h", "999999999999", ":30"] {
            expect(SleepTimerFormat.minutes(from: text) == nil, "timer input '\(text)' is rejected")
        }
        expect(SleepTimerFormat.remaining(20) == "1m left" && SleepTimerFormat.remaining(1800) == "30m left" &&
               SleepTimerFormat.remaining(3600) == "1h left" && SleepTimerFormat.remaining(3601) == "1h 1m left",
               "timer shows the time left rounded up to a minute")
        expect(ServeCommandBuilder.validateEndpoints("192.0.2.1:40000, [2001:db8::1]:40000") == ["192.0.2.1:40000", "[2001:db8::1]:40000"] &&
               ServeCommandBuilder.validateEndpoints(" ") == [], "relay endpoints accept IPv4, bracketed IPv6 and blank input")
        for text in ["192.0.2.1", "host:40000", "2001:db8::1:40000", "192.0.2.1:0", "192.0.2.1:70000", "[192.0.2.1]:1", "192.0.2.1:1,"] {
            expect(ServeCommandBuilder.validateEndpoints(text) == nil, "relay endpoint \(text) is rejected")
        }
        expect(ServeCommandBuilder.validateUserName("jane.doe") == "jane.doe" && ServeCommandBuilder.validateUserName("") == "" &&
               ServeCommandBuilder.validateUserName("--reset") == nil && ServeCommandBuilder.validateUserName("a b") == nil,
               "operator names reject flags and spaces")
        expect(ServeCommandBuilder.validateShareName(" My Docs ") == "my docs" && ServeCommandBuilder.validateShareName("-x") == nil &&
               ServeCommandBuilder.validateShareName("a/b") == nil && ServeCommandBuilder.validateShareName("") == nil,
               "share names are normalized and reject flags and paths")

        // Taildrive folder listings
        func listing(_ hrefs: [String], prefix: String = "D") -> Data {
            let rows = hrefs.map { "<\(prefix):response><\(prefix):href>\($0)</\(prefix):href></\(prefix):response>" }.joined()
            return Data("<?xml version=\"1.0\"?><\(prefix):multistatus xmlns:\(prefix)=\"DAV:\">\(rows)</\(prefix):multistatus>".utf8)
        }
        expect((try? TaildriveListing.children(of: ["example.com"], in: listing(["/example.com/", "/example.com/n/", "/example.com/i53/", "/example.com/n/"]))) == ["i53", "n"],
               "Taildrive lists direct children once and skips the folder itself")
        expect((try? TaildriveListing.children(of: ["example.com", "n"], in: listing(["/example.com/n/my%20docs/", "http://100.100.100.100:8080/example.com/n/a&amp;b"], prefix: "x"))) == ["a&b", "my docs"],
               "Taildrive decodes names, full links and other namespace prefixes")
        expect((try? TaildriveListing.children(of: ["example.com", "n"], in: listing(["/example.com/other/x/", "/example.com/n/x/y/", "/example.com/n/%2e%2e/", "/example.com/n/a%2Fb/", "/example.com/n/a%0Ab/"]))) == [],
               "Taildrive ignores links outside the folder and unsafe names")
        expect((try? TaildriveListing.children(of: ["my 100% net", "n"], in: listing(["/my 100% net/n/", "/my 100% net/n/my%20docs/"]))) == ["my docs"] &&
               (try? TaildriveListing.children(of: ["my 100% net"], in: listing(["/my%20100%25%20net/n/"]))) == ["n"],
               "Taildrive accepts parent paths with or without encoding")
        for body in ["", "taildrive not enabled", "<html></html>", "<D:multistatus xmlns:D=\"DAV:\">"] {
            expect((try? TaildriveListing.children(of: [], in: Data(body.utf8))) == nil, "an unreadable Taildrive answer is an error, not an empty list")
        }
        expect(TaildriveListing.address(["example.com", "n", "my docs (1)"])?.hasPrefix("http://100.100.100.100:8080/example.com/n/my%20docs%20") == true &&
               TaildriveListing.address(["a/b", "c?d#e"]) == "http://100.100.100.100:8080/a%2Fb/c%3Fd%23e" &&
               TaildriveListing.address(["example.com", ".."]) == nil, "Taildrive addresses are encoded and cannot leave the share")

        let driveMount = DriveMount(address: "http://100.100.100.100:8080/example.com/n/my%20docs/", path: "/Volumes/my docs")
        expect(driveMount.matches("http://100.100.100.100:8080/example.com/n/my%20docs") && driveMount.name == "my docs" && driveMount.device == "n" &&
               !driveMount.matches("http://100.100.100.100:8080/example.com/n/my") && !driveMount.matches("http://127.0.0.1:8080/example.com/n/my%20docs"),
               "mounted folders are matched by their full Taildrive address")

        // Approval links and post-command confirmation
        let approval = "\nFunnel is not enabled on your tailnet.\nTo enable, visit:\n\n         https://login.tailscale.com/f/funnel?node=abc\n"
        expect(ServeCommandBuilder.approvalURL(in: approval)?.absoluteString == "https://login.tailscale.com/f/funnel?node=abc",
               "approval link is read from CLI output")
        for output in ["Available on the internet:\n\nhttps://mac.example.ts.net/\n|-- proxy http://127.0.0.1:3000",
                       "http://login.tailscale.com/f/funnel", "https://login.tailscale.com.example.com/f/funnel",
                       "https://login.tailscale.com@example.com/f/funnel", ""] {
            expect(ServeCommandBuilder.approvalURL(in: output) == nil, "other output is not treated as an approval link")
        }
        let confirmConfig = try JSONDecoder().decode(ServeConfig.self, from: Data(#"""
        {"TCP":{"443":{"HTTPS":true},"8443":{"HTTPS":true},"10000":{"TCPForward":"127.0.0.1:22","TerminateTLS":"mac.example.ts.net"}},
         "Web":{"mac.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3000"}}},
                "mac.example.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3001"}}}},
         "AllowFunnel":{"mac.example.ts.net:443":true,"mac.example.ts.net:10000":true},
         "Foreground":{"s":{"TCP":{"9000":{"HTTPS":true}},"Web":{"mac.example.ts.net:9000":{"Handlers":{"/":{"Text":"x"}}}}}}}
        """#.utf8))
        expect(confirmConfig.hasBackgroundEndpoint(funnel: true, protocolKind: .https, port: 443) &&
               confirmConfig.hasBackgroundEndpoint(funnel: false, protocolKind: .https, port: 8443) &&
               confirmConfig.hasBackgroundEndpoint(funnel: true, protocolKind: .tlsTerminatedTCP, port: 10000),
               "started Serve and Funnel endpoints are confirmed")
        expect(!confirmConfig.hasBackgroundEndpoint(funnel: true, protocolKind: .https, port: 8443) &&
               !confirmConfig.hasBackgroundEndpoint(funnel: false, protocolKind: .https, port: 9000) &&
               !confirmConfig.hasBackgroundEndpoint(funnel: false, protocolKind: .tcp, port: 5432),
               "private, foreground and missing endpoints are not confirmed")

        // ServeCommandBuilder validation
        let serveArgs = try ServeCommandBuilder.buildStartArguments(
            funnel: false, protocolKind: .https, port: 8443, mountPath: "api", target: "http://127.0.0.1:3000"
        )
        expect(serveArgs == ["serve", "--bg", "--yes", "--https=8443", "--set-path=/api", "http://127.0.0.1:3000"],
               "ServeCommandBuilder normalizes mount path and builds background serve args")
        let funnelArgs = try ServeCommandBuilder.buildStartArguments(
            funnel: true, protocolKind: .tlsTerminatedTCP, port: 443, mountPath: "/ignored", target: "127.0.0.1:9899", proxyProtocol: 2
        )
        expect(funnelArgs == ["funnel", "--bg", "--yes", "--tls-terminated-tcp=443", "--proxy-protocol=2", "127.0.0.1:9899"],
               "ServeCommandBuilder builds Funnel TLS-TCP args with proxy protocol and omits mount path")
        var rejectedHTTPFunnel = false
        do { _ = try ServeCommandBuilder.buildStartArguments(funnel: true, protocolKind: .http, port: 443, mountPath: "/", target: "3000") }
        catch ServeCommandError.unsupportedFunnelProtocol { rejectedHTTPFunnel = true }
        var rejectedFunnelPort = false
        do { _ = try ServeCommandBuilder.buildStartArguments(funnel: true, protocolKind: .https, port: 3000, mountPath: "/", target: "3000") }
        catch ServeCommandError.invalidFunnelPort { rejectedFunnelPort = true }
        var rejectedDashTarget = false
        do { _ = try ServeCommandBuilder.buildStartArguments(funnel: false, protocolKind: .https, port: 443, mountPath: "/", target: "--evil") }
        catch ServeCommandError.invalidTarget { rejectedDashTarget = true }
        expect(rejectedHTTPFunnel && rejectedFunnelPort && rejectedDashTarget,
               "ServeCommandBuilder rejects HTTP funnel, non-allowlisted funnel ports, and flag-like targets")

        // Settings input validators
        expect(ServeCommandBuilder.validateHostname("my-mac-01") == "my-mac-01" &&
               ServeCommandBuilder.validateHostname("") == "" &&
               ServeCommandBuilder.validateHostname("-bad") == nil &&
               ServeCommandBuilder.validateHostname("bad host") == nil,
               "hostname validator accepts RFC labels and empty reset, rejects invalid names")
        expect(ServeCommandBuilder.validateRelayPort("40000") == "40000" &&
               ServeCommandBuilder.validateRelayPort("0") == "0" &&
               ServeCommandBuilder.validateRelayPort("") == "" &&
               ServeCommandBuilder.validateRelayPort("70000") == nil,
               "relay port validator accepts 0..65535 and empty disable")
        expect(ServeCommandBuilder.validateSubnetRoutes("192.168.1.0/24, fd00::/64") == ["192.168.1.0/24", "fd00::/64"] &&
               ServeCommandBuilder.validateSubnetRoutes("") == [] &&
               ServeCommandBuilder.validateSubnetRoutes("192.168.1.0/33") == nil &&
               ServeCommandBuilder.validateSubnetRoutes("not-a-cidr") == nil,
               "subnet route validator validates IPv4 and IPv6 CIDRs strictly")
    }

    static func testNativeUnixHTTPTransport() throws {
        let sockPath = "/tmp/trayscale-http-test-\(getpid())-\(UInt32.random(in: 1000...9999)).sock"
        _ = unlink(sockPath)
        defer { _ = unlink(sockPath) }

        #if canImport(Darwin)
        let serverFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let serverFD = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard serverFD >= 0 else {
            expect(false, "create local test Unix socket")
            return
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        #if canImport(Darwin)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        let bytes = Array(sockPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            bytes.withUnsafeBufferPointer { src in dst.baseAddress!.copyMemory(from: src.baseAddress!, byteCount: src.count) }
        }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Darwin)
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #else
                Glibc.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #endif
            }
        }
        guard bound == 0, listen(serverFD, 16) == 0 else {
            _ = close(serverFD)
            expect(false, "bind and listen on local test Unix socket")
            return
        }

        final class AtomicFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
            func set() { lock.lock(); value = true; lock.unlock() }
        }
        let stopServer = AtomicFlag()
        let serverDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            defer { _ = close(serverFD); serverDone.signal() }
            while true {
                var pfd = pollfd(fd: serverFD, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, 50)
                if stopServer.get() { break }
                if ready <= 0 { continue }
                let conn = accept(serverFD, nil, nil)
                if conn < 0 { continue }
                DispatchQueue.global(qos: .utility).async {
                    defer { _ = close(conn) }
                    var reqBuf = [UInt8](repeating: 0, count: 4096)
                    let n = recv(conn, &reqBuf, reqBuf.count, 0)
                    guard n > 0 else { return }
                    let req = String(decoding: reqBuf.prefix(n), as: UTF8.self)
                    let firstLine = req.replacingOccurrences(of: "\r\n", with: "\n")
                        .split(separator: "\n", maxSplits: 1).first ?? ""
                    let target = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                    func sendRaw(_ text: String) {
                        let data = Data(text.utf8)
                        data.withUnsafeBytes { raw in
                            var off = 0
                            while off < raw.count {
                                let w = send(conn, raw.baseAddress!.advanced(by: off), raw.count - off, 0)
                                if w <= 0 { break }
                                off += w
                            }
                        }
                    }
                    switch target {
                    case "/localapi/v0/status":
                        let json = #"{"BackendState":"Running","Self":{"ID":"self-1","HostName":"mac","UserID":7,"TailscaleIPs":["100.64.0.1"]}}"#
                        let hex = String(json.utf8.count, radix: 16)
                        sendRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n\(hex)\r\n\(json)\r\n0\r\n\r\n")
                    case "/localapi/v0/prefs":
                        let json = #"{"WantRunning":true,"CorpDNS":true,"RouteAll":false,"ExitNodeID":""}"#
                        sendRaw("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: \(json.utf8.count)\r\n\r\n\(json)")
                    case "/localapi/v0/files/?waitsec=0":
                        let body = #"{"PrivateKey":"secret-must-not-leak"}"#
                        sendRaw("HTTP/1.1 403 Forbidden\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
                    case "/localapi/v0/files/?waitsec=25":
                        // Hold open to exercise instant cancellation and bounded timeout.
                        Thread.sleep(forTimeInterval: 3.0)
                    case "/localapi/v0/watch-ipn-bus?mask=22":
                        let e1 = "{\"State\":6}\n"
                        let e2 = "{\"Prefs\":{\"WantRunning\":true}}\n"
                        sendRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
                        sendRaw("\(String(e1.utf8.count, radix: 16))\r\n\(e1)\r\n")
                        Thread.sleep(forTimeInterval: 0.05)
                        sendRaw("\(String(e2.utf8.count, radix: 16))\r\n\(e2)\r\n0\r\n\r\n")
                    default:
                        sendRaw("HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\n\r\nnot found")
                    }
                }
            }
        }
        defer {
            stopServer.set()
            _ = serverDone.wait(timeout: .now() + 2)
        }

        let client = TailscaleClient(configuration: RuntimeConfiguration(tailscalePath: "/usr/bin/false", socketPath: sockPath))
        let st = try client.status()
        expect(st.backendState == "Running" && st.selfNode?.id == "self-1",
               "native UnixHTTPClient decodes chunked /localapi/v0/status cleanly")
        let pr = try client.preferences()
        expect(pr.wantRunning == true && pr.corpDNS == true && pr.routeAll == false,
               "native UnixHTTPClient handles 100 Continue + Content-Length /localapi/v0/prefs")

        var saw403Redacted = false
        do { _ = try client.waitingFiles(waitSeconds: 0) }
        catch TailscaleClientError.httpStatus(let code, let msg) {
            saw403Redacted = (code == 403 && !msg.contains("secret-must-not-leak"))
        } catch {}
        expect(saw403Redacted, "native UnixHTTPClient redacts unexpected JSON bodies on HTTP 403")

        // Instant self-pipe cancellation must wake a blocked long-poll immediately.
        let cancelTok = CancellationToken()
        let cancelStart = ProcessInfo.processInfo.systemUptime
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.08) { cancelTok.cancel() }
        var gotCancelled = false
        do { _ = try client.waitingFiles(waitSeconds: 25, cancellation: cancelTok) }
        catch { gotCancelled = isCancellationError(error) }
        expect(gotCancelled && (ProcessInfo.processInfo.systemUptime - cancelStart) < 0.8,
               "self-pipe cancellation interrupts blocked UnixHTTPClient long-poll promptly")

        // Timeout check against hung endpoint.
        let toStart = ProcessInfo.processInfo.systemUptime
        var gotTimeout = false
        do {
            _ = try UnixHTTPClient.request(socketPath: sockPath, path: "/localapi/v0/files/?waitsec=25", timeout: 0.15)
        } catch { gotTimeout = isTimeoutError(error) }
        expect(gotTimeout && (ProcessInfo.processInfo.systemUptime - toStart) < 1.0,
               "native UnixHTTPClient enforces strict monotonic deadline timeout")

        // Peer UID check (when running as regular non-root user).
        if geteuid() != 0 {
            var gotUntrusted = false
            do {
                _ = try UnixHTTPClient.request(socketPath: sockPath, path: "/localapi/v0/status",
                                               timeout: 2, requireRootPeer: true)
            } catch TailscaleClientError.untrustedPeer { gotUntrusted = true }
            catch {}
            expect(gotUntrusted, "requireRootPeer rejects non-root Unix socket peer before sending HTTP")
        }

        // Streaming chunked NDJSON through TailscaleBusWatcher over native Unix socket.
        let busReceived = DispatchSemaphore(value: 0)
        let evLock = NSLock()
        var receivedStates: [Int] = []
        var sawPrefs = false
        let liveWatcher = TailscaleBusWatcher(client: client)
        liveWatcher.onEvent = { ev in
            evLock.lock()
            if let s = ev.state { receivedStates.append(s) }
            if ev.prefs?.wantRunning == true { sawPrefs = true; busReceived.signal() }
            evLock.unlock()
        }
        liveWatcher.start()
        let gotBus = busReceived.wait(timeout: .now() + 3) == .success
        liveWatcher.stop()
        evLock.lock()
        let busOK = gotBus && receivedStates.contains(6) && sawPrefs
        evLock.unlock()
        expect(busOK, "TailscaleBusWatcher streams chunked NDJSON natively over Unix socket")

    }
}
