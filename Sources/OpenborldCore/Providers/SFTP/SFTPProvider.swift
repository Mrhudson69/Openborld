import Foundation

public enum SFTPAuthMethod: String, CaseIterable, Sendable {
    case password
    case privateKey
}

/// The SSH server presented a key for a connection that has no saved key.
/// No credentials are sent until the caller retries with an approved fingerprint.
public struct SFTPHostKeyTrustRequired: LocalizedError, Sendable {
    public let host: String
    public let port: String
    public let fingerprint: String

    public var errorDescription: String? {
        "Trust the SFTP server’s host key before connecting."
    }
}

public enum SFTPHostKeyType: String, CaseIterable, Sendable {
    case automatic
    case ed25519
    case ecdsa
    case rsa

    public var displayName: String {
        switch self {
        case .automatic: "Automatic"
        case .ed25519: "Ed25519"
        case .ecdsa: "ECDSA"
        case .rsa: "RSA"
        }
    }

    var algorithms: String {
        let ecdsa = "ecdsa-sha2-nistp256,ecdsa-sha2-nistp384,ecdsa-sha2-nistp521"
        let rsa = "rsa-sha2-512,rsa-sha2-256"
        switch self {
        case .automatic: return "ssh-ed25519," + ecdsa + "," + rsa
        case .ed25519: return "ssh-ed25519"
        case .ecdsa: return ecdsa
        case .rsa: return rsa
        }
    }
}

#if os(macOS) || os(Linux)
import CLibSSH2

public struct SFTPVerifiedEndpoint: Sendable {
    public let host: String
    public let port: String
    public let username: String
    public let root: String
    /// The verified key in OpenSSH public-key format.
    public let hostKey: String
}

enum SFTPCredential: Sendable {
    case password(String)
    case privateKey(String, passphrase: String?)
}

public final class SFTPProvider: StorageProvider {
    public let connection: Connection
    public let capabilities: ProviderCapabilities = [
        .createFolder, .delete, .rename, .realDirectories, .permissions, .metadata,
    ]

    private static let chunkSize = 256 * 1024
    private let browserSession = SFTPBrowserSession()
    private let host: String
    private let port: String
    private let username: String
    private let fingerprint: String?
    private let hostKeyType: SFTPHostKeyType
    private let credential: SFTPCredential
    private let basePath: String

    public init(connection: Connection, secrets: ConnectionSecrets) throws {
        self.connection = connection
        let enteredHost = connection.setting(.host).trimmingCharacters(in: .whitespacesAndNewlines)
        let host = enteredHost.hasPrefix("[") && enteredHost.hasSuffix("]")
            ? String(enteredHost.dropFirst().dropLast()) : enteredHost
        guard !host.isEmpty, host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !host.contains("/"), !host.contains("@") else {
            throw StorageError.invalidConfiguration("Enter an SFTP hostname or IP address.")
        }
        self.host = host
        guard let port = Int(connection.setting(.port, default: "22")), (1...65535).contains(port) else {
            throw StorageError.invalidConfiguration("Enter an SFTP port from 1 to 65535.")
        }
        self.port = String(port)

        let username = connection.setting(.username)
        guard !username.isEmpty, !username.utf8.contains(0) else {
            throw StorageError.invalidConfiguration("Enter an SFTP username.")
        }
        self.username = username

        let fingerprint = connection[.hostKeyFingerprint]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let fingerprint {
            let encoded = String(fingerprint.dropFirst("SHA256:".count))
            guard fingerprint.hasPrefix("SHA256:"), encoded.utf8.count == 43,
                  let hash = Data(base64Encoded: encoded + "="), hash.count == 32,
                  hash.base64EncodedString().dropLast() == encoded else {
                throw StorageError.invalidConfiguration("The saved SFTP host key fingerprint is invalid.")
            }
        }
        self.fingerprint = fingerprint
        guard let hostKeyType = SFTPHostKeyType(
            rawValue: connection.setting(.hostKeyType, default: SFTPHostKeyType.automatic.rawValue)
        ) else {
            throw StorageError.invalidConfiguration("Choose an SFTP server host key type.")
        }
        self.hostKeyType = hostKeyType

        let base = connection.setting(.basePath)
        guard base.isEmpty || (base.hasPrefix("/") && !base.utf8.contains(0)) else {
            throw StorageError.invalidConfiguration("Enter an absolute SFTP base path, or leave it blank for the login directory.")
        }
        let components = base.split(separator: "/").joined(separator: "/")
        self.basePath = base.isEmpty ? "." : "/" + components

        switch SFTPAuthMethod(rawValue: connection.setting(.authMethod, default: SFTPAuthMethod.password.rawValue)) {
        case .password:
            guard let password = secrets[.password], !password.isEmpty else {
                throw StorageError.invalidConfiguration("Enter an SFTP password.")
            }
            self.credential = .password(password)
        case .privateKey:
            guard let key = secrets[.privateKey], !key.isEmpty else {
                throw StorageError.invalidConfiguration("Enter an SSH private key.")
            }
            let passphrase = secrets[.privateKeyPassphrase]
            guard passphrase?.utf8.contains(0) != true else {
                throw StorageError.invalidConfiguration("The SSH key passphrase contains an invalid character.")
            }
            self.credential = .privateKey(key, passphrase: passphrase)
        case nil:
            throw StorageError.invalidConfiguration("Choose an SFTP authentication method.")
        }
    }

    private func connect() async throws -> SFTPClient {
        try Task.checkCancellation()
        let client = try await SFTPClient.connect(host: host, port: port, username: username,
                                                 fingerprint: fingerprint, hostKeyType: hostKeyType,
                                                 credential: credential)
        try Task.checkCancellation()
        return client
    }

    private static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    private func serverPath(_ path: RemotePath) throws -> String {
        guard path.components.allSatisfy(Self.validComponent) else {
            throw StorageError.invalidConfiguration("The SFTP path contains an invalid name.")
        }
        guard !path.isRoot else { return basePath }
        return (basePath == "/" ? "" : basePath) + "/" + path.joined
    }

    private func mutablePath(_ path: RemotePath) throws -> String {
        guard !path.isRoot else { throw StorageError.unsupported("The SFTP connection root can’t be changed.") }
        return try serverPath(path)
    }

    public func validate() async throws {
        try await browserSession.read(connect: { try await self.connect() }) { client in
            try await client.perform { try $0.validateDirectory(self.basePath) }
        }
    }

    /// Gives a separate SFTP client enough information to enforce the host key
    /// this connection already trusts.
    public func verifiedEndpoint() async throws -> SFTPVerifiedEndpoint {
        let client = try await connect()
        guard let key = client.hostPublicKey, key.count > 4 else {
            throw StorageError.authenticationFailed("Couldn’t obtain the verified SFTP host key.")
        }
        let length = key.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0, length <= key.count - 4,
              let algorithm = String(data: key.dropFirst(4).prefix(length), encoding: .ascii),
              algorithm == "ssh-ed25519" || algorithm == "ssh-rsa" || algorithm.hasPrefix("ecdsa-sha2-nistp") else {
            throw StorageError.unsupported("This SFTP host key type can’t be used for Finder mounts.")
        }
        return SFTPVerifiedEndpoint(host: host, port: port, username: username,
                                    root: basePath == "." ? "" : basePath,
                                    hostKey: "\(algorithm) \(key.base64EncodedString())")
    }

    public func list(_ path: RemotePath, cursor: String?, pageSize: Int) async throws -> Listing {
        guard cursor == nil else { return .empty }
        let remote = try serverPath(path)
        return try await browserSession.read(connect: { try await self.connect() }) { client in
            try await self.listing(path, remote: remote, client: client)
        }
    }

    private func listing(_ path: RemotePath, remote: String, client: SFTPClient) async throws -> Listing {
        let cancelled = Locked(false)
        let entries = try await withTaskCancellationHandler {
            try await client.perform { try $0.list(remote, cancelled: cancelled) }
        } onCancel: {
            cancelled.set(true)
        }
        try Task.checkCancellation()
        let items = entries.compactMap { name, attributes in
            Self.validComponent(name) ? Self.item(path.appending(name), attributes: attributes) : nil
        }
        return Listing(items: items)
    }

    public func stat(_ path: RemotePath) async throws -> CloudItem {
        let remote = try serverPath(path)
        let attributes = try await browserSession.read(connect: { try await self.connect() }) { client in
            try await client.perform { try $0.attributes(at: remote, followLinks: path.isRoot) }
        }
        return Self.item(path, attributes: attributes)
    }

    private static func item(_ path: RemotePath, attributes: LIBSSH2_SFTP_ATTRIBUTES) -> CloudItem {
        let directory = attributes.fileType == LIBSSH2_SFTP_S_IFDIR || path.isRoot
        let symlink = attributes.fileType == LIBSSH2_SFTP_S_IFLNK
        let size = attributes.flags & UInt(LIBSSH2_SFTP_ATTR_SIZE) != 0 && !directory && !symlink
            ? Int64(exactly: attributes.filesize) : nil
        let modified = attributes.flags & UInt(LIBSSH2_SFTP_ATTR_ACMODTIME) != 0
            ? Date(timeIntervalSince1970: TimeInterval(attributes.mtime)) : nil
        return CloudItem(
            name: path.name, path: path, kind: directory ? .folder : .file,
            size: size, modified: modified,
            contentType: directory ? nil : MIMEType.forFilename(path.name),
            permissions: attributes.mode.map { String($0 & 0o7777, radix: 8) },
            isSymlink: symlink
        )
    }

    public func metadata(_ path: RemotePath) async throws -> [(key: String, value: String)] {
        let item = try await stat(path)
        return item.permissions.map { [("Permissions", $0)] } ?? []
    }

    public func createFolder(at path: RemotePath) async throws {
        let remote = try mutablePath(path)
        let client = try await connect()
        try await client.perform { try $0.mkdir(remote) }
    }

    public func delete(_ item: CloudItem) async throws {
        let path = try mutablePath(item.path)
        let client = try await connect()
        try await client.perform {
            let directory = try $0.attributes(at: path).fileType == LIBSSH2_SFTP_S_IFDIR
            try $0.remove(path, directory: directory)
        }
    }

    public func deleteRecursively(_ item: CloudItem) async throws {
        _ = try mutablePath(item.path)
        let client = try await connect()
        var pending = [(item.path, false)]
        while let (path, visited) = pending.popLast() {
            try Task.checkCancellation()
            let remote = try serverPath(path)
            let directory = try await client.perform {
                let directory = try $0.attributes(at: remote).fileType == LIBSSH2_SFTP_S_IFDIR
                if visited || !directory { try $0.remove(remote, directory: directory) }
                return directory
            }
            if directory && !visited {
                let listing = try await listing(path, remote: remote, client: client)
                pending.append((path, true))
                pending.append(contentsOf: listing.items.map { ($0.path, false) })
            }
        }
    }

    public func move(_ item: CloudItem, to destination: RemotePath) async throws {
        let source = try mutablePath(item.path)
        let target = try mutablePath(destination)
        guard source != target else { return }
        let client = try await connect()
        try await client.perform { try $0.rename(source, to: target) }
    }

    public func readStream(_ item: CloudItem) async throws -> AsyncThrowingStream<Data, Error> {
        let client = try await reader(at: item.path, offset: 0)
        return AsyncThrowingStream(unfolding: {
            try Task.checkCancellation()
            return try await client.perform { try $0.read(count: Self.chunkSize) }
        })
    }

    public func read(_ item: CloudItem, range: ClosedRange<Int64>?) async throws -> Data {
        guard let range else {
            var data = Data()
            for try await chunk in try await readStream(item) { data.append(chunk) }
            return data
        }
        guard range.upperBound >= 0 else { return Data() }
        let start = UInt64(max(0, range.lowerBound))
        let client = try await reader(at: item.path, offset: start)
        var remaining = UInt64(range.upperBound) - start + 1
        var data = Data()
        while remaining > 0 {
            try Task.checkCancellation()
            let count = Int(min(remaining, UInt64(Self.chunkSize)))
            guard let chunk = try await client.perform({ try $0.read(count: count) }) else { break }
            remaining -= UInt64(chunk.count)
            data.append(chunk)
        }
        return data
    }

    private func reader(at path: RemotePath, offset: UInt64) async throws -> SFTPClient {
        let remote = try serverPath(path)
        let client = try await connect()
        try await client.perform { try $0.openRead(remote, offset: offset) }
        return client
    }

    public func download(_ item: CloudItem, to localURL: URL, progress: ProgressHandler?) async throws {
        let stream = try await readStream(item)
        let directory = localURL.deletingLastPathComponent()
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(".openborld-\(UUID().uuidString).part")
        guard manager.createFile(atPath: staging.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw StorageError.provider("Couldn’t create a temporary download file.")
        }
        defer { try? manager.removeItem(at: staging) }
        let handle = try FileHandle(forWritingTo: staging)
        defer { try? handle.close() }
        var completed: Int64 = 0
        for try await chunk in stream {
            try Task.checkCancellation()
            try handle.write(contentsOf: chunk)
            completed += Int64(chunk.count)
            progress?(completed, item.size)
        }
        try Task.checkCancellation()
        try handle.close()
        try staging.withUnsafeFileSystemRepresentation { source in
            try localURL.withUnsafeFileSystemRepresentation { target in
                guard let source, let target else { throw CocoaError(.fileWriteInvalidFileName) }
                guard rename(source, target) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
        }
    }

    public func upload(
        _ localURL: URL, to path: RemotePath, contentType: String?, progress: ProgressHandler?
    ) async throws -> CloudItem {
        let size = (try FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber)?.int64Value
        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }
        let stream = AsyncThrowingStream<Data, Error>(unfolding: {
            try Task.checkCancellation()
            guard let data = try await SFTPClient.readLocal(handle, count: Self.chunkSize), !data.isEmpty else {
                return nil
            }
            return data
        })
        return try await uploadStream(stream, length: size, to: path, contentType: contentType, progress: progress)
    }

    public func uploadStream(
        _ stream: AsyncThrowingStream<Data, Error>, length: Int64?, to path: RemotePath,
        contentType: String?, progress: ProgressHandler?
    ) async throws -> CloudItem {
        let target = try mutablePath(path)
        let staging = try serverPath(path.parent.appending(".openborld-\(UUID().uuidString).part"))
        let client = try await connect()
        try await ensureParents(of: path, client: client)
        try Task.checkCancellation()
        try await client.perform { try $0.openWrite(staging) }
        var completed: Int64 = 0
        do {
            for try await chunk in stream {
                try Task.checkCancellation()
                try await client.perform { try $0.write(chunk) }
                completed += Int64(chunk.count)
                progress?(completed, length)
            }
            try Task.checkCancellation()
            if let length, completed != length {
                throw StorageError.provider("The SFTP upload received \(completed) bytes, expected \(length).")
            }
            try await client.perform {
                try $0.closeFile()
                try $0.rename(staging, to: target, overwrite: true)
            }
        } catch {
            try? await client.perform {
                try? $0.closeFile()
                try $0.remove(staging, directory: false)
            }
            throw error
        }
        return CloudItem(name: path.name, path: path, kind: .file, size: completed,
                         contentType: contentType ?? MIMEType.forFilename(path.name))
    }

    private func ensureParents(of path: RemotePath, client: SFTPClient) async throws {
        var parent = path.parent
        var missing: [String] = []
        while !parent.isRoot {
            try Task.checkCancellation()
            let remote = try serverPath(parent)
            do {
                let attributes = try await client.perform { try $0.attributes(at: remote) }
                guard attributes.fileType == LIBSSH2_SFTP_S_IFDIR else {
                    throw StorageError.conflict("An item at \(remote) is blocking the upload folder.")
                }
                break
            } catch StorageError.notFound {
                missing.append(remote)
                parent = parent.parent
            }
        }
        for remote in missing.reversed() {
            try Task.checkCancellation()
            try await client.perform { client in
                do {
                    try client.mkdir(remote)
                } catch {
                    // Another transfer may have created the same parent.
                    guard (try? client.attributes(at: remote).fileType) == LIBSSH2_SFTP_S_IFDIR else { throw error }
                }
            }
        }
    }
}
#endif
