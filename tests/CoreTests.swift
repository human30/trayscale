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
        expect(status.peer?["p"]?.taildropUnavailableReason == nil,
               "offline peers remain eligible for a real reachability attempt")
        let unsupported = try JSONDecoder().decode(PeerInfo.self, from: Data(#"{"HostName":"x","TaildropTarget":7}"#.utf8))
        expect(unsupported.taildropUnavailableReason != nil, "unsupported target is unavailable")
        let older = try JSONDecoder().decode(PeerInfo.self, from: Data(#"{"HostName":"x"}"#.utf8))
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

        print("\n\(failures == 0 ? "All core checks passed." : "\(failures) checks failed.")")
        exit(failures == 0 ? 0 : 1)
    }
}
