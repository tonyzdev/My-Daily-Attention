// swiftc -swift-version 6 App/Credential.swift App/LocalCredential.swift Tests/CredentialCheck.swift -o /tmp/mda-credential-check && /tmp/mda-credential-check
import Foundation

@main
struct CredentialCheck {
    struct Failed: Error { let line: Int }
    static func check(_ ok: Bool, line: Int = #line) throws {
        if !ok { throw Failed(line: line) }
    }

    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let account = root.appendingPathComponent("account")
        let item = LocalCredential(root: root, slot: .deepseek, accountDirectory: account)
        let relay = LocalCredential(root: root, slot: .relay, accountDirectory: account)
        let key = Credential("Test", variable: "TEST", item: item, legacyRead: { fatalError("Implicit keychain read") }, environment: [:])
        try check(await key.perform(.refresh))
        try check(key.status == .missing)
        let id = UUID()
        let profile = LocalCredential(root: root, slot: .connection(id,"https://a.invalid/v1"), accountDirectory: account)
        let changed = LocalCredential(root: root, slot: .connection(id,"https://b.invalid/v1"), accountDirectory: account)
        let synthetic = UUID().uuidString
        try profile.save(synthetic)
        try check(try profile.read() == synthetic)
        try check(try changed.read() == nil)
        try check(try item.read() == nil)
        try profile.delete()
        let first = UUID().uuidString, next = UUID().uuidString
        try check(await key.perform(.save(" \(first)\n")))
        try check(key.status == .saved && key.value == first)
        try check(try item.read() == first)
        try check(!(await key.perform(.save(" \n"))))
        try check(key.value == first && key.error != nil)
        try check(try item.read() == first)
        try check(await key.perform(.save(next)))
        try check(try item.read() == next)
        let env = Credential("Test", variable: "TEST", item: item, legacyRead: { fatalError() }, environment: ["TEST": first])
        try check(env.status == .environment && env.value == first)
        try check(!(await env.perform(.delete)))
        try check(!(await env.perform(.save(first))))
        try check(try item.read() == next)
        try item.save(first)
        try check(await key.perform(.refresh))
        try check(key.value == first)
        try check(await key.perform(.delete))
        try check(key.value == nil && key.status == .missing)
        try check(try item.read() == nil)
        let imported = Credential("Test", variable: "TEST", item: item, legacyRead: { first }, environment: [:])
        try check(await imported.perform(.importLegacy))
        try check(imported.value == first)
        try check(!(await key.perform(.importLegacy)))
        let reopened = Credential("Test", variable: "TEST", item: item, legacyRead: { fatalError() }, environment: [:])
        try check(await reopened.perform(.refresh))
        try check(reopened.value == first)
        let other = LocalCredential(root: root, slot: .deepseek, accountDirectory: root.appendingPathComponent("other"))
        try check((try? other.read()) == nil)
        try check(!FileManager.default.fileExists(atPath: other.accountDirectory.path))
        let dir = root.appendingPathComponent("Credentials")
        let file = dir.appendingPathComponent("deepseek.vault")
        let second = dir.appendingPathComponent("relay.vault")
        let fm = FileManager.default
        try check(try fm.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int == 0o700)
        try check(try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        var bytes = try Data(contentsOf: file)
        try check(bytes.range(of: Data(first.utf8)) == nil)
        try fm.copyItem(at: file, to: second)
        try check((try? relay.read()) == nil)
        try relay.save(next)
        try check(try relay.read() == next)
        bytes[bytes.count - 1] ^= 1
        try bytes.write(to: file)
        try check(!(await reopened.perform(.refresh)))
        try check(reopened.status == .failed && reopened.value == first)
        try item.delete()
        try fm.createSymbolicLink(at: file, withDestinationURL: second)
        try check((try? item.read()) == nil)
        try check((try? item.save(first)) == nil)
        try check(try relay.read() == next)
        try fm.removeItem(at: file)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: second.path)
        try check((try? relay.read()) == nil)
        print("Credential checks passed")
    }
}
