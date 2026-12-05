import Foundation
#if canImport(ImageIO)
import ImageIO
#endif

/// Bundled files (KeyboardReader.dex, gnirehtet, ThreadsDefaults, ai-key.enc.json) and the app version.
/// The Mac app reads them from its .app bundle. The headless Linux build reads `$PHONE_FARM_RESOURCES`,
/// or the `Resources` folder next to the binary that scripts/build-linux.sh lays out.
enum AppResources {
    static var directory: URL? {
        #if os(macOS) && !PHONE_FARM_HEADLESS
        return Bundle.main.resourceURL
        #else
        if let path = ProcessInfo.processInfo.environment["PHONE_FARM_RESOURCES"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent()
            .appendingPathComponent("Resources", isDirectory: true)
        #endif
    }

    static func url(_ name: String, ext: String?, subdirectory: String? = nil) -> URL? {
        #if os(macOS) && !PHONE_FARM_HEADLESS
        return Bundle.main.url(forResource: name, withExtension: ext, subdirectory: subdirectory)
        #else
        guard var url = directory else { return nil }
        if let subdirectory { url.appendPathComponent(subdirectory, isDirectory: true) }
        url.appendPathComponent(ext.map { name + "." + $0 } ?? name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
        #endif
    }

    static var version: String {
        if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String { return version }
        return ProcessInfo.processInfo.environment["PHONE_FARM_VERSION"] ?? "dev"
    }
}

enum ImageFile {
    /// True when the file holds an image the app can upload (PNG, JPEG or WebP).
    static func isReadable(_ file: URL) -> Bool {
        #if canImport(ImageIO)
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return false }
        return CGImageSourceGetCount(source) > 0
        #else
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        return hasImageSignature((try? handle.read(upToCount: 12)) ?? Data())
        #endif
    }

    static func hasImageSignature(_ header: Data) -> Bool {
        let bytes = [UInt8](header.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return true } // PNG
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return true } // JPEG
        return bytes.count == 12 && bytes[0..<4] == [0x52, 0x49, 0x46, 0x46][...] // RIFF....WEBP
            && bytes[8..<12] == [0x57, 0x45, 0x42, 0x50][...]
    }
}

#if !canImport(Combine)
// Linux has no Combine. DeviceManager only needs these names to compile; the headless runner
// reads its state directly instead of observing it.
protocol ObservableObject: AnyObject {}

struct ObservableObjectPublisher {
    func send() {}
}

extension ObservableObject {
    var objectWillChange: ObservableObjectPublisher { ObservableObjectPublisher() }
}

@propertyWrapper
struct Published<Value> {
    var wrappedValue: Value
    init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}
#endif

#if !canImport(OSLog)
/// Stand-in for os.Logger on Linux: writes to stderr, which journald/systemd keeps.
struct Logger {
    let subsystem: String
    let category: String

    init(subsystem: String, category: String) {
        self.subsystem = subsystem
        self.category = category
    }

    func debug(_ message: LogMessage) { write("debug", message) }
    func info(_ message: LogMessage) { write("info", message) }
    func notice(_ message: LogMessage) { write("notice", message) }
    func warning(_ message: LogMessage) { write("warning", message) }
    func error(_ message: LogMessage) { write("error", message) }

    private func write(_ level: String, _ message: LogMessage) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) [\(category)] \(level): \(message.text)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
}

enum LogPrivacy {
    case `public`, `private`, auto
}

struct LogMessage: ExpressibleByStringInterpolation {
    let text: String

    init(stringLiteral value: String) { text = value }
    init(stringInterpolation: Interpolation) { text = stringInterpolation.text }

    struct Interpolation: StringInterpolationProtocol {
        var text = ""
        init(literalCapacity: Int, interpolationCount: Int) { text.reserveCapacity(literalCapacity) }
        mutating func appendLiteral(_ literal: String) { text += literal }
        mutating func appendInterpolation<T>(_ value: T, privacy: LogPrivacy = .auto) { text += String(describing: value) }
    }
}
#endif
