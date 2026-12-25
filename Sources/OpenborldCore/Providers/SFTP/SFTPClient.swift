#if os(macOS) || os(Linux)
import Foundation
import CLibSSH2

/// Wraps one SSH connection. The serial queue keeps libssh2
/// handles off Swift's cooperative executor and prevents overlapping calls on
/// the same session. Independent transfers can still run in parallel.
final class SFTPClient: @unchecked Sendable {
    private static let initialized = libssh2_init(0) == 0
    private let queue = DispatchQueue(label: "Openborld.SFTP", qos: .utility)
    private let socket: Int32
    private let session: OpaquePointer
    private let sftp: OpaquePointer
    private var file: OpaquePointer?
    let hostPublicKey: Data?

    static func connect(
        host: String, port: String, username: String, fingerprint: String?,
        hostKeyType: SFTPHostKeyType, credential: SFTPCredential
    ) async throws -> SFTPClient {
        try await run(on: .global(qos: .utility)) {
            try SFTPClient(host: host, port: port, username: username,
                           fingerprint: fingerprint, hostKeyType: hostKeyType, credential: credential)
        }
    }

    private init(host: String, port: String, username: String, fingerprint: String?,
                 hostKeyType: SFTPHostKeyType, credential: SFTPCredential) throws {
        guard Self.initialized else { throw StorageError.provider("Couldn’t initialize SSH.") }
        let socket = openborld_sftp_connect(host, port)
        guard socket >= 0 else { throw StorageError.network("Couldn’t connect to \(host) on port \(port).") }
        guard let session = libssh2_session_init_ex(nil, nil, nil, nil) else {
            close(socket)
            throw StorageError.provider("Couldn’t open an SSH session.")
        }

        var connected = false
        defer {
            if !connected {
                shutdown(socket, Int32(SHUT_RDWR))
                libssh2_session_free(session)
                close(socket)
            }
        }
        libssh2_session_set_timeout(session, 15_000)
        guard libssh2_session_method_pref(session, LIBSSH2_METHOD_HOSTKEY, hostKeyType.algorithms) == 0 else {
            throw StorageError.invalidConfiguration("The selected SSH host key type is unavailable.")
        }
        let handshake = libssh2_session_handshake(session, socket)
        guard handshake == 0 else {
            throw StorageError.network("SSH handshake with \(host) failed (\(handshake)).")
        }
        guard let hash = libssh2_hostkey_hash(session, LIBSSH2_HOSTKEY_HASH_SHA256) else {
            throw StorageError.authenticationFailed("Couldn’t verify the SFTP server’s host key.")
        }
        let actual = "SHA256:" + Data(bytes: hash, count: 32).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        guard let fingerprint else {
            throw SFTPHostKeyTrustRequired(host: host, port: port, fingerprint: actual)
        }
        guard actual == fingerprint else {
            throw StorageError.authenticationFailed("The SFTP server sent a different host key. Verify the change with your server administrator.")
        }
        var hostKeyLength = 0
        let hostPublicKey = libssh2_session_hostkey(session, &hostKeyLength, nil).map {
            Data(bytes: $0, count: hostKeyLength)
        }

        let auth: Int32
        switch credential {
        case .password(let password):
            auth = libssh2_userauth_password_ex(session, username, UInt32(username.utf8.count),
                                               password, UInt32(password.utf8.count), nil)
        case .privateKey(let key, let passphrase):
            auth = libssh2_userauth_publickey_frommemory(session, username, username.utf8.count,
                                                        nil, 0, key, key.utf8.count, passphrase)
        }
        guard auth == 0 else {
            if Self.isNetworkError(auth) {
                throw StorageError.network("The SSH connection closed or timed out while signing in.")
            }
            throw StorageError.authenticationFailed("SSH sign-in failed. Check the username and credentials.")
        }
        guard let sftp = libssh2_sftp_init(session) else {
            let code = libssh2_session_last_errno(session)
            if Self.isNetworkError(code) {
                throw StorageError.network("The SSH connection closed or timed out while opening SFTP.")
            }
            throw StorageError.provider("The SSH server couldn’t open the SFTP subsystem (\(code)).")
        }

        self.socket = socket
        self.session = session
        self.sftp = sftp
        self.hostPublicKey = hostPublicKey
        connected = true
    }

    deinit {
        let resources = Resources(socket: socket, session: session, sftp: sftp, file: file)
        queue.async { resources.close() }
    }

    private struct Resources: @unchecked Sendable {
        let socket: Int32
        let session: OpaquePointer
        let sftp: OpaquePointer
        let file: OpaquePointer?

        func close() {
            // Wake any protocol cleanup that would otherwise wait for a reply.
            shutdown(socket, Int32(SHUT_RDWR))
            if let file { libssh2_sftp_close_handle(file) }
            libssh2_sftp_shutdown(sftp)
            libssh2_session_free(session)
            CLibSSH2.close(socket)
        }
    }

    func perform<T>(_ operation: @escaping @Sendable (SFTPClient) throws -> T) async throws -> T {
        try await Self.run(on: queue) { try operation(self) }
    }

    static func readLocal(_ handle: FileHandle, count: Int) async throws -> Data? {
        try await run(on: .global(qos: .utility)) { try handle.read(upToCount: count) }
    }

    private static func run<T>(on queue: DispatchQueue, _ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    func attributes(at path: String, followLinks: Bool = false) throws -> LIBSSH2_SFTP_ATTRIBUTES {
        var attributes = LIBSSH2_SFTP_ATTRIBUTES()
        let result = libssh2_sftp_stat_ex(sftp, path, UInt32(path.utf8.count),
                                         followLinks ? LIBSSH2_SFTP_STAT : LIBSSH2_SFTP_LSTAT, &attributes)
        try check(result, "read attributes for \(path)")
        return attributes
    }

    func validateDirectory(_ path: String) throws {
        let directory = try open(path, flags: 0, type: LIBSSH2_SFTP_OPENDIR)
        try check(libssh2_sftp_close_handle(directory), "close \(path)")
    }

    func list(_ path: String, cancelled: Locked<Bool>) throws -> [(String, LIBSSH2_SFTP_ATTRIBUTES)] {
        let directory = try open(path, flags: 0, type: LIBSSH2_SFTP_OPENDIR)
        defer { libssh2_sftp_close_handle(directory) }
        var entries: [(String, LIBSSH2_SFTP_ATTRIBUTES)] = []
        var buffer = [CChar](repeating: 0, count: 4096)
        while true {
            if cancelled.current { throw CancellationError() }
            var attributes = LIBSSH2_SFTP_ATTRIBUTES()
            let count = libssh2_sftp_readdir_ex(directory, &buffer, buffer.count, nil, 0, &attributes)
            if count == 0 { return entries }
            if count < 0 { throw error(count, "list \(path)") }
            if let name = buffer.withUnsafeBytes({ String(bytes: $0.prefix(Int(count)), encoding: .utf8) }) {
                entries.append((name, attributes))
            }
        }
    }

    func mkdir(_ path: String) throws {
        try check(libssh2_sftp_mkdir_ex(sftp, path, UInt32(path.utf8.count), 0o755), "create \(path)")
    }

    func remove(_ path: String, directory: Bool) throws {
        let length = UInt32(path.utf8.count)
        let result = directory
            ? libssh2_sftp_rmdir_ex(sftp, path, length)
            : libssh2_sftp_unlink_ex(sftp, path, length)
        try check(result, "delete \(path)")
    }

    func rename(_ source: String, to target: String, overwrite: Bool = false) throws {
        if overwrite {
            let result = openborld_sftp_posix_rename(sftp, source, target)
            if result != LIBSSH2_ERROR_METHOD_NOT_SUPPORTED &&
                !(result == LIBSSH2_ERROR_SFTP_PROTOCOL && libssh2_sftp_last_error(sftp) == LIBSSH2_FX_OP_UNSUPPORTED) {
                try check(result, "replace \(target)")
                return
            }
        }

        let result = libssh2_sftp_rename_ex(sftp, source, UInt32(source.utf8.count),
                                           target, UInt32(target.utf8.count),
                                           overwrite ? Int(LIBSSH2_SFTP_RENAME_OVERWRITE) : 0)
        if result == LIBSSH2_ERROR_SFTP_PROTOCOL,
           libssh2_sftp_last_error(sftp) == LIBSSH2_FX_FAILURE,
           (try? attributes(at: target)) != nil {
            throw StorageError.conflict("An item already exists at \(target).")
        }
        try check(result, "rename \(source) to \(target)")
    }

    func openRead(_ path: String, offset: UInt64) throws {
        let attributes = try attributes(at: path, followLinks: true)
        guard attributes.mode == nil || attributes.fileType == LIBSSH2_SFTP_S_IFREG else {
            throw StorageError.unsupported("SFTP can only read regular files.")
        }
        let handle = try open(path, flags: LIBSSH2_FXF_READ, type: LIBSSH2_SFTP_OPENFILE)
        libssh2_sftp_seek64(handle, offset)
        file = handle
    }

    func openWrite(_ path: String) throws {
        file = try open(path, flags: LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT | LIBSSH2_FXF_EXCL,
                        type: LIBSSH2_SFTP_OPENFILE)
    }

    private func open(_ path: String, flags: Int32, type: Int32) throws -> OpaquePointer {
        guard let handle = libssh2_sftp_open_ex(sftp, path, UInt32(path.utf8.count), UInt(flags), 0o600, type) else {
            throw error(libssh2_session_last_errno(session), "open \(path)")
        }
        return handle
    }

    func closeFile() throws {
        guard let file else { return }
        self.file = nil
        try check(libssh2_sftp_close_handle(file), "close the file")
    }

    func read(count: Int) throws -> Data? {
        guard let file else { return nil }
        var data = Data(count: count)
        let read = data.withUnsafeMutableBytes { bytes in
            libssh2_sftp_read(file, bytes.baseAddress?.assumingMemoryBound(to: CChar.self), count)
        }
        if read < 0 { throw error(Int32(read), "read the file") }
        if read == 0 {
            try closeFile()
            return nil
        }
        data.count = read
        return data
    }

    func write(_ data: Data) throws {
        guard let file else { throw StorageError.provider("The SFTP upload is closed.") }
        try data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
            var offset = 0
            while offset < bytes.count {
                let written = libssh2_sftp_write(file, start + offset, bytes.count - offset)
                guard written > 0 else { throw error(Int32(written), "write the file") }
                offset += written
            }
        }
    }

    private func check(_ result: Int32, _ operation: String) throws {
        if result != 0 { throw error(result, operation) }
    }

    private func error(_ code: Int32, _ operation: String) -> StorageError {
        if code == LIBSSH2_ERROR_SFTP_PROTOCOL {
            let status = libssh2_sftp_last_error(sftp)
            switch status {
            case UInt(LIBSSH2_FX_NO_SUCH_FILE), UInt(LIBSSH2_FX_NO_SUCH_PATH): return .notFound(operation)
            case UInt(LIBSSH2_FX_PERMISSION_DENIED): return .accessDenied(operation)
            case UInt(LIBSSH2_FX_FILE_ALREADY_EXISTS): return .conflict("Couldn’t \(operation). The item already exists.")
            case UInt(LIBSSH2_FX_NO_CONNECTION), UInt(LIBSSH2_FX_CONNECTION_LOST):
                return .network("SFTP connection lost while trying to \(operation).")
            default: return .provider("Couldn’t \(operation) (SFTP status \(status)).")
            }
        }
        if Self.isNetworkError(code) { return .network("SFTP connection interrupted while trying to \(operation).") }
        return .provider("Couldn’t \(operation) (SSH error \(code)).")
    }

    private static func isNetworkError(_ code: Int32) -> Bool {
        switch code {
        case LIBSSH2_ERROR_TIMEOUT, LIBSSH2_ERROR_SOCKET_TIMEOUT, LIBSSH2_ERROR_SOCKET_SEND,
             LIBSSH2_ERROR_SOCKET_RECV, LIBSSH2_ERROR_SOCKET_DISCONNECT, LIBSSH2_ERROR_CHANNEL_CLOSED:
            true
        default:
            false
        }
    }
}

extension LIBSSH2_SFTP_ATTRIBUTES {
    var mode: UInt? {
        flags & UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS) != 0 ? permissions : nil
    }

    var fileType: Int32? {
        mode.map { Int32($0 & UInt(LIBSSH2_SFTP_S_IFMT)) }
    }
}
#endif
