// swiftc -swift-version 6 App/Credential.swift Tests/CredentialCheck.swift -o /tmp/mda-credential-check && /tmp/mda-credential-check
import Foundation

@main
struct CredentialCheck {
    struct Failed: Error { let line: Int }
    static func check(_ ok: Bool, line: Int = #line) throws {
        if !ok { throw Failed(line: line) }
    }

    @MainActor static func main() async throws {
        let service = "MDA credential check " + UUID().uuidString
        let item = KeychainItem(service: service, account: "test")
        defer { try? item.delete() }
        let key = Credential("Test", variable: "TEST", item: item, environment: [:])
        try check(await key.perform(.refresh))
        try check(key.status == .missing)
        let first = UUID().uuidString, next = UUID().uuidString
        try check(await key.perform(.save(" \(first)\n")))
        try check(key.status == .saved && key.value == first)
        try check(try item.read() == first)
        try check(!(await key.perform(.save(" \n"))))
        try check(key.value == first && key.error != nil)
        try check(try item.read() == first)
        try check(await key.perform(.save(next)))
        try check(try item.read() == next)
        let env = Credential("Test", variable: "TEST", item: item, environment: ["TEST": first])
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
        print("Credential checks passed")
    }
}
