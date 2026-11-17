import Foundation
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#endif

enum ImageUploadVariant {
    #if canImport(ImageIO)
    /// Creates a temporary upload copy with 3–6 randomly positioned, one-pixel dots.
    /// The source file is read only; callers remove the temporary PNG after uploading.
    static func prepare(_ source: URL) throws -> URL {
        guard let input = CGImageSourceCreateWithURL(source as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 20_000, height <= 20_000,
              width * height <= 100_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(input, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height)
              ] as CFDictionary) else {
            throw ThreadsSettings.SettingsError("Không đọc được ảnh để tạo bản chuyển lên điện thoại: \(source.lastPathComponent).")
        }
        let pixelCount = image.width * image.height
        let dots = min(Int.random(in: 3...6), pixelCount)
        var positions = Set<Int>()
        while positions.count < dots { positions.insert(Int.random(in: 0..<pixelCount)) }
        var pixels = [UInt8](repeating: 0, count: pixelCount * 4)
        let outputImage: CGImage? = pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let buffer = bytes.bindMemory(to: UInt8.self)
            for position in positions {
                let offset = position * 4
                // Toggle between dark and light dots so each selected pixel actually changes.
                let color: UInt8 = Int(buffer[offset]) + Int(buffer[offset + 1]) + Int(buffer[offset + 2]) > 382 ? 24 : 232
                buffer[offset] = color
                buffer[offset + 1] = color
                buffer[offset + 2] = color
                buffer[offset + 3] = 255
            }
            return context.makeImage()
        }
        guard let outputImage else { throw ThreadsSettings.SettingsError("Không tạo được bản ảnh chuyển lên điện thoại.") }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("phone-farm-upload-" + UUID().uuidString + ".png")
        guard let writer = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ThreadsSettings.SettingsError("Không tạo được tệp ảnh tạm.")
        }
        CGImageDestinationAddImage(writer, outputImage, nil)
        guard CGImageDestinationFinalize(writer) else {
            try? FileManager.default.removeItem(at: destination)
            throw ThreadsSettings.SettingsError("Không ghi được bản ảnh chuyển lên điện thoại.")
        }
        return destination
    }
    #else
    /// Linux: the same 3–6 one-pixel dots, drawn by ImageMagick (`apt install imagemagick`).
    static func prepare(_ source: URL) throws -> URL {
        guard let tool = ["/usr/bin/magick", "/usr/local/bin/magick", "/usr/bin/convert", "/usr/local/bin/convert"]
            .first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw ThreadsSettings.SettingsError("Cần ImageMagick để tạo bản ảnh chuyển lên điện thoại: sudo apt install imagemagick")
        }
        // ImageMagick 7 has `magick identify`; version 6 (Ubuntu's package) ships `identify` next to `convert`.
        let identify = tool.hasSuffix("magick") ? (tool, ["identify"]) : (tool.replacingOccurrences(of: "convert", with: "identify"), [])
        let size = try run(identify.0, identify.1 + ["-format", "%w %h", source.path + "[0]"])
        let parts = size.split(separator: " ").compactMap { Int($0) }
        guard parts.count == 2, parts[0] > 0, parts[1] > 0 else {
            throw ThreadsSettings.SettingsError("Không đọc được ảnh để tạo bản chuyển lên điện thoại: \(source.lastPathComponent).")
        }
        let (width, height) = (parts[0], parts[1])
        let dots = min(Int.random(in: 3...6), width * height)
        var positions = Set<Int>()
        while positions.count < dots { positions.insert(Int.random(in: 0..<(width * height))) }
        // ImageMagick cannot cheaply read each pixel first, so alternate dark and light dots instead.
        var draw: [String] = []
        for (index, position) in positions.enumerated() {
            draw += ["-fill", index.isMultiple(of: 2) ? "#181818" : "#E8E8E8",
                     "-draw", "point \(position % width),\(position / width)"]
        }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("phone-farm-upload-" + UUID().uuidString + ".png")
        do {
            _ = try run(tool, [source.path + "[0]", "-auto-orient", "-alpha", "on"] + draw + ["PNG32:" + destination.path])
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw ThreadsSettings.SettingsError("Không tạo được bản ảnh chuyển lên điện thoại.")
        }
        return destination
    }

    private static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    #endif
}
