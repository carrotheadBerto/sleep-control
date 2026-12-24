import Darwin
import Foundation

private let socketPath = "/var/run/local.sleepcontrol.sock"
private let snapshotDirectory = "/var/db/local.sleepcontrol"
private let maximumTimer = 65_535

private struct PowerState: Equatable {
    let batteryDisplay: Int
    let acDisplay: Int
    let sleepDisabled: Int

    func isValid() -> Bool {
        (0...maximumTimer).contains(batteryDisplay) &&
        (0...maximumTimer).contains(acDisplay) &&
        (0...1).contains(sleepDisabled)
    }
}

private struct Snapshot: Codable, Equatable {
    let version: Int
    let batteryDisplay: Int
    let acDisplay: Int
    let priorSleepDisabled: Int

    init(state: PowerState) {
        version = 1
        batteryDisplay = state.batteryDisplay
        acDisplay = state.acDisplay
        priorSleepDisabled = state.sleepDisabled
    }

    var isValid: Bool {
        version == 1 && (0...maximumTimer).contains(batteryDisplay) &&
        (0...maximumTimer).contains(acDisplay) && (0...1).contains(priorSleepDisabled)
    }
}

private enum SnapshotState {
    case missing
    case saved(Snapshot)
    case invalid
}

private final class SnapshotStore {
    let directory: String
    let ownerUID: uid_t

    init(directory: String, ownerUID: uid_t) {
        self.directory = directory
        self.ownerUID = ownerUID
    }

    private var file: String { directory + "/display-sleep.json" }

    private func inspect(_ path: String, _ info: inout stat) -> (result: Int32, error: Int32) {
        path.withCString { cPath in
            let result = lstat(cPath, &info)
            return (result, result == 0 ? 0 : errno)
        }
    }

    private func validDirectory() -> Bool {
        var info = stat()
        var parent = stat()
        let parentPath = (directory as NSString).deletingLastPathComponent
        return lstat(parentPath, &parent) == 0 &&
            (parent.st_mode & S_IFMT) == S_IFDIR && parent.st_uid == ownerUID &&
            (parent.st_mode & 0o022) == 0 &&
            lstat(directory, &info) == 0 &&
            (info.st_mode & S_IFMT) == S_IFDIR &&
            info.st_uid == ownerUID && (info.st_mode & 0o777) == 0o700
    }

    private func validFile() -> Bool {
        var info = stat()
        return lstat(file, &info) == 0 &&
            (info.st_mode & S_IFMT) == S_IFREG &&
            info.st_uid == ownerUID && (info.st_mode & 0o777) == 0o600 &&
            info.st_size > 0 && info.st_size <= 4096
    }

    func load() -> SnapshotState {
        var directoryInfo = stat()
        let directoryCheck = inspect(directory, &directoryInfo)
        if directoryCheck.result != 0 {
            return directoryCheck.error == ENOENT ? .missing : .invalid
        }
        guard validDirectory() else { return .invalid }
        var fileInfo = stat()
        let fileCheck = inspect(file, &fileInfo)
        if fileCheck.result != 0 {
            return fileCheck.error == ENOENT ? .missing : .invalid
        }
        guard validFile(),
              let data = try? Data(contentsOf: URL(fileURLWithPath: file)),
              data.count <= 4096,
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.isValid else { return .invalid }
        return .saved(snapshot)
    }

    func save(_ snapshot: Snapshot) -> Bool {
        guard snapshot.isValid else { return false }
        var parent = stat()
        let parentPath = (directory as NSString).deletingLastPathComponent
        guard lstat(parentPath, &parent) == 0,
              (parent.st_mode & S_IFMT) == S_IFDIR,
              parent.st_uid == ownerUID, (parent.st_mode & 0o022) == 0 else { return false }
        if !validDirectory() {
            var existing = stat()
            let check = inspect(directory, &existing)
            guard check.result != 0, check.error == ENOENT else { return false }
            do {
                try FileManager.default.createDirectory(
                    atPath: directory,
                    withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch { return false }
        }
        guard validDirectory() else { return false }
        if case .missing = load() {} else { return false }
        guard let data = try? JSONEncoder().encode(snapshot), data.count <= 4096 else { return false }
        do {
            try data.write(to: URL(fileURLWithPath: file), options: .atomic)
            _ = chmod(file, 0o600)
            guard validFile() else { return false }
            let fd = open(file, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else { return false }
            let fileSynced = fsync(fd) == 0
            close(fd)
            let dirFD = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard dirFD >= 0 else { return false }
            let directorySynced = fsync(dirFD) == 0
            close(dirFD)
            return fileSynced && directorySynced
        } catch { return false }
    }

    func delete() -> Bool {
        guard validDirectory(), validFile() else { return false }
        return unlink(file) == 0
    }
}

private protocol PowerRunning {
    func run(_ arguments: [String]) -> (status: Int32, output: String)
}

private func runChild(_ executable: String, _ arguments: [String]) -> (status: Int32, output: String) {
    autoreleasepool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        defer {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            try pipe.fileHandleForWriting.close()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch { return (-1, "") }
    }
}

private struct LivePowerRunner: PowerRunning {
    func run(_ arguments: [String]) -> (status: Int32, output: String) {
        runChild("/usr/bin/pmset", arguments)
    }
}

private final class PowerController {
    let runner: PowerRunning
    let store: SnapshotStore

    init(runner: PowerRunning, store: SnapshotStore) {
        self.runner = runner
        self.store = store
    }

    private func disabled() -> Int? {
        let result = runner.run(["-g"])
        guard result.status == 0 else { return nil }
        var values: [Int] = []
        for line in result.output.split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            if fields.first == "SleepDisabled" {
                guard fields.count == 2, let value = Int(fields[1]), (0...1).contains(value) else { return nil }
                values.append(value)
            }
        }
        guard values.count == 1 else { return nil }
        return values[0]
    }

    private func displays() -> (battery: Int, ac: Int)? {
        let result = runner.run(["-g", "custom"])
        guard result.status == 0 else { return nil }
        var section = ""
        var values: [String: Int] = [:]
        for rawLine in result.output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "Battery Power:" || line == "AC Power:" {
                section = line
                continue
            }
            if line.hasSuffix(":") {
                section = ""
                continue
            }
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.first == "displaysleep" {
                if section != "Battery Power:" && section != "AC Power:" { continue }
                guard fields.count == 2, values[section] == nil,
                      let value = Int(fields[1]), (0...maximumTimer).contains(value) else { return nil }
                values[section] = value
            }
        }
        guard let battery = values["Battery Power:"], let ac = values["AC Power:"] else { return nil }
        return (battery, ac)
    }

    private func current() -> PowerState? {
        guard let timers = displays(), let disabled = disabled() else { return nil }
        return PowerState(batteryDisplay: timers.battery, acDisplay: timers.ac, sleepDisabled: disabled)
    }

    private func runSet(_ arguments: [String]) -> Bool {
        runner.run(arguments).status == 0
    }

    private func set(_ state: PowerState) -> Bool {
        guard state.isValid(),
              runSet(["-b", "displaysleep", String(state.batteryDisplay)]),
              runSet(["-c", "displaysleep", String(state.acDisplay)]),
              runSet(["-a", "disablesleep", String(state.sleepDisabled)]) else { return false }
        return current() == state
    }

    private func restore(_ state: PowerState) -> Bool {
        guard state.isValid() else { return false }
        _ = runSet(["-b", "displaysleep", String(state.batteryDisplay)])
        _ = runSet(["-c", "displaysleep", String(state.acDisplay)])
        _ = runSet(["-a", "disablesleep", String(state.sleepDisabled)])
        return current() == state
    }

    func status() -> String {
        guard let flag = disabled() else { return "ERR:POWER\n" }
        switch store.load() {
        case .invalid: return "ERR:BACKUP\n"
        case .missing: return flag == 1 ? "STATE:ON:0\n" : "STATE:OFF:0\n"
        case .saved: return flag == 1 ? "STATE:ON:1\n" : "STATE:RESTORE:1\n"
        }
    }

    func on() -> Bool {
        guard let before = current() else { return false }
        let existing = store.load()
        var created = false
        switch existing {
        case .invalid: return false
        case .missing:
            guard store.save(Snapshot(state: before)) else { return false }
            created = true
        case .saved: break
        }
        let desired = PowerState(batteryDisplay: 0, acDisplay: 0, sleepDisabled: 1)
        if set(desired) { return true }
        let rolledBack = restore(before)
        if created && rolledBack { _ = store.delete() }
        return false
    }

    func off() -> Bool {
        switch store.load() {
        case .invalid: return false
        case .missing:
            let before = disabled()
            guard runSet(["-a", "disablesleep", "0"]) else { return false }
            if disabled() == 0 { return true }
            if let before { _ = runSet(["-a", "disablesleep", String(before)]) }
            return false
        case .saved(let snapshot):
            guard let before = current() else { return false }
            let desired = PowerState(batteryDisplay: snapshot.batteryDisplay, acDisplay: snapshot.acDisplay, sleepDisabled: 0)
            if set(desired) { return store.delete() }
            _ = restore(before)
            return false
        }
    }
}

private enum Request: Equatable {
    case hello2
    case status2
    case on
    case off

    init?(bytes: [UInt8]) {
        switch bytes {
        case Array("HELLO2\n".utf8): self = .hello2
        case Array("STATUS2\n".utf8): self = .status2
        case Array("ON\n".utf8): self = .on
        case Array("OFF\n".utf8): self = .off
        default: return nil
        }
    }
}

private func send(_ response: String, to descriptor: Int32) {
    let bytes = Array(response.utf8)
    _ = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress, bytes.count) }
}

private func handle(_ descriptor: Int32, authorizedUID: uid_t, controller: PowerController, timeout: timeval = timeval(tv_sec: 3, tv_usec: 0)) {
    defer { close(descriptor) }
    var noSignal: Int32 = 1
    _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    var peerUID: uid_t = 0
    var peerGID: gid_t = 0
    guard getpeereid(descriptor, &peerUID, &peerGID) == 0,
          peerUID == authorizedUID || peerUID == 0 else {
        send("ERR\n", to: descriptor)
        return
    }

    var receiveTimeout = timeout
    _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, socklen_t(MemoryLayout<timeval>.size))
    var input = [UInt8](repeating: 0, count: 16)
    var count = 0
    let capacity = input.count
    while count < capacity {
        let received = input.withUnsafeMutableBytes { bytes in
            read(descriptor, bytes.baseAddress!.advanced(by: count), capacity - count)
        }
        if received == 0 { break }
        if received < 0 {
            send("ERR\n", to: descriptor)
            return
        }
        count += received
    }
    guard let request = Request(bytes: Array(input.prefix(count))) else {
        send("ERR\n", to: descriptor)
        return
    }
    switch request {
    case .hello2: send("V2\n", to: descriptor)
    case .status2: send(controller.status(), to: descriptor)
    case .on: send(controller.on() ? "OK\n" : "ERR\n", to: descriptor)
    case .off: send(controller.off() ? "OK\n" : "ERR\n", to: descriptor)
    }
}

private func openListener(path: String, authorizedUID: uid_t, production: Bool) -> Int32 {
    if production && (geteuid() != 0 || path != socketPath || authorizedUID == 0) { return -1 }
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return -1 }
    _ = umask(0o077)

    var existing = stat()
    if lstat(path, &existing) == 0 {
        guard (existing.st_mode & S_IFMT) == S_IFSOCK,
              existing.st_uid == authorizedUID || (production && existing.st_uid == 0),
              unlink(path) == 0 else { close(descriptor); return -1 }
    }

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8CString)
    guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { close(descriptor); return -1 }
    withUnsafeMutableBytes(of: &address.sun_path) { destination in
        destination.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) })
    }
    let bound = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard bound == 0 else { close(descriptor); return -1 }
    guard (!production || chown(path, authorizedUID, gid_t.max) == 0),
          chmod(path, 0o600) == 0,
          listen(descriptor, 8) == 0 else {
        unlink(path)
        close(descriptor)
        return -1
    }
    return descriptor
}

private func serve(authorizedUID: uid_t) -> Int32 {
    guard geteuid() == 0, authorizedUID > 0 else { return 1 }
    let controller = PowerController(runner: LivePowerRunner(), store: SnapshotStore(directory: snapshotDirectory, ownerUID: 0))
    let descriptor = openListener(path: socketPath, authorizedUID: authorizedUID, production: true)
    guard descriptor >= 0 else { return 1 }
    defer { close(descriptor) }
    while true {
        let client = accept(descriptor, nil, nil)
        if client >= 0 { handle(client, authorizedUID: authorizedUID, controller: controller) }
    }
}

private final class MockPowerRunner: PowerRunning {
    var state: PowerState
    var missingAC = false
    var failingWrite: String?
    var writes: [String] = []

    init(_ state: PowerState) { self.state = state }

    func run(_ arguments: [String]) -> (status: Int32, output: String) {
        if arguments == ["-g"] { return (0, "SleepDisabled \(state.sleepDisabled)\n") }
        if arguments == ["-g", "custom"] {
            let ac = missingAC ? "" : "AC Power:\n displaysleep \(state.acDisplay)\n"
            return (0, "Battery Power:\n displaysleep \(state.batteryDisplay)\nUPS Power:\n displaysleep 99\n" + ac)
        }
        let key = arguments.joined(separator: " ")
        writes.append(key)
        if failingWrite == key { failingWrite = nil; return (1, "") }
        guard arguments.count == 3, let value = Int(arguments[2]) else { return (1, "") }
        switch Array(arguments.prefix(2)) {
        case ["-b", "displaysleep"]:
            state = PowerState(batteryDisplay: value, acDisplay: state.acDisplay, sleepDisabled: state.sleepDisabled)
        case ["-c", "displaysleep"]:
            state = PowerState(batteryDisplay: state.batteryDisplay, acDisplay: value, sleepDisabled: state.sleepDisabled)
        case ["-a", "disablesleep"]:
            state = PowerState(batteryDisplay: state.batteryDisplay, acDisplay: state.acDisplay, sleepDisabled: value)
        default: return (1, "")
        }
        return (0, "")
    }
}

private func testExchange(listener: Int32, path: String, controller: PowerController, chunks: [String], pauseAfterFirst: Bool = false) -> String? {
    let finished = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        let client = accept(listener, nil, nil)
        if client >= 0 {
            handle(client, authorizedUID: getuid(), controller: controller, timeout: timeval(tv_sec: 0, tv_usec: 200_000))
        }
        finished.signal()
    }
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    var noSignal: Int32 = 1
    _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8CString)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) }) }
    let connected = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { return nil }
    for (index, chunk) in chunks.enumerated() {
        let bytes = Array(chunk.utf8)
        _ = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress, bytes.count) }
        if index == 0 && pauseAfterFirst { usleep(300_000) }
    }
    if !pauseAfterFirst { _ = shutdown(descriptor, SHUT_WR) }
    var buffer = [UInt8](repeating: 0, count: 32)
    let capacity = buffer.count
    let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, capacity) }
    guard finished.wait(timeout: .now() + 2) == .success, count > 0 else { return nil }
    return String(bytes: buffer.prefix(count), encoding: .utf8)
}

private func runTests() -> Bool {
    guard geteuid() != 0 else { print("self-test must run without root privileges"); return false }
    let fdBefore = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
    guard fdBefore >= 0 else { print("FD census unavailable"); return false }
    for _ in 0..<1_500 {
        let result = runChild("/usr/bin/true", [])
        guard result.status == 0 else { print("read-only child process test failed"); return false }
    }
    let fdAfter = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
    guard fdAfter >= 0, fdAfter <= fdBefore + 4 else {
        print("child process FD leak: before=\(fdBefore), after=\(fdAfter)")
        return false
    }
    let accepted: [[UInt8]] = [Array("HELLO2\n".utf8), Array("STATUS2\n".utf8), Array("ON\n".utf8), Array("OFF\n".utf8)]
    let rejected: [[UInt8]] = [[], Array("PING\n".utf8), Array("ON".utf8), Array("on\n".utf8), Array("ON\nOFF\n".utf8), Array("RUN pmset\n".utf8), Array("ON\r\n".utf8)]
    guard accepted.allSatisfy({ Request(bytes: $0) != nil }),
          rejected.allSatisfy({ Request(bytes: $0) == nil }) else {
        print("helper parser test failed")
        return false
    }

    let directory = URL(fileURLWithPath: "/tmp/sc-\(UUID().uuidString)")
    do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
    catch { print("temporary test directory failed: \(error)"); return false }
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("socket").path
    let backupDirectory = directory.appendingPathComponent("snapshot").path
    let uid = getuid()
    let original = PowerState(batteryDisplay: 7, acDisplay: 18, sleepDisabled: 0)
    let mock = MockPowerRunner(original)
    let store = SnapshotStore(directory: backupDirectory, ownerUID: uid)
    let controller = PowerController(runner: mock, store: store)
    do {
        try FileManager.default.createDirectory(atPath: backupDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    } catch { print("snapshot test directory failed: \(error)"); return false }
    var missingRepeatedly = true
    for _ in 0..<100 {
        if case .missing = store.load() {} else { missingRepeatedly = false }
    }
    mock.state = PowerState(batteryDisplay: 7, acDisplay: 18, sleepDisabled: 1)
    missingRepeatedly = missingRepeatedly && controller.status() == "STATE:ON:0\n"
    mock.state = original
    let invalidPath = backupDirectory + "/display-sleep.json"
    let madeInvalid = FileManager.default.createFile(atPath: invalidPath, contents: Data("invalid".utf8))
    _ = chmod(invalidPath, 0o600)
    let invalidSnapshot: Bool
    if case .invalid = store.load() { invalidSnapshot = controller.status() == "ERR:BACKUP\n" } else { invalidSnapshot = false }
    guard unlink(invalidPath) == 0 else { print("invalid snapshot test cleanup failed"); return false }
    var listener = openListener(path: path, authorizedUID: uid, production: false)
    guard listener >= 0 else { print("test listener failed: \(errno)"); return false }
    // A restart must safely replace the expected stale socket.
    close(listener)
    listener = openListener(path: path, authorizedUID: uid, production: false)
    guard listener >= 0 else { print("test listener restart failed: \(errno)"); return false }
    let normal = testExchange(listener: listener, path: path, controller: controller, chunks: ["HEL", "LO2\n"]) == "V2\n"
    let initial = testExchange(listener: listener, path: path, controller: controller, chunks: ["STATUS2\n"]) == "STATE:OFF:0\n"
    let on = testExchange(listener: listener, path: path, controller: controller, chunks: ["ON\n"]) == "OK\n" && mock.state == PowerState(batteryDisplay: 0, acDisplay: 0, sleepDisabled: 1)
    let active = testExchange(listener: listener, path: path, controller: controller, chunks: ["STATUS2\n"]) == "STATE:ON:1\n"
    let restarted = PowerController(runner: mock, store: store)
    let repeated = restarted.on() && mock.state == PowerState(batteryDisplay: 0, acDisplay: 0, sleepDisabled: 1)
    let savedOriginal: Bool
    if case .saved(let snapshot) = store.load() { savedOriginal = snapshot.batteryDisplay == 7 && snapshot.acDisplay == 18 }
    else { savedOriginal = false }
    let off = testExchange(listener: listener, path: path, controller: restarted, chunks: ["OFF\n"]) == "OK\n" && mock.state == original
    let removed: Bool
    if case .missing = store.load() { removed = true } else { removed = false }
    let invalid = testExchange(listener: listener, path: path, controller: controller, chunks: ["ON\nOFF\n"]) == "ERR\n"
    let disconnected = testExchange(listener: listener, path: path, controller: controller, chunks: ["ON"]) == "ERR\n"
    let timedOut = testExchange(listener: listener, path: path, controller: controller, chunks: ["ON"], pauseAfterFirst: true) == "ERR\n"
    close(listener)
    unlink(path)
    let target = directory.appendingPathComponent("target").path
    FileManager.default.createFile(atPath: target, contents: Data("safe".utf8))
    let linked = symlink(target, path) == 0
    let rejectsLink = linked && openListener(path: path, authorizedUID: uid, production: false) == -1
    let targetSafe = (try? String(contentsOfFile: target, encoding: .utf8)) == "safe"
    mock.missingAC = true
    let writesBeforeMissing = mock.writes.count
    let missingRefused = !controller.on() && mock.writes.count == writesBeforeMissing
    mock.missingAC = false
    mock.failingWrite = "-c displaysleep 0"
    let rollback = !controller.on() && mock.state == original
    let rollbackRemoved: Bool
    if case .missing = store.load() { rollbackRemoved = true } else { rollbackRemoved = false }
    let activatedAgain = controller.on()
    mock.state = PowerState(batteryDisplay: 3, acDisplay: 4, sleepDisabled: 1)
    mock.failingWrite = "-c displaysleep 0"
    let repeatedRollback = !controller.on() && mock.state == PowerState(batteryDisplay: 3, acDisplay: 4, sleepDisabled: 1)
    let retained: Bool
    if case .saved(let snapshot) = store.load() { retained = snapshot.batteryDisplay == 7 && snapshot.acDisplay == 18 }
    else { retained = false }
    mock.failingWrite = "-c displaysleep 18"
    let offRollback = !controller.off() && mock.state == PowerState(batteryDisplay: 3, acDisplay: 4, sleepDisabled: 1)
    mock.state = PowerState(batteryDisplay: 3, acDisplay: 4, sleepDisabled: 0)
    let recoveryStatus = controller.status() == "STATE:RESTORE:1\n"
    let recovered = controller.off() && mock.state == original
    let noBackupOff = controller.off() && mock.state == original
    let passed = missingRepeatedly && madeInvalid && invalidSnapshot && normal && initial && on && active && repeated && savedOriginal && off && removed && invalid && disconnected && timedOut && rejectsLink && targetSafe && missingRefused && rollback && rollbackRemoved && activatedAgain && repeatedRollback && retained && offRollback && recoveryStatus && recovered && noBackupOff
    print(passed ? "helper transaction, recovery, missing-backup, parser and socket tests passed; FD before=\(fdBefore), after=\(fdAfter), child runs=1500" : "helper test failed: \([missingRepeatedly, madeInvalid, invalidSnapshot, normal, initial, on, active, repeated, savedOriginal, off, removed, invalid, disconnected, timedOut, rejectsLink, targetSafe, missingRefused, rollback, rollbackRemoved, activatedAgain, repeatedRollback, retained, offRollback, recoveryStatus, recovered, noBackupOff]); writes=\(mock.writes), state=\(mock.state), backup=\(store.load())")
    return passed
}

if CommandLine.arguments == [CommandLine.arguments[0], "--self-test"] {
    exit(runTests() ? 0 : 1)
}
guard CommandLine.arguments.count == 3,
      CommandLine.arguments[1] == "--serve",
      let uid = UInt32(CommandLine.arguments[2]), uid > 0 else { exit(1) }
exit(serve(authorizedUID: uid))
