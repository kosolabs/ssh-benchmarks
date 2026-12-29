import Citadel
import Crypto
import Foundation
import Logging
import NIOCore
import NIOSSH

struct Options {
  var identityFile = ""
  var port = 22
  var host = "localhost"
  var user = ProcessInfo.processInfo.userName
  var cipher = "default"
  var api = "pipelined"
  var inFlight = 16
  var readChunk = 102_400
  var writeChunk = 32_000
  var concurrency = 1
  var count = 1000
  var size = 4096
  var dir = "/tmp/citadel-bench-small"
  var positional: [String] = []

  init(_ args: ArraySlice<String>) {
    var args = args
    while let arg = args.popFirst() {
      switch arg {
      case "-i": identityFile = args.popFirst()!
      case "-p": port = Int(args.popFirst()!)!
      case "--host": host = args.popFirst()!
      case "-l": user = args.popFirst()!
      case "--cipher": cipher = args.popFirst()!
      case "--api": api = args.popFirst()!
      case "--in-flight": inFlight = Int(args.popFirst()!)!
      case "--read-chunk": readChunk = Int(args.popFirst()!)!
      case "--write-chunk": writeChunk = Int(args.popFirst()!)!
      case "--concurrency": concurrency = Int(args.popFirst()!)!
      case "--count": count = Int(args.popFirst()!)!
      case "--size": size = Int(args.popFirst()!)!
      case "--dir": dir = args.popFirst()!
      default: positional.append(arg)
      }
    }
  }

  func connect() async throws -> (SSHClient, SFTPClient) {
    let pem = try String(contentsOfFile: identityFile, encoding: .utf8)
    let key = try Curve25519.Signing.PrivateKey(sshEd25519: pem)
    let auth = SSHAuthenticationMethod.ed25519(username: user, privateKey: key)
    let ssh = try await SSHClient.connect(
      host: host, port: port, authenticationMethod: auth,
      hostKeyValidator: .acceptAnything(), reconnect: .never,
      algorithms: algorithms(auth: auth))
    let sftp = try await ssh.openSFTP(logger: Logger(label: "bench"))
    return (ssh, sftp)
  }

  func algorithms(auth: SSHAuthenticationMethod) -> SSHAlgorithms {
    var algorithms = SSHAlgorithms()
    let bundled = SSHClientConfiguration(
      userAuthDelegate: auth, serverAuthDelegate: SSHHostKeyValidator.acceptAnything()
    ).transportProtectionSchemes
    switch cipher {
    case "default":
      break
    case "aes128-ctr":
      algorithms.transportProtectionSchemes = .replace(with: [AES128CTR.self])
    default:
      let match = bundled.filter { $0.cipherName.hasPrefix(cipher) }
      precondition(!match.isEmpty, "unsupported cipher \(cipher); bundled: \(bundled.map { $0.cipherName })")
      algorithms.transportProtectionSchemes = .replace(with: match)
    }
    return algorithms
  }
}

struct UncheckedSendable<T>: @unchecked Sendable { let value: T }

func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
func seconds(since start: UInt64) -> Double { Double(now() - start) / 1e9 }

func report(_ label: String, bytes: Int, start: UInt64) {
  let elapsed = seconds(since: start)
  let mib = Double(bytes) / 1_048_576
  print(String(format: "%@: %.0f MiB in %.2fs = %.1f MiB/s", label, mib, elapsed, mib / elapsed))
}

func boundedConcurrently(
  _ jobs: [(Int, Int)], limit: Int, _ op: @escaping @Sendable (Int, Int) async throws -> Void
) async throws {
  try await withThrowingTaskGroup(of: Void.self) { group in
    var iterator = jobs.makeIterator()
    for _ in 0..<limit {
      guard let (offset, length) = iterator.next() else { break }
      group.addTask { try await op(offset, length) }
    }
    while try await group.next() != nil {
      if let (offset, length) = iterator.next() {
        group.addTask { try await op(offset, length) }
      }
    }
  }
}

func chunks(size: Int, chunk: Int) -> [(Int, Int)] {
  stride(from: 0, to: size, by: chunk).map { ($0, min(chunk, size - $0)) }
}

// MARK: - Large transfers

func upload(_ options: Options, sftp: SFTPClient) async throws {
  let src = options.positional[1]
  let data = try Data(contentsOf: URL(filePath: src), options: .alwaysMapped)
  let start = now()
  let file = try await sftp.openFile(filePath: options.positional[2], flags: [.write, .create, .truncate])
  switch options.api {
  case "naive":
    for (offset, length) in chunks(size: data.count, chunk: 102_400) {
      try await file.write(ByteBuffer(data: data[offset..<offset + length]), at: UInt64(offset))
    }
  default:
    let shared = UncheckedSendable(value: (file, data))
    try await boundedConcurrently(
      chunks(size: data.count, chunk: options.writeChunk), limit: options.inFlight
    ) { offset, length in
      let (file, data) = shared.value
      try await file.write(ByteBuffer(data: data[offset..<offset + length]), at: UInt64(offset))
    }
  }
  try await file.close()
  report("upload", bytes: data.count, start: start)
}

func download(_ options: Options, sftp: SFTPClient) async throws {
  let start = now()
  let file = try await sftp.openFile(filePath: options.positional[1], flags: .read)
  let size = Int(try await file.readAttributes().size!)
  let dst = options.positional[2]
  FileManager.default.createFile(atPath: dst, contents: nil)
  let fd = open(dst, O_WRONLY)
  defer { Darwin.close(fd) }

  @Sendable func readRange(_ file: SFTPFile, offset: Int, length: Int) async throws {
    var offset = offset
    var remaining = length
    while remaining > 0 {
      let buffer = try await file.read(from: UInt64(offset), length: UInt32(remaining))
      guard buffer.readableBytes > 0 else { throw SFTPError.invalidResponse }
      buffer.withUnsafeReadableBytes { bytes in
        _ = pwrite(fd, bytes.baseAddress, bytes.count, off_t(offset))
      }
      offset += buffer.readableBytes
      remaining -= buffer.readableBytes
    }
  }

  switch options.api {
  case "naive":
    for (offset, length) in chunks(size: size, chunk: options.readChunk) {
      try await readRange(file, offset: offset, length: length)
    }
  default:
    let shared = UncheckedSendable(value: file)
    try await boundedConcurrently(
      chunks(size: size, chunk: options.readChunk), limit: options.inFlight
    ) { offset, length in
      try await readRange(shared.value, offset: offset, length: length)
    }
  }
  try await file.close()
  report("download", bytes: size, start: start)
}

// MARK: - Small files

func smallFiles(_ options: Options, sftp: SFTPClient) async throws {
  let count = options.count
  let size = options.size
  let payload = ByteBuffer(bytes: (0..<size).map { UInt8($0 % 251) })
  let paths = (0..<count).map { String(format: "%@/f%05d", options.dir, $0) }
  let jobs = paths.indices.map { ($0, 0) }
  try? await sftp.createDirectory(atPath: options.dir)

  func phase(_ label: String, _ start: UInt64) {
    let elapsed = seconds(since: start)
    print(
      "small-files \(label.padding(toLength: 7, withPad: " ", startingAt: 0)) "
        + String(format: "%d ops in %.3fs = %.0f ops/s", count, elapsed, Double(count) / elapsed))
  }

  var start = now()
  try await boundedConcurrently(jobs, limit: options.concurrency) { index, _ in
    let file = try await sftp.openFile(filePath: paths[index], flags: [.write, .create, .truncate])
    try await file.write(payload)
    try await file.close()
  }
  phase("write", start)

  start = now()
  let entries = try await sftp.listDirectory(atPath: options.dir).reduce(0) { $0 + $1.components.count }
  print(String(format: "small-files list    %d entries in %.3fs", entries, seconds(since: start)))

  start = now()
  try await boundedConcurrently(jobs, limit: options.concurrency) { index, _ in
    _ = try await sftp.getAttributes(at: paths[index])
  }
  phase("stat", start)

  start = now()
  try await boundedConcurrently(jobs, limit: options.concurrency) { index, _ in
    let file = try await sftp.openFile(filePath: paths[index], flags: .read)
    let data = try await file.read(from: 0, length: UInt32(size))
    try await file.close()
    if data.readableBytes != size { throw SFTPError.invalidResponse }
  }
  phase("read", start)

  start = now()
  try await boundedConcurrently(jobs, limit: options.concurrency) { index, _ in
    try await sftp.remove(at: paths[index])
  }
  phase("delete", start)

  try await sftp.rmdir(at: options.dir)
}

// MARK: - Stalled server

func stall(_ options: Options, sftp: SFTPClient) async throws {
  let readyFile = options.positional[1]
  let goFile = options.positional[2]
  _ = try await sftp.getAttributes(at: "/")
  FileManager.default.createFile(atPath: readyFile, contents: nil)
  while !FileManager.default.fileExists(atPath: goFile) {
    try await Task.sleep(for: .milliseconds(50))
  }
  let start = now()
  Task.detached {
    try await Task.sleep(for: .seconds(180))
    print(String(format: "stall: still hung after %.1fs (gave up)", seconds(since: start)))
    exit(0)
  }
  do {
    _ = try await sftp.getAttributes(at: "/")
    print(String(format: "stall: stat unexpectedly succeeded after %.1fs", seconds(since: start)))
  } catch {
    print(String(format: "stall: stat failed after %.1fs: %@", seconds(since: start), "\(error)"))
  }
}

LoggingSystem.bootstrap { _ in SwiftLogNoOpLogHandler() }
let options = Options(CommandLine.arguments.dropFirst())
let (ssh, sftp) = try await options.connect()
switch options.positional.first {
case "upload": try await upload(options, sftp: sftp)
case "download": try await download(options, sftp: sftp)
case "small-files": try await smallFiles(options, sftp: sftp)
case "stall":
  try await stall(options, sftp: sftp)
  exit(0)
default:
  print("usage: CitadelBench -i key -p port [--cipher c] [--api naive|pipelined] (upload src dst | download src dst | small-files | stall ready go)")
}
try? await sftp.close()
try? await ssh.close()
