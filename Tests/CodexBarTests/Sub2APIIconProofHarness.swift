import AppKit
import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

/// Proof-only harness (never part of the PR). Feeds deterministic synthetic Sub2API responses through the
/// bundled plugin runtime, then through the production IconRemainingResolver and IconRenderer owners.
/// Runs only when CODEXBAR_SUB2API_PROOF_DIR is set. No network, no Keychain, fixture key only.
@MainActor
struct Sub2APIIconProofHarness {
    private static let now = Date(timeIntervalSince1970: 1_783_771_200)

    private static let scenarios: [(name: String, body: String)] = [
        ("rate-limits-only", """
        {"mode":"quota_limited","isValid":true,"status":"active","rate_limits":[
          {"window":"5h","limit":20,"used":5,"remaining":15,"reset_at":"2026-07-11T12:30:00Z"},
          {"window":"7d","limit":200,"used":40,"remaining":160,"reset_at":"2026-07-17T00:00:00Z"}]}
        """),
        ("quota35-plus-rate-limits", """
        {"mode":"quota_limited","isValid":true,
         "quota":{"limit":100,"used":35,"remaining":65,"unit":"USD"},
         "rate_limits":[
          {"window":"5h","limit":20,"used":5,"remaining":15},
          {"window":"7d","limit":200,"used":40,"remaining":160}]}
        """),
    ]

    @Test
    func `emit production icon proof`() async throws {
        guard let dir = ProcessInfo.processInfo.environment["CODEXBAR_SUB2API_PROOF_DIR"] else { return }
        let label = ProcessInfo.processInfo.environment["CODEXBAR_SUB2API_PROOF_LABEL"] ?? "unlabeled"
        let outDir = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        var lines: [String] = []
        let style = IconStyle(provider: .sub2api)

        for scenario in Self.scenarios {
            let snapshot = try await Self.fetch(scenario.body)
            lines.append("[\(label)] scenario=\(scenario.name) snapshot.primary=\(Self.fmt(snapshot.primary?.usedPercent)) " +
                "snapshot.secondary=\(Self.fmt(snapshot.secondary?.usedPercent)) " +
                "extraRateWindows=\(snapshot.extraRateWindows?.map(\.id) ?? [])")
            for showUsed in [true, false] {
                let mode = showUsed ? "used" : "remaining"
                let percents = IconRemainingResolver.resolvedPercents(
                    snapshot: snapshot,
                    style: style,
                    showUsed: showUsed,
                    now: Self.now)
                let image = IconRenderer.makeIcon(
                    primaryRemaining: percents.primary,
                    weeklyRemaining: percents.secondary,
                    creditsRemaining: nil,
                    stale: false,
                    style: style,
                    hideCritters: true,
                    quotaLayoutPolicy: .provider(.sub2api, snapshot: snapshot))
                let bitmap = try #require(image.representations.compactMap { $0 as? NSBitmapImageRep }.first {
                    $0.pixelsWide == 36 && $0.pixelsHigh == 36
                })
                // Bitmap rows are top-down. Top lane is y 19..<31 bottom-up (rows 5...16), bottom lane is y 5..<13
                // (rows 23...30). Fill uses labelColor (~0.85 alpha); track ~0.24 and stroke ~0.5 stay below 0.6.
                let topFill = (5...16).map { Self.opaqueCount(bitmap, row: $0) }.max() ?? 0
                let bottomFill = (23...30).map { Self.opaqueCount(bitmap, row: $0) }.max() ?? 0
                lines.append("[\(label)] scenario=\(scenario.name) mode=\(mode) " +
                    "IconRemainingResolver.primary=\(Self.fmt(percents.primary)) " +
                    "IconRemainingResolver.secondary=\(Self.fmt(percents.secondary)) " +
                    "IconRenderer.topFillPx=\(topFill)/30 IconRenderer.bottomFillPx=\(bottomFill)/30")
                lines.append(contentsOf: Self.ascii(bitmap).map { "[\(label)]   \($0)" })
                let base = "\(label)-\(scenario.name)-\(mode)"
                if let png = bitmap.representation(using: .png, properties: [:]) {
                    try png.write(to: outDir.appendingPathComponent("\(base)-36px.png"))
                }
                try Self.upscaled(bitmap, factor: 10)?.write(to: outDir.appendingPathComponent("\(base)-x10.png"))
            }
        }
        let text = lines.joined(separator: "\n") + "\n"
        print(text)
        try text.write(to: outDir.appendingPathComponent("\(label)-proof.txt"), atomically: true, encoding: .utf8)
    }

    private static func fmt(_ value: Double?) -> String {
        value.map { String(format: "%.1f", $0) } ?? "nil"
    }

    private static func alpha(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) -> CGFloat {
        (bitmap.colorAt(x: x, y: y) ?? .clear).alphaComponent
    }

    private static func opaqueCount(_ bitmap: NSBitmapImageRep, row: Int) -> Int {
        (0..<36).count(where: { self.alpha(bitmap, $0, row) >= 0.6 })
    }

    private static func ascii(_ bitmap: NSBitmapImageRep) -> [String] {
        (0..<36).map { y in
            String((0..<36).map { x -> Character in
                let a = self.alpha(bitmap, x, y)
                return a >= 0.6 ? "#" : (a >= 0.3 ? "+" : (a > 0.05 ? "." : " "))
            })
        }
    }

    /// Nearest-neighbour enlargement of the real rendered bitmap on white, for human inspection.
    private static func upscaled(_ bitmap: NSBitmapImageRep, factor: Int) -> Data? {
        let side = 36 * factor
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        for y in 0..<36 {
            for x in 0..<36 {
                let a = self.alpha(bitmap, x, y)
                let v = 1 - a
                let color = NSColor(deviceRed: v, green: v, blue: v, alpha: 1)
                for dy in 0..<factor {
                    for dx in 0..<factor {
                        rep.setColor(color, atX: x * factor + dx, y: y * factor + dy)
                    }
                }
            }
        }
        return rep.representation(using: .png, properties: [:])
    }

    private static func fetch(_ body: String) async throws -> UsageSnapshot {
        let runtime = try ProviderPluginRuntime(
            bundledPlugin: "sub2api",
            transport: ProviderHTTPTransportHandler { request in
                let url = try #require(request.url)
                let response = try #require(HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]))
                return (Data(body.utf8), response)
            })
        return try await runtime.fetchUsage(
            settings: [Sub2APISettingsReader.baseURLEnvironmentKey: "https://api.example.com"],
            secrets: [Sub2APISettingsReader.apiKeyEnvironmentKey: "fixture-key"],
            now: Self.now)
    }
}
