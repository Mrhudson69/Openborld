import AppKit
import CryptoKit
import Foundation
import Observation
import OpenborldCore

/// Owns the NFS volumes that present saved SFTP connections to Finder.
@MainActor
@Observable
final class SFTPFinderMounts {
    static let shared = SFTPFinderMounts()

    enum State: Equatable {
        case mounting
        case mounted(URL)
        case ejecting
    }

    private struct Mount {
        let process: Process
        let volume: URL
        let allowsWrites: Bool
    }

    private struct WriteStatus: Decodable {
        struct DiskCache: Decodable {
            let erroredFiles: Int
            let outOfSpace: Bool
            let uploadsInProgress: Int
            let uploadsQueued: Int
        }

        let diskCache: DiskCache
    }

    private(set) var states: [UUID: State] = [:]
    @ObservationIgnored private var mounts: [UUID: Mount] = [:]
    @ObservationIgnored private var installingHelper: Task<URL, Error>?
    @ObservationIgnored private var unmountObserver: NSObjectProtocol?

    private init() {
        unmountObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            Task { @MainActor in self?.didUnmount(volume) }
        }
    }

    func mount(_ connection: Connection, secrets: ConnectionSecrets, allowsWrites: Bool) async throws -> URL {
        guard states[connection.id] == nil else {
            throw StorageError.conflict("This SFTP connection already has a Finder mount in progress.")
        }
        states[connection.id] = .mounting
        do {
            let endpoint = try await SFTPProvider(connection: connection, secrets: secrets).verifiedEndpoint()
            let helper = try await mountHelper()
            let config = try await Self.remoteConfig(connection: connection, endpoint: endpoint,
                                                     secrets: secrets, helper: helper)
            try Task.checkCancellation()

            let cache = allowsWrites ? try Self.writeCache(connection.id, endpoint: endpoint) : nil
            let mount = try Self.makeMount(name: connection.name, root: endpoint.root, config: config,
                                           helper: helper, writeCache: cache)
            mounts[connection.id] = mount
            let volume = mount.volume
            mount.process.terminationHandler = { [weak self] _ in
                Task { @MainActor in await self?.processExited(connection.id, volume: volume) }
            }
            try mount.process.run()

            let deadline = ContinuousClock.now + .seconds(20)
            while mount.process.isRunning && !Self.isMounted(mount.volume) {
                guard ContinuousClock.now < deadline else {
                    throw StorageError.network("Finder didn’t mount the SFTP volume in time.")
                }
                try await Task.sleep(for: .milliseconds(150))
            }
            guard mount.process.isRunning else {
                throw StorageError.provider("The SFTP mount helper couldn’t start the Finder volume.")
            }
            if allowsWrites {
                _ = try await Self.writeStatus(mount)
            }
            states[connection.id] = .mounted(mount.volume)
            return mount.volume
        } catch {
            if let mount = mounts.removeValue(forKey: connection.id) {
                if mount.process.isRunning { mount.process.terminate() }
                Self.cleanUp(mount.volume)
            }
            states[connection.id] = nil
            throw error
        }
    }

    func eject(_ id: UUID) async throws {
        guard case .mounted = states[id], let mount = mounts[id] else { return }
        states[id] = .ejecting
        do {
            if Self.isMounted(mount.volume) {
                if mount.allowsWrites && mount.process.isRunning {
                    try await Self.waitForUploads(mount)
                }
                try await Self.command(URL(fileURLWithPath: "/sbin/umount"), [mount.volume.path],
                                       failure: "Finder couldn’t eject the volume. Close any open files and try again.")
            }
        } catch {
            if Self.isMounted(mount.volume) {
                states[id] = .mounted(mount.volume)
                throw error
            }
        }
        if mount.process.isRunning { mount.process.terminate() }
        let deadline = ContinuousClock.now + .seconds(2)
        while mount.process.isRunning && !Task.isCancelled && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        Self.cleanUp(mount.volume)
        mounts[id] = nil
        states[id] = nil
    }

    var hasWritableMounts: Bool {
        mounts.values.contains(where: \.allowsWrites)
    }

    func ejectWritableMounts() async throws {
        for (id, mount) in mounts where mount.allowsWrites {
            guard case .mounted = states[id] else {
                throw StorageError.conflict("A writable Finder volume is mounting or ejecting. Try again when it finishes.")
            }
            try await eject(id)
        }
    }

    func stopAll() {
        for mount in mounts.values where mount.process.isRunning {
            // The foreground helper unmounts on SIGTERM. Dirty files from
            // writable mounts remain in their persistent cache.
            mount.process.terminate()
        }
    }

    private func didUnmount(_ volume: URL) {
        guard let (id, mount) = mounts.first(where: { $0.value.volume.path == volume.path }),
              case .mounted = states[id] else { return }
        // Keep the mount registered until the helper exits and releases its
        // upload cache. Its termination handler clears the entry.
        if mount.process.isRunning { mount.process.terminate() }
    }

    private func processExited(_ id: UUID, volume: URL) async {
        // Finder's Eject also shuts down the helper. If it died unexpectedly,
        // try to clear the stale mount before offering another mount.
        guard let mount = mounts[id], mount.volume == volume else {
            Self.cleanUp(volume)
            return
        }
        guard case .mounted = states[id] else { return }
        states[id] = .ejecting
        if Self.isMounted(mount.volume) {
            _ = try? await Self.command(URL(fileURLWithPath: "/sbin/umount"), ["-f", mount.volume.path],
                                        failure: "Finder couldn’t clear the disconnected SFTP volume.")
        }
        if Self.isMounted(mount.volume) {
            states[id] = .mounted(mount.volume)
        } else {
            Self.cleanUp(volume)
            mounts[id] = nil
            states[id] = nil
        }
    }

    private static func cleanUp(_ volume: URL) {
        // Never recurse into a mount point, even if an unmount fails.
        unlink(volume.deletingLastPathComponent().appendingPathComponent("status.sock").path)
        rmdir(volume.path)
        rmdir(volume.deletingLastPathComponent().path)
    }

    private func mountHelper() async throws -> URL {
        let helper = AppPaths.support.appendingPathComponent("Tools/rclone-1.76.1")
        if FileManager.default.isExecutableFile(atPath: helper.path) { return helper }
        if let installingHelper { return try await installingHelper.value }
        guard let script = Bundle.main.url(forResource: "install-sftp-mount-helper", withExtension: "sh") else {
            throw StorageError.unsupported("Build the Openborld app bundle to use Finder mounts.")
        }
        let task = Task {
            try await Self.command(URL(fileURLWithPath: "/bin/bash"), [script.path, helper.path],
                                   failure: "Couldn’t install the SFTP mount helper. Check your internet connection.")
            return helper
        }
        installingHelper = task
        defer { installingHelper = nil }
        return try await task.value
    }

    private static let childEnvironment = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": NSHomeDirectory(),
    ]

    private static func remoteConfig(
        connection: Connection, endpoint: SFTPVerifiedEndpoint, secrets: ConnectionSecrets, helper: URL
    ) async throws -> [String: String] {
        var config = [
            "type": "sftp",
            "host": endpoint.host,
            "port": endpoint.port,
            "user": endpoint.username,
            "host_keys": endpoint.hostKey,
            "shell_type": "none",
        ]

        let method = connection.setting(.authMethod, default: SFTPAuthMethod.password.rawValue)
        if method == SFTPAuthMethod.privateKey.rawValue {
            guard let key = secrets[.privateKey] else {
                throw StorageError.invalidConfiguration("Choose a private key before mounting this connection.")
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            let encoded = try encoder.encode(key)
            config["key_pem"] = String(String(decoding: encoded, as: UTF8.self).dropFirst().dropLast())
            if let passphrase = secrets[.privateKeyPassphrase] {
                config["key_file_pass"] = try await obscured(passphrase, helper: helper)
            }
        } else {
            guard let password = secrets[.password] else {
                throw StorageError.invalidConfiguration("Enter a password before mounting this connection.")
            }
            config["pass"] = try await obscured(password, helper: helper)
        }
        return config
    }

    private static func obscured(_ secret: String, helper: URL) async throws -> String {
        guard !secret.contains("\n"), !secret.contains("\r") else {
            throw StorageError.unsupported("Finder mounts require a single-line SFTP password or key passphrase.")
        }
        // The helper accepts its reversible config encoding over stdin. Keep
        // credentials out of arguments and logs.
        let output = try await command(helper, ["--config", "/dev/null", "obscure", "-"],
                                       input: Data((secret + "\n").utf8),
                                       failure: "Couldn’t prepare the SFTP mount credentials.")
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    private static func openRemoteConfig(_ config: [String: String], in directory: URL) throws -> FileHandle {
        guard config.values.allSatisfy({ $0.rangeOfCharacter(from: .newlines) == nil }) else {
            throw StorageError.invalidConfiguration("The SFTP mount settings must be single-line values.")
        }
        let lines = config.sorted(by: { $0.key < $1.key }).map { "\($0.key) = \($0.value)" }
        let data = Data(("[openborld]\n" + lines.joined(separator: "\n") + "\n").utf8)
        let path = directory.appendingPathComponent("mount.conf").path
        let fd = open(path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        // rclone needs seekable config input. Unlink before writing so secrets
        // have no filesystem name, including if either process crashes.
        guard unlink(path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try handle.write(contentsOf: data)
        try handle.seek(toOffset: 0)
        return handle
    }

    private static func writeCache(_ connectionID: UUID, endpoint: SFTPVerifiedEndpoint) throws -> URL {
        // Keep queued content across eject/restart, but never replay it under
        // another user, directory, or independently trusted host key.
        let identity = try JSONEncoder().encode([
            endpoint.host, endpoint.port, endpoint.username, endpoint.root, endpoint.hostKey,
        ])
        let key = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        let directory = AppPaths.support.appendingPathComponent("Finder Writes", isDirectory: true)
            .appendingPathComponent(connectionID.uuidString, isDirectory: true)
            .appendingPathComponent(key, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }

    private static func lockWriteCache(_ cache: URL) throws -> FileHandle {
        let lock = cache.appendingPathComponent("mount.lock")
        let fd = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            try? handle.close()
            throw StorageError.conflict("A writable mount already owns this connection’s upload cache.")
        }
        return handle
    }

    private static func writeStatus(_ mount: Mount) async throws -> WriteStatus.DiskCache {
        let json = try await command(URL(fileURLWithPath: "/usr/bin/curl"), [
            "--silent", "--fail", "--max-time", "2", "--unix-socket", "status.sock",
            "--request", "POST", "http://localhost/vfs/stats",
        ], directory: mount.volume.deletingLastPathComponent(),
           failure: "Couldn’t check the Finder upload queue. Try ejecting from Openborld again.")
        return try JSONDecoder().decode(WriteStatus.self, from: json).diskCache
    }

    private static func waitForUploads(_ mount: Mount) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            let status = try await writeStatus(mount)
            if status.erroredFiles > 0 || status.outOfSpace {
                throw StorageError.provider("Some Finder writes couldn’t upload. Openborld kept them on your Mac.")
            }
            if status.uploadsInProgress == 0 && status.uploadsQueued == 0 { return }
            guard ContinuousClock.now < deadline else {
                throw StorageError.conflict("Finder uploads are still running. Wait for them to finish, then try ejecting again.")
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    private static func makeMount(
        name: String, root: String, config: [String: String], helper: URL, writeCache: URL?
    ) throws -> Mount {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("openborld-mount-\(UUID().uuidString)", isDirectory: true)
        let invalid = CharacterSet(charactersIn: "/:").union(.controlCharacters)
        let trimmed = name.components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let volumeName = trimmed.isEmpty ? "SFTP" : String(trimmed.prefix(50))
        let volume = directory.appendingPathComponent(volumeName, isDirectory: true)
        let process = Process()
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: volume, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            // The kernel reports the physical path, including /private
            // when the temporary directory is reached through /var.
            guard let physicalPath = realpath(volume.path, nil) else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { free(physicalPath) }
            let mountPoint = URL(fileURLWithPath: String(cString: physicalPath), isDirectory: true)
            process.executableURL = helper
            process.currentDirectoryURL = mountPoint.deletingLastPathComponent()
            // Use a named remote in a config rather than environment overrides.
            // Otherwise rclone hashes the freshly obscured password into the
            // cache path and doesn't find pending uploads after a remount.
            process.standardInput = try openRemoteConfig(config, in: directory)
            process.arguments = [
                "nfsmount", "openborld:" + root, mountPoint.path, "--config", "/dev/stdin",
                "--addr", "127.0.0.1:0", "--option", "soft",
                "--option", "locallocks", "--option", "timeo=10", "--option", "retrans=3",
            ]
            if let writeCache {
                process.arguments?.append(contentsOf: [
                    "--cache-dir", writeCache.path, "--vfs-cache-mode", "writes", "--vfs-write-back", "1s",
                    "--rc", "--rc-addr", "unix://status.sock",
                ])
                // Inherit the lock as stdout so the helper keeps it even if
                // Openborld exits unexpectedly.
                process.standardOutput = try lockWriteCache(writeCache)
            } else {
                process.arguments?.append(contentsOf: ["--read-only", "--option", "ro"])
                process.standardOutput = FileHandle.nullDevice
            }
            process.environment = childEnvironment
            process.standardError = FileHandle.nullDevice
            return Mount(process: process, volume: mountPoint, allowsWrites: writeCache != nil)
        } catch {
            cleanUp(volume)
            throw error
        }
    }

    private static func isMounted(_ volume: URL) -> Bool {
        // Consult the kernel mount table. Finder/Foundation can omit network
        // volumes mounted outside /Volumes, and probing the path can block.
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return false }
        let empty: statfs = .init()
        var entries = Array(repeating: empty, count: Int(count) + 8)
        let found = entries.withUnsafeMutableBufferPointer {
            getfsstat($0.baseAddress, Int32($0.count * MemoryLayout.stride(ofValue: empty)), MNT_NOWAIT)
        }
        guard found > 0 else { return false }
        return entries.prefix(Int(found)).contains { entry in
            withUnsafeBytes(of: entry.f_mntonname) { path in
                String(decoding: path.prefix(while: { $0 != 0 }), as: UTF8.self) == volume.path
            }
        }
    }

    @discardableResult
    private static func command(_ executable: URL, _ arguments: [String], input: Data? = nil, directory: URL? = nil,
                                failure: String) async throws -> Data {
        let environment = childEnvironment
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result {
                    let process = Process()
                    let output = Pipe()
                    let stdin = Pipe()
                    process.executableURL = executable
                    process.arguments = arguments
                    process.currentDirectoryURL = directory
                    process.environment = environment
                    process.standardOutput = output
                    process.standardError = FileHandle.nullDevice
                    process.standardInput = input == nil ? FileHandle.nullDevice : stdin
                    try process.run()
                    if let input {
                        try stdin.fileHandleForWriting.write(contentsOf: input)
                        try stdin.fileHandleForWriting.close()
                    }
                    let data = try output.fileHandleForReading.readToEnd() ?? Data()
                    process.waitUntilExit()
                    guard process.terminationStatus == 0 else { throw StorageError.provider(failure) }
                    return data
                })
            }
        }
    }
}
