import CryptoKit
import Foundation

/// Only sealed records cross the filesystem boundary. No version or signing identity in the path.
struct LocalCredential: Sendable {
    enum Slot: Sendable {
        case deepseek, relay, connection(UUID, String)
        var rawValue: String {
            switch self {
            case .deepseek: "deepseek"
            case .relay: "relay"
            case let .connection(id, address):
                id.uuidString + "-" + SHA256.hash(data: Data(address.utf8)).map { String(format: "%02x", $0) }.joined()
            }
        }
    }
    let root: URL
    let slot: Slot

    enum Failure: String, LocalizedError {
        case unsafe = "凭据目录或文件权限异常，已停止访问。"
        case invalid = "请输入非空的单行凭据。"
        case missing = "旧钥匙串中没有这项凭据，请直接添加。"
        case damaged = "无法解密本机凭据，请检查登录账号或重新设置。"
        case unavailable = "暂时无法访问本机凭据。"
        case exists = "本机已有凭据，请重新读取。"
        var errorDescription: String? { rawValue }
    }

    let accountDirectory: URL

    init(root: URL, slot: Slot, accountDirectory: URL) {
        self.root = root
        self.slot = slot
        self.accountDirectory = accountDirectory
    }

    private var vault: PrivateFile {
        PrivateFile(directory: root.appendingPathComponent("Credentials"), name: slot.rawValue + ".vault")
    }

    func delete() throws { try vault.delete() }

    // The user account's filesystem permissions are the security boundary. Device and
    // account identifiers bind a copied vault to this installation, not to a secret password.
    private func wrappingKey(salt: Data) throws -> SymmetricKey {
        var host = UUID().uuid
        var timeout = timespec(tv_sec: 2, tv_nsec: 0)
        let result = withUnsafeMutableBytes(of: &host) { bytes in
            gethostuuid(bytes.baseAddress!.assumingMemoryBound(to: UInt8.self), &timeout)
        }
        guard result == 0, withUnsafeBytes(of: host, { $0.contains { $0 != 0 } }) else { throw Failure.unavailable }
        let material = withUnsafeBytes(of: host) { SymmetricKey(data: Data($0)) }
        let context = Data("MyDailyAttention/v1/\(geteuid())/\(slot.rawValue)".utf8)
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: salt, info: context, outputByteCount: 32)
    }

    // Keep a random, wrapped key outside the data directory. Reads never create or
    // replace keys, including after restoring a backup on another machine.
    private func key(create: Bool) throws -> SymmetricKey {
        let file = PrivateFile(directory: accountDirectory, name: slot.rawValue + ".wrapped")
        if let data = try file.read() {
            guard data.count == 32 + 12 + 32 + 16 else { throw Failure.damaged }
            let wrapping = try wrappingKey(salt: data.prefix(32))
            guard let box = try? AES.GCM.SealedBox(combined: data.dropFirst(32)),
                  let bytes = try? AES.GCM.open(box, using: wrapping) else { throw Failure.damaged }
            return SymmetricKey(data: bytes)
        }
        guard create else { throw Failure.damaged }
        let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let random = SymmetricKey(size: .bits256)
        let box = try AES.GCM.seal(random.withUnsafeBytes { Data($0) }, using: wrappingKey(salt: salt))
        guard let combined = box.combined else { throw Failure.unavailable }
        do {
            try file.write(salt + combined, replace: false)
        } catch Failure.exists {
            return try key(create: false)
        }
        return random
    }

    private var header: Data { Data("MDA1".utf8) }

    func read() throws -> String? {
        guard let data = try vault.read() else { return nil }
        let offset = header.count
        guard data.starts(with: header), data.count > offset else { throw Failure.damaged }
        let key = try key(create: false)
        guard let box = try? AES.GCM.SealedBox(combined: data.dropFirst(offset)),
              let plain = try? AES.GCM.open(box, using: key, authenticating: header),
              let value = String(data: plain, encoding: .utf8), !value.isEmpty else { throw Failure.damaged }
        return value
    }

    func save(_ value: String, replace: Bool = true) throws {
        guard !value.isEmpty, !value.contains(where: \.isNewline) else { throw Failure.invalid }
        let box = try AES.GCM.seal(Data(value.utf8), using: key(create: true), authenticating: header)
        guard let combined = box.combined else { throw Failure.unavailable }
        try vault.write(header + combined, replace: replace)
    }
}

private struct PrivateFile {
    typealias Failure = LocalCredential.Failure
    let directory: URL
    let name: String
    private var root: URL { directory.deletingLastPathComponent() }
    private var file: URL { directory.appendingPathComponent(name) }

    func read() throws -> Data? {
        guard try validate(directory, directory: true), try validate(file, directory: false) else { return nil }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        return try handle.readToEnd() ?? Data()
    }

    // Reject symlinks, shared files and records belonging to other accounts.
    private func validate(_ url: URL, directory: Bool) throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw Failure.unavailable
        }
        guard info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              directory || info.st_nlink == 1 else { throw Failure.unsafe }
        return true
    }

    private func prepare() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST,
              try validate(directory, directory: true) else { throw Failure.unsafe }
    }

    func delete() throws {
        guard try validate(directory, directory: true), try validate(file, directory: false) else { return }
        guard unlink(file.path) == 0 else { throw Failure.unavailable }
    }

    func write(_ data: Data, replace: Bool) throws {
        try prepare()
        if try validate(file, directory: false), !replace { throw Failure.exists }
        let temp = directory.appendingPathComponent(UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { unlink(temp.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        if replace {
            guard rename(temp.path, file.path) == 0 else { throw Failure.unavailable }
        } else if renamex_np(temp.path, file.path, UInt32(RENAME_EXCL)) != 0 {
            throw errno == EEXIST ? Failure.exists : Failure.unavailable
        }
    }
}
