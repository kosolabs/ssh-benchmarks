import Foundation
import SwiftLibSSH

struct Options {
  var identityFile = ""
  var port: UInt16 = 22
  var host = "localhost"
  var user = ProcessInfo.processInfo.userName
  var timeout: UInt = 60
  var concurrency = 1
  var count = 1000
  var size = 4096
  var dir = "/tmp/libssh-bench-small"
  var positional: [String] = []

  init(_ args: ArraySlice<String>) {
    var args = args
    while let arg = args.popFirst() {
      switch arg {
      case "-i": identityFile = args.popFirst()!
      case "-p": port = UInt16(args.popFirst()!)!
      case "--host": host = args.popFirst()!
      case "-l": user = args.popFirst()!
      case "--timeout": timeout = UInt(args.popFirst()!)!
      case "--concurrency": concurrency = Int(args.popFirst()!)!
      case "--count": count = Int(args.popFirst()!)!
      case "--size": size = Int(args.popFirst()!)!
      case "--dir": dir = args.popFirst()!
      default: positional.append(arg)
      }
    }
  }

  func connect() async throws -> (SSHClient, SFTPClient) {
    let ssh = try await SSHClient.connect(
      host: host, port: port, timeout: timeout, user: user,
      auth: .privateKey(contentsOf: URL(fileURLWithPath: identityFile)))
    return (ssh, try await ssh.sftp())
  }
}

func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
func seconds(since start: UInt64) -> Double { Double(now() - start) / 1e9 }

func report(_ label: String, bytes: UInt64, start: UInt64) {
  let elapsed = seconds(since: start)
  let mib = Double(bytes) / 1_048_576
  print(String(format: "%@: %.0f MiB in %.2fs = %.1f MiB/s", label, mib, elapsed, mib / elapsed))
}

func forEach(
  _ paths: [String], concurrency: Int, _ op: @escaping @Sendable (String) async throws -> Void
) async throws {
  try await withThrowingTaskGroup(of: Void.self) { group in
    var iterator = paths.makeIterator()
    for _ in 0..<concurrency {
      guard let path = iterator.next() else { break }
      group.addTask { try await op(path) }
    }
    while try await group.next() != nil {
      if let path = iterator.next() {
        group.addTask { try await op(path) }
      }
    }
  }
}

func smallFiles(_ options: Options, sftp: SFTPClient) async throws {
  let count = options.count
  let size = options.size
  let payload = Data((0..<size).map { UInt8($0 % 251) })
  let paths = (0..<count).map { String(format: "%@/f%05d", options.dir, $0) }
  try? await sftp.createDirectory(at: options.dir)

  func phase(_ label: String, _ start: UInt64) {
    let elapsed = seconds(since: start)
    print(
      "small-files \(label.padding(toLength: 7, withPad: " ", startingAt: 0)) "
        + String(format: "%d ops in %.3fs = %.0f ops/s", count, elapsed, Double(count) / elapsed))
  }

  var start = now()
  try await forEach(paths, concurrency: options.concurrency) { path in
    try await sftp.withSftpFile(at: path, accessType: .writeOnly) { file in
      try await file.write(data: payload)
    }
  }
  phase("write", start)

  start = now()
  let entries = try await sftp.withDirectory(at: options.dir) { dir in
    var entries = 0
    for try await _ in dir { entries += 1 }
    return entries
  }
  print(String(format: "small-files list    %d entries in %.3fs", entries, seconds(since: start)))

  start = now()
  try await forEach(paths, concurrency: options.concurrency) { path in
    _ = try await sftp.attributes(at: path)
  }
  phase("stat", start)

  start = now()
  try await forEach(paths, concurrency: options.concurrency) { path in
    let data = try await sftp.withSftpFile(at: path, accessType: .readOnly) { file in
      try await file.read(length: UInt64(size))
    }
    if data.count != size { throw SSHError.invalidState(message: "short read on \(path)") }
  }
  phase("read", start)

  start = now()
  try await forEach(paths, concurrency: options.concurrency) { path in
    try await sftp.removeFile(at: path)
  }
  phase("delete", start)

  try await sftp.removeDirectory(at: options.dir)
}

func stall(_ options: Options, sftp: SFTPClient) async throws {
  let readyFile = options.positional[1]
  let goFile = options.positional[2]
  _ = try await sftp.attributes(at: "/")
  FileManager.default.createFile(atPath: readyFile, contents: nil)
  while !FileManager.default.fileExists(atPath: goFile) {
    try await Task.sleep(for: .milliseconds(50))
  }
  let start = now()
  do {
    _ = try await sftp.attributes(at: "/")
    print(String(format: "stall: stat unexpectedly succeeded after %.1fs", seconds(since: start)))
  } catch {
    print(String(format: "stall: stat failed after %.1fs: %@", seconds(since: start), "\(error)"))
  }
}

let options = Options(CommandLine.arguments.dropFirst())
let (ssh, sftp) = try await options.connect()
switch options.positional.first {
case "upload":
  let src = options.positional[1]
  let size = try FileManager.default.attributesOfItem(atPath: src)[.size] as! UInt64
  let start = now()
  try await sftp.upload(from: URL(filePath: src), to: options.positional[2])
  report("upload", bytes: size, start: start)
case "download":
  let src = options.positional[1]
  let size = try await sftp.attributes(at: src).size ?? 0
  let start = now()
  try await sftp.download(from: src, to: URL(filePath: options.positional[2]))
  report("download", bytes: size, start: start)
case "small-files":
  try await smallFiles(options, sftp: sftp)
case "stall":
  try await stall(options, sftp: sftp)
default:
  print("usage: LibSSHBench -i key -p port (upload src dst | download src dst | small-files | stall ready go)")
}
await sftp.close()
await ssh.close()
