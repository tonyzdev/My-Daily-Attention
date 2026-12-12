import Foundation
import Testing
@testable import MDACore

@Suite struct CodexHealthTests {
    private func health(version: String = "0.177.1", versionStatus: Int = 0,
                        schema: Bool = true, login: Int = 0) async throws -> CodexCLIBackend.Health {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let exe = dir.appendingPathComponent("codex")
        let script = """
        #!/bin/sh
        case "$*" in
          --version) echo 'codex-cli \(version)'; exit \(versionStatus) ;;
          "exec --ephemeral --ignore-user-config --ignore-rules --skip-git-repo-check -s read-only --help")
            echo '\(schema ? "--output-schema" : "unsupported")' ;;
          "login status") echo 'private diagnostic' >&2; exit \(login) ;;
          *) exit 2 ;;
        esac
        """
        try script.write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
        return await CodexCLIBackend(executable: exe, workRoot: dir).health()
    }

    @Test(arguments: ["0.174.0", "0.177.1", "1.0.0"])
    func versionIsInformational(_ version: String) async throws {
        let result = try await health(version: version)
        #expect(result.ok)
        #expect(result.version == "codex-cli " + version)
    }

    @Test func checksFailuresWithoutExposingAuthOutput() async throws {
        let badVersion = try await health(versionStatus: 1)
        let missingFeature = try await health(schema: false)
        let signedOut = try await health(login: 1)
        #expect(!badVersion.ok)
        #expect(!missingFeature.ok)
        #expect(!signedOut.ok)
        #expect(!signedOut.message.contains("private diagnostic"))
    }
}
