import CoreGraphics
import Foundation
import GRDB
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Exclusion rules for screenshots (decided before capturing; nothing is captured when excluded).
public enum ScreenshotRules {
    /// Password managers (shared with activity titles) + banking / payment apps.
    public static let defaultExcludedBundles: Set<String> = PrivacyRules.sensitiveBundles.union([
        "com.apple.Passwords", "com.apple.keychainaccess",
        "com.icbc.mobilebank", "com.cmbchina.mac", "com.alipay.mac", "com.paypal.PayPal",
    ])
    /// Hosts in ego lite that are never captured (banking, payment, password vaults).
    public static let excludedHostSuffixes = [
        "icbc.com.cn", "cmbchina.com", "ccb.com", "boc.cn", "abchina.com", "bankcomm.com", "alipay.com",
        "paypal.com", "1password.com", "bitwarden.com", "lastpass.com",
    ]

    public enum Decision: Equatable, Sendable { case capture, skip(String) }

    /// - visibleBundles: bundles that own an on-screen window on the target display (not only the front app:
    ///   a 1Password window left open in the background must also block the capture).
    public static func decide(frontBundle: String?, visibleBundles: Set<String>, url: String?, incognito: Bool,
                              userExcluded: Set<String>, paused: Bool) -> Decision {
        if paused { return .skip("paused") }
        let excluded = defaultExcludedBundles.union(userExcluded)
        if let b = frontBundle, excluded.contains(b) { return .skip("excluded_app:\(b)") }
        if let hit = visibleBundles.first(where: excluded.contains) { return .skip("excluded_visible:\(hit)") }
        if incognito { return .skip("incognito") }
        if let host = url.flatMap({ URL(string: $0)?.host()?.lowercased() }),
           excludedHostSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return .skip("excluded_site:\(host)") }
        return .capture
    }
}

/// Tiny grayscale thumbnail used for near-duplicate detection + a 64-bit dHash for the record.
public struct Fingerprint: Sendable, Equatable {
    public static let w = 64, h = 36
    public var pixels: [UInt8]

    public static func of(_ img: CGImage) -> Fingerprint {
        var buf = [UInt8](repeating: 0, count: w * h)
        let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.interpolationQuality = .medium
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return Fingerprint(pixels: buf)
    }

    /// Fraction of thumbnail pixels that changed by more than `tolerance` grey levels.
    public func changedFraction(vs o: Fingerprint, tolerance: Int = 10) -> Double {
        var n = 0
        for i in 0..<pixels.count where abs(Int(pixels[i]) - Int(o.pixels[i])) > tolerance { n += 1 }
        return Double(n) / Double(pixels.count)
    }

    /// "Almost the same picture as the last kept one": < 0.3 % of the thumbnail changed.
    public func isNearDuplicate(of o: Fingerprint) -> Bool { changedFraction(vs: o) < 0.003 }

    /// 64-bit difference hash (9×8 sampled from the thumbnail), hex.
    public var dHash: String {
        var bits: UInt64 = 0
        for y in 0..<8 {
            for x in 0..<8 {
                let a = pixels[(y * Self.h / 8) * Self.w + x * Self.w / 9]
                let b = pixels[(y * Self.h / 8) * Self.w + (x + 1) * Self.w / 9]
                bits = bits << 1 | (a > b ? 1 : 0)
            }
        }
        return String(format: "%016llx", bits)
    }
}

public enum OCR {
    /// Vision text recognition (zh-Hans + en), grouped into regions (OCRLayout's stored form).
    public static func text(_ img: CGImage) -> String {
        func recognize(_ level: VNRequestTextRecognitionLevel) throws -> [VNRecognizedTextObservation] {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = level
            let languages = ["zh-Hans", "en-US"]
            if level == .accurate {
                request.recognitionLanguages = languages
            } else {
                let supported = try request.supportedRecognitionLanguages()
                request.recognitionLanguages = languages.filter(supported.contains)
            }
            request.usesLanguageCorrection = true
            try VNImageRequestHandler(cgImage: img, options: [:]).perform([request])
            return request.results ?? []
        }
        // The accurate Vision engine can throw during model initialization.
        // Retry locally only on failure, never when recognition simply finds no text.
        let observations: [VNRecognizedTextObservation]
        do { observations = try recognize(.accurate) }
        catch { observations = (try? recognize(.fast)) ?? [] }
        let boxes = observations.compactMap { o -> OCRLayout.Box? in
            guard let s = o.topCandidates(1).first?.string else { return nil }
            let r = o.boundingBox   // Vision: normalised, origin bottom-left
            return OCRLayout.Box(s, x: r.minX, y: 1 - r.maxY, w: r.width, h: r.height)
        }
        return OCRLayout.encode(OCRLayout.regions(boxes))
    }
}

/// Capture → dedupe → OCR → HEIC → raw `screenshots` row. Duplicates are recorded (row with
/// duplicate_of, no file) so the counts in acceptance / settings are real numbers.
public actor ScreenshotPipeline {
    public struct Outcome: Sendable, Equatable { public var id: String; public var duplicate: Bool; public var ocrChars: Int }

    let db: AppDatabase
    let dir: URL
    var last: (id: String, fp: Fingerprint)?
    let ocr: @Sendable (CGImage) -> String

    let agents: AgentMonitor?

    public init(db: AppDatabase, dir: URL = AppPaths.screenshotsDir, agents: AgentMonitor? = nil, ocr: @escaping @Sendable (CGImage) -> String = OCR.text) {
        self.db = db; self.dir = dir; self.ocr = ocr; self.agents = agents
    }

    /// - ocrRect: the part of the image to read text from (the front window), normalised, origin top-left.
    ///   The stored image stays the whole display.
    /// - at: when the capture started (not when processing finished).
    /// - appName / windowTitle: the front window at capture time, as the recorder would title it.
    public func process(_ img: CGImage, at: Date, bundleID: String?, appName: String? = nil, windowTitle: String? = nil,
                        ocrRect: CGRect? = nil, quality: Double = 0.5) async throws -> Outcome {
        var windowTitle = PrivacyRules.isSensitive(bundleID) ? nil : windowTitle
        let weChat = bundleID == ForegroundEvidence.wechat
        let needsChat = weChat ? WeChatHeader.generic(windowTitle ?? "") :
            LarkNavigation.isLark(bundleID) && LarkNavigation.needsHeader(windowTitle ?? "")
        if needsChat, let ocrRect,
           let projects = try? await db.writer.read({ db -> [String:String] in
               guard let appName, try !AttentionRules.privateApps(db).contains(appName) else { return [:] }
               return ActivityKinds.chatMap(try Sphere.fetchAll(db))
           }), !projects.isEmpty {
            let request = VNRecognizeTextRequest()
            request.recognitionLanguages = ["zh-Hans","en-US"]
            request.regionOfInterest = CGRect(x:0.25,y:0.75,width:0.75,height:0.25)
            try? VNImageRequestHandler(cgImage:Self.crop(img,ocrRect)).perform([request])
            let boxes = (request.results ?? []).compactMap { result -> OCRLayout.Box? in
                guard let text = result.topCandidates(1).first?.string else {return nil}
                let r = result.boundingBox
                return .init(text,x:0.25 + r.minX * 0.75,y:(1-r.maxY)*0.25,w:r.width*0.75,h:r.height*0.25)
            }
            windowTitle = (weChat ? WeChatHeader.header(boxes,projects:projects) : LarkNavigation.header(boxes,projects:projects)) ?? windowTitle
        }
        // Only inspect the project header of an already permitted foreground capture.
        // Recheck even near-duplicates: a workspace change may leave the dHash unchanged.
        if bundleID == CodexWorkspace.bundle, let title = windowTitle, let ocrRect,
           let agents, await agents.needsHeader(title) {
            let window = Self.crop(img, ocrRect)
            let lines = Self.codexHeader(window)
            let pane = Self.codexPane(window)
            await agents.observeHeader(title: title, at: at, lines: lines, body: pane)
        }
        return try persist(img, at: at, bundleID: bundleID, appName: appName, windowTitle: windowTitle,
                           ocrRect: ocrRect, quality: quality)
    }

    private func persist(_ img: CGImage, at: Date, bundleID: String?, appName: String?, windowTitle: String?,
                         ocrRect: CGRect?, quality: Double) throws -> Outcome {
        let fp = Fingerprint.of(img)
        let id = IDs.new()
        if let last, fp.isNearDuplicate(of: last.fp) {
            try db.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO screenshots (id, captured_at, width, height, phash, duplicate_of, app_bundle_id, app_name, window_title)
                    VALUES (?,?,?,?,?,?,?,?,?)
                    """, arguments: [id, at.unix, img.width, img.height, fp.dHash, last.id, bundleID, appName, windowTitle])
            }
            return Outcome(id: id, duplicate: true, ocrChars: 0)
        }
        let text = ocr(Self.crop(img, ocrRect))
        let day = DayKey.string(for: at)
        let folder = dir.appendingPathComponent(day, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(id).heic")
        guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil) else {
            throw ImageDownscale.Failure.writeFailed
        }
        CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { throw ImageDownscale.Failure.writeFailed }
        try db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO screenshots (id, captured_at, path, width, height, phash, ocr_text, app_bundle_id, app_name, window_title)
                VALUES (?,?,?,?,?,?,?,?,?,?)
                """, arguments: [id, at.unix, url.path, img.width, img.height, fp.dHash, text, bundleID, appName, windowTitle])
        }
        last = (id, fp)
        return Outcome(id: id, duplicate: false, ocrChars: text.count)
    }

    static func codexPane(_ window: CGImage) -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["zh-Hans","en-US"]
        request.usesLanguageCorrection = false
        request.regionOfInterest = CGRect(x: 0.24, y: 0.16, width: 0.56, height: 0.76)
        try? VNImageRequestHandler(cgImage: window).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    static func codexHeader(_ window: CGImage) -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        request.regionOfInterest = CGRect(x: 0.72, y: 0.85, width: 0.28, height: 0.15)
        try? VNImageRequestHandler(cgImage: window).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    static func crop(_ img: CGImage, _ r: CGRect?) -> CGImage {
        guard let r = r?.intersection(CGRect(x: 0, y: 0, width: 1, height: 1)), r.width > 0.05, r.height > 0.05 else { return img }
        let px = CGRect(x: r.minX * Double(img.width), y: r.minY * Double(img.height),
                        width: r.width * Double(img.width), height: r.height * Double(img.height)).integral
        return img.cropping(to: px) ?? img
    }

    /// Delete original images older than `keep` (default 7 days). Deletion is appended to
    /// `screenshot_purges`; OCR text and the row stay forever.
    @discardableResult
    public static func purge(db: AppDatabase, olderThan keep: TimeInterval = 7 * 86_400, now: Date = Date()) throws -> Int {
        let rows = try db.writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, path FROM screenshots WHERE path IS NOT NULL AND captured_at < ?
                  AND id NOT IN (SELECT screenshot_id FROM screenshot_purges)
                """, arguments: [now.unix - keep])
        }
        for r in rows {
            if let p = r["path"] as String? { try? FileManager.default.removeItem(atPath: p) }
            let id: String = r["id"]
            try db.writer.write { db in
                try db.execute(sql: "INSERT INTO screenshot_purges (screenshot_id, purged_at) VALUES (?, ?)", arguments: [id, now.unix])
            }
        }
        return rows.count
    }
}

/// Screenshot rows as used by subtitles and keyframe picking.
public struct ShotRow: Sendable, Equatable, FetchableRecord, Decodable {
    public var id: String
    public var captured_at: Double
    public var path: String?
    public var ocr_text: String?
    public var app_bundle_id: String?
    public var purged: Bool
    /// Front window at capture time (nil on rows from before v7_shot_window).
    public var window_title: String? = nil

    public static let select = """
        SELECT s.id, s.captured_at, s.path, s.ocr_text, s.app_bundle_id, s.window_title,
               (s.id IN (SELECT screenshot_id FROM screenshot_purges)) AS purged
        FROM screenshots s WHERE s.duplicate_of IS NULL
        """
}
