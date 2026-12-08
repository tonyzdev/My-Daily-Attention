import AppKit
import Foundation
import MDACore
import Observation
import Security

/// Phone → Mac: a long-poll loop against the relay (mobile/ in this repo, on Vercel).
/// wait → download images → ingest (same path as a paste, source "phone") → ack. The ack goes out only after the
/// ingest committed; an item whose ack got lost comes back and is recognised by its id (`AppCore.ingestPhone`).
/// Reconnects right after each response, backs off on errors, starts again at once after the Mac wakes.
@MainActor @Observable
final class PhoneRelay {
    enum State: Equatable { case off, connecting, connected, failing(String) }
    private(set) var state: State = .off
    private(set) var lastReceived: Date?

    var relayURL: String = "" {
        didSet { if oldValue != relayURL { try? model.core?.settings.set(Self.urlKey, relayURL); restart() } }
    }
    var hasToken: Bool { token != nil }

    private let model: AppModel
    private var task: Task<Void, Never>?
    private var wake: Task<Void, Never>?   // the current sleep; cancelled on wake so the loop goes again at once
    private var token: String?
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 75      // a held wait lasts ≤ 55 s
        c.waitsForConnectivity = false
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    static let urlKey = "phone.relay_url"
    private static let cursorKey = "phone.relay_cursor"
    private static let keychainService = "My Daily Attention · phone relay"

    init(model: AppModel) {
        self.model = model
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.wake?.cancel(); SelfTest.log("phone relay: woke, reconnecting") }
        }
    }

    /// Reads the URL from settings and the token from the Keychain. For local testing, MDA_RELAY_URL /
    /// MDA_RELAY_TOKEN in the environment take precedence (nothing is written anywhere).
    func start() {
        let env = ProcessInfo.processInfo.environment
        token = env["MDA_RELAY_TOKEN"] ?? Self.keychainRead()
        let saved = model.core?.settings.get(Self.urlKey, default: "") ?? ""
        relayURL = env["MDA_RELAY_URL"] ?? saved   // didSet restarts when it changed
        if state == .off { restart() }
    }

    func saveToken(_ t: String) {
        let t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        Self.keychainWrite(t)
        token = t
        restart()
    }

    func forgetToken() { Self.keychainDelete(); token = nil; restart() }

    private func restart() {
        task?.cancel()
        guard let base = URL(string: relayURL.trimmingCharacters(in: .whitespaces)), base.scheme != nil, let token, model.core != nil else {
            state = .off; return
        }
        state = .connecting
        task = Task { [weak self] in await self?.loop(base: base, token: token) }
    }

    private func loop(base: URL, token: String) async {
        var backoff: Double = 1
        while !Task.isCancelled {
            do {
                let cursor = model.core?.settings.get(Self.cursorKey, default: 0) ?? 0
                let r: WaitResponse = try await call(base, "api/items/wait", query: ["after": "\(cursor)", "hold": "50"], token: token)
                state = .connected
                backoff = 1
                if !r.items.isEmpty { try await handle(r.items, base: base, token: token) }
                if let s = r.retryAfter, s > 0, r.items.isEmpty { await nap(s) }
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                state = .failing(Self.describe(error))
                SelfTest.log("phone relay error: \(error)")
                await nap(backoff)
                backoff = min(backoff * 2, 60)
            }
        }
    }

    /// Items in seq order. Each is either handled (ingested, a repeat, blank, quarantined, gone from the relay)
    /// and acked, or it stops the batch: the ones before it are acked and the cursor stays below it, so it comes
    /// back on the next wait. Only a relay 404 that says `missing` counts as gone; any other status is retried.
    private func handle(_ items: [Item], base: URL, token: String) async throws {
        guard let core = model.core else { return }
        var done: [Int] = []
        var stop: Error?
        for it in items.sorted(by: { $0.seq < $1.seq }) {
            do {
                guard AppCore.validPhoneID(it.id) else {
                    SelfTest.log("phone relay: dropped item with bad id seq=\(it.seq)"); done.append(it.seq); continue
                }
                let item: InboxItem
                switch it.kind {
                case "image":
                    switch try await download(base, seq: it.seq, token: token) {
                    case .some(let data): item = .imageData(data)
                    case .none: SelfTest.log("phone relay: image \(it.id) missing on relay"); done.append(it.seq); continue
                    }
                default:
                    item = .text(it.text ?? "")
                }
                let r = try await core.ingestPhone(itemID: it.id, item, now: model.now())
                SelfTest.log("phone ingested id=\(it.id) kind=\(it.kind) result=\(r) relay_lag_ms=\(Int(Date().timeIntervalSince1970 * 1000) - it.at)")
                if r == .added { lastReceived = Date() }
                done.append(it.seq)
            } catch is CancellationError {
                stop = CancellationError(); break
            } catch {
                SelfTest.log("phone relay: item \(it.id) seq=\(it.seq) kept for later: \(error)")
                stop = error; break
            }
        }
        await model.refresh()
        if !done.isEmpty {
            let _: AckResponse = try await call(base, "api/items/ack", body: ["seqs": done], token: token)
            try core.settings.set(Self.cursorKey, done.max()!)
        }
        if let stop { throw stop }
    }

    /// An item's image: the bytes; nil when the relay says it's definitely gone (404 with `missing`). Anything
    /// else throws, so the item stays queued.
    private func download(_ base: URL, seq: Int, token: String) async throws -> Data? {
        let (data, resp) = try await session.data(for: request(base, "api/items/file", query: ["seq": "\(seq)"], token: token))
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200 { return data }
        struct Missing: Decodable { let missing: Bool? }
        if status == 404, (try? JSONDecoder().decode(Missing.self, from: data))?.missing == true { return nil }
        throw HTTPError(status: status)
    }

    private func nap(_ seconds: Double) async {
        let t = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(seconds)) }
        wake = t
        await t.value
    }

    // MARK: HTTP

    private struct Item: Decodable { let id: String; let seq: Int; let kind: String; let text: String?; let at: Int }
    private struct WaitResponse: Decodable { let items: [Item]; let retryAfter: Double? }
    private struct AckResponse: Decodable { let ok: Bool }
    struct HTTPError: Error { let status: Int }

    private func request(_ base: URL, _ path: String, query: [String: String] = [:], body: [String: [Int]]? = nil, token: String) -> URLRequest {
        var c = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { c.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var r = URLRequest(url: c.url!)
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            r.httpMethod = "POST"
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return r
    }

    private func call<T: Decodable>(_ base: URL, _ path: String, query: [String: String] = [:], body: [String: [Int]]? = nil, token: String) async throws -> T {
        let (data, resp) = try await session.data(for: request(base, path, query: query, body: body, token: token))
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw HTTPError(status: status) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func describe(_ e: Error) -> String {
        if let h = e as? HTTPError { return h.status == 401 ? "口令不对" : "中转返回 \(h.status)" }
        if (e as? URLError)?.code == .notConnectedToInternet { return "没有网络" }
        return "连不上中转"
    }

    // MARK: Keychain

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService, kSecAttrAccount as String: "token"]
    }
    static func keychainRead() -> String? {
        var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func keychainWrite(_ t: String) {
        keychainDelete()
        var q = query; q[kSecValueData as String] = Data(t.utf8); q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
    static func keychainDelete() { SecItemDelete(query as CFDictionary) }
}
