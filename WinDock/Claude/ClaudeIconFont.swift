import SwiftUI
import AppKit
import CoreText

/// The Claude app's own icon font ("Anthropicons"), so an environment's icon on the taskbar is the very glyph the
/// app's sidebar shows. Nothing is copied into WinDock: the font and its name → code point table are read from the
/// installed Claude.app (app.asar) and cached per Claude version in WinDock's support folder.
final class ClaudeIconFont: @unchecked Sendable {
    static let shared = ClaudeIconFont()

    private let lock = NSLock()
    private var loaded = false
    private var descriptor: CTFontDescriptor?
    private var codes: [String: Int] = [:]

    /// The glyph for one of Claude's icon names ("Beaker", "Orbit", "Clock"…), or nil when the font or the name
    /// isn't available (then callers draw an SF Symbol).
    func glyph(_ name: String, size: CGFloat) -> (text: String, font: Font)? {
        load()
        lock.lock(); defer { lock.unlock() }
        guard let descriptor, let code = codes[name] ?? codes[name.capitalized], let scalar = UnicodeScalar(code)
        else { return nil }
        return (String(Character(scalar)), Font(CTFontCreateWithFontDescriptor(descriptor, size, nil)))
    }

    private func load() {
        lock.lock()
        if loaded { lock.unlock(); return }
        loaded = true
        lock.unlock()
        guard let (fontData, table) = Self.cached() ?? Self.extract(),
              let descriptor = (CTFontManagerCreateFontDescriptorsFromData(fontData as CFData) as? [CTFontDescriptor])?.first
        else { return }
        lock.lock()
        self.descriptor = descriptor
        self.codes = table
        lock.unlock()
    }

    // MARK: Cache

    private static let claudeApp = URL(fileURLWithPath: "/Applications/Claude.app")

    private static var cacheFolder: URL? {
        guard let version = Bundle(url: claudeApp)?.infoDictionary?["CFBundleVersion"] as? String else { return nil }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/WinDock/claude-icons/\(version)", isDirectory: true)
    }

    private static func cached() -> (Data, [String: Int])? {
        guard let folder = cacheFolder,
              let font = try? Data(contentsOf: folder.appendingPathComponent("icons.woff2")),
              let json = try? Data(contentsOf: folder.appendingPathComponent("icons.json")),
              let table = try? JSONDecoder().decode([String: Int].self, from: json), !table.isEmpty else { return nil }
        return (font, table)
    }

    // MARK: Reading app.asar

    /// app.asar: a little-endian UInt32 (4), the header's size, then the header (a pickle: payload size, string
    /// length, JSON). Each file's offset counts from the end of the header.
    private static func extract() -> (Data, [String: Int])? {
        let asar = claudeApp.appendingPathComponent("Contents/Resources/app.asar")
        guard let handle = try? FileHandle(forReadingFrom: asar) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 16), head.count == 16 else { return nil }
        func u32(_ at: Int) -> Int { Int(head[at]) | Int(head[at + 1]) << 8 | Int(head[at + 2]) << 16 | Int(head[at + 3]) << 24 }
        let headerSize = u32(4), jsonLength = u32(12)
        guard jsonLength > 0, jsonLength < 64 << 20,
              let jsonData = try? handle.read(upToCount: jsonLength),
              let header = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else { return nil }
        let base = UInt64(8 + headerSize)

        var fontEntry: [String: Any]?
        var scripts: [[String: Any]] = []
        func walk(_ node: [String: Any], _ path: String) {
            guard let files = node["files"] as? [String: Any] else { return }
            for (name, child) in files {
                guard let child = child as? [String: Any] else { continue }
                let full = path + "/" + name
                if child["files"] != nil { walk(child, full); continue }
                if fontEntry == nil, name.hasPrefix("anthropicons"), name.hasSuffix(".woff2") { fontEntry = child }
                if full.contains("/main_window/assets/"), name.hasPrefix("MainWindowPage"), name.hasSuffix(".js") {
                    scripts.append(child)
                }
            }
        }
        walk(header, "")

        func read(_ entry: [String: Any]) -> Data? {
            guard entry["unpacked"] as? Bool != true,
                  let offset = (entry["offset"] as? String).flatMap(UInt64.init),
                  let size = entry["size"] as? Int, size > 0, size < 64 << 20 else { return nil }
            try? handle.seek(toOffset: base + offset)
            return try? handle.read(upToCount: size)
        }
        guard let fontEntry, let font = read(fontEntry) else { return nil }
        var table: [String: Int] = [:]
        for script in scripts {
            if let data = read(script), let text = String(data: data, encoding: .utf8) { table = iconTable(in: text) }
            if !table.isEmpty { break }
        }
        guard !table.isEmpty else { return nil }

        if let folder = cacheFolder {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? font.write(to: folder.appendingPathComponent("icons.woff2"))
            try? JSONEncoder().encode(table).write(to: folder.appendingPathComponent("icons.json"))
        }
        return (font, table)
    }

    /// The app's bundle holds the table as `{icons:{Activity:57344,Add:57345,…}`.
    private static func iconTable(in script: String) -> [String: Int] {
        guard let start = script.range(of: "{icons:{") else { return [:] }
        guard let end = script[start.upperBound...].firstIndex(of: "}") else { return [:] }
        var table: [String: Int] = [:]
        for pair in script[start.upperBound..<end].split(separator: ",") {
            let parts = pair.split(separator: ":")
            if parts.count == 2, let code = Int(parts[1]) { table[String(parts[0])] = code }
        }
        return table
    }
}

/// One of Claude's icons by name, falling back to an SF Symbol.
struct ClaudeIconView: View {
    let name: String?
    let fallback: String
    let size: CGFloat
    var weight: Font.Weight = .semibold

    var body: some View {
        if let name, let glyph = ClaudeIconFont.shared.glyph(name, size: size) {
            Text(glyph.text).font(glyph.font)
        } else {
            Image(systemName: fallback).font(.system(size: size * 0.82, weight: weight))
        }
    }
}
