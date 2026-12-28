import Citadel
import Crypto
import Foundation

// Probe charset <name> encode|decode            translates stdin to stdout
// Probe address                                 reads one address per line from stdin and prints "user|host|port" or "none"
// Probe key <file> [passphrase]                 prints the public key line of a private key
// Probe signin                                 see SignInTest.swift
// Probe duration <seconds>                      prints the time as a user reads it
// Probe slow                                    what a user reads when the server is too slow, or refuses a terminal
// Probe why <host> <port>                      why this server can't be reached, as a user reads it
// Probe connect <port> <key file> <jump port or 0> <keep-alive seconds or 0>
//   Then one command per line on stdin: "start Local 127.0.0.1 8080 127.0.0.1 80" (address "-" = empty), "stop <n>",
//   "reopen <n>", "exec <command>", "get <remote> <local>", "put <local> <remote>", "names <folder>", "hostkey <port>" (through this
//   connection), "answers <seconds>", "end <line>" (see EndTest.swift), "quit". Every command is answered with one line. "closed" is printed when the connection ends.
setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments

if args[1] == "charset" {
    let input = Array(FileHandle.standardInput.readDataToEndOfFile())
    let charset = HostCharset(args[2])
    let output = args[3] == "encode" ? charset?.encode(input) : charset?.decode(input)
    FileHandle.standardOutput.write(Data(output ?? input))
    exit(0)
}

if args[1] == "address" {
    while let line = readLine() {
        if let a = HostAddress.parse(line), HostAddress.problem(host: a.host, port: a.port) == nil { print("\(a.user)|\(a.host)|\(a.port)") } else { print("none") }
    }
    exit(0)
}
if args[1] == "key" {
    do { print(try KeyTools.read(try String(contentsOfFile: args[2], encoding: .utf8), passphrase: args.count > 3 ? args[3] : nil).publicLine) }
    catch { print("error \(error.localizedDescription)") }
    exit(0)
}

if args[1] == "duration" { print(SessionEnd.duration(Double(args[2])!)); exit(0) }
if args[1] == "slow" { print(SSHError.friendly(CitadelError.channelCreationFailed)); print(SSHError.friendly(CitadelError.channelFailure)); exit(0) }
if args[1] == "why" {
    do { _ = try await HostKeyProbe.fetch(host: args[2], port: Int(args[3])!, through: nil); print("connected") } catch { print(SSHError.friendly(error)) }
    exit(0)
}
if args[1] == "signin" { await signInTest(); exit(0) }

func auth() throws -> SSHAuthenticationMethod {
    .ed25519(username: NSUserName(), privateKey: try .init(sshEd25519: try String(contentsOfFile: args[3], encoding: .utf8)))
}
let port = Int(args[2])!, jumpPort = Int(args[4])!, seconds = Int(args[5])!
let client: SSHClient
var jump: SSHClient?
if jumpPort > 0 {
    let first = try await SSHClient.connect(host: "127.0.0.1", port: jumpPort, authenticationMethod: try auth(), hostKeyValidator: .acceptAnything(), reconnect: .never)
    jump = first
    let method = try auth()
    client = try await first.jump(to: SSHClientSettings(host: "127.0.0.1", port: port, authenticationMethod: { method }, hostKeyValidator: .acceptAnything()))
} else {
    client = try await SSHClient.connect(host: "127.0.0.1", port: port, authenticationMethod: try auth(), hostKeyValidator: .acceptAnything(), reconnect: .never)
}
client.onDisconnect { print("closed") }
print("connected")
let keepAlive = Task.detached { [jump] in   // detached, because readLine() below blocks the main thread
    do { try await KeepAlive.on(client).run { .seconds(seconds) } } catch { if !Task.isCancelled { print("keep-alive failed: \(error)") }; return }
    // As TerminalSession does.
    Task { try? await client.close() }
    if let jump { try? await Task.sleep(for: .seconds(1)); try? await jump.close() }
}

var running: [RunningForward?] = []
while let line = readLine() {
    let w = line.split(separator: " ").map(String.init)
    do {
        switch w[0] {
        case "start":
            running.append(nil)
            var rule = PortForward()
            rule.kind = ForwardKind(rawValue: w[1])!
            rule.bindAddress = w[2] == "-" ? "" : w[2]
            rule.localPort = Int(w[3])!
            if w.count > 4 { rule.destination = w[4]; rule.destinationPort = Int(w[5])! }
            running[running.count - 1] = try await RunningForward.start(rule, over: client)
            print("ok \(running.count - 1)")
        case "stop": await running[Int(w[1])!]?.stop(); print("ok")
        case "reopen": try await running[Int(w[1])!]?.reopen(); print("ok")
        case "get", "put", "names":
            let sftp = try await client.openSFTP()
            do {
                if w[0] == "get" { try await SFTPTransfer.download(sftp, w[1], to: URL(fileURLWithPath: w[2])); print("ok") }
                else if w[0] == "put" { try await SFTPTransfer.upload(sftp, URL(fileURLWithPath: w[1]), to: w[2], isNew: true); print("ok") }
                else { print("ok \(try await sftp.listDirectory(atPath: w[1]).flatMap(\.components).map(\.filename).filter(SFTPTransfer.isPlain).sorted().joined(separator: ","))") }
            } catch { print("error \(SFTPTransfer.reason(error))") }
            try? await sftp.close()
        case "answers":
            let k = try await KeepAlive.on(client)
            let first = await k.answers(within: .seconds(1))   // not asked yet, so it can't say no
            let asking = Task { try await k.run { .seconds(60) } }
            try await Task.sleep(for: .milliseconds(500))
            if w[2] == "wait" { print("asked"); _ = readLine() }
            let began = Date(), yes = await k.answers(within: .seconds(Int64(w[1])!))
            asking.cancel()
            print("ok \(first) \(yes) \(Int(Date().timeIntervalSince(began).rounded()))")
        case "end":
            await endTest(client, keepAlive: seconds, type: w.dropFirst().joined(separator: " "))
            exit(0)
        case "hostkey": print("ok \(try await HostKeyProbe.fetch(host: "127.0.0.1", port: Int(w[1])!, through: client).1)")
        case "exec": // The test server's debug lines arrive as error output, so only the last line counts.
            let out = String(buffer: try await client.executeCommand(w.dropFirst().joined(separator: " "), mergeStreams: true))
            print("ok \(out.split(whereSeparator: \.isNewline).last ?? "")")
        default:
            keepAlive.cancel()
            for f in running { await f?.stop() }
            try? await client.close()
            exit(0)
        }
    } catch { print("error \(error.localizedDescription)") }
}
