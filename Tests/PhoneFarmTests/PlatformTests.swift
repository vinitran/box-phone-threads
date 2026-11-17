import Foundation
import XCTest
@testable import PhoneFarm

final class PlatformTests: XCTestCase {
    /// RFC 7914 §11 PBKDF2-HMAC-SHA256 vector (first 32 bytes), checked on every platform.
    func testPortablePBKDF2MatchesRFCVector() {
        let key = EncryptedKey.pbkdf2SHA256(password: Array("passwd".utf8), salt: Data("salt".utf8), iterations: 1)
        XCTAssertEqual(key.map { String(format: "%02x", $0) }.joined(),
                       "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc")
    }

    /// A file encrypted on the Mac (CommonCrypto PBKDF2) must open on Linux (portable PBKDF2) and back.
    func testFixtureEncryptedWithCommonCryptoOpensOnEveryPlatform() throws {
        let file = EncryptedKey.File(iterations: 100_000, salt: Data(base64Encoded: "AAECAwQFBgcICQoLDA0ODw==")!,
                                     sealed: Data(base64Encoded: Self.sealedFixture)!)
        let data = try JSONEncoder().encode(file)
        XCTAssertEqual(try EncryptedKey.decrypt(data, password: "fixture-password"), "sk-fixture-secret")
        XCTAssertThrowsError(try EncryptedKey.decrypt(data, password: "wrong-password"))
    }

    func testEncryptRoundTrip() throws {
        let data = try EncryptedKey.encrypt("secret", password: "password-1", iterations: 100_000)
        XCTAssertEqual(try EncryptedKey.decrypt(data, password: "password-1"), "secret")
    }

    func testImageSignatures() {
        XCTAssertTrue(ImageFile.hasImageSignature(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0])))
        XCTAssertTrue(ImageFile.hasImageSignature(Data([0xFF, 0xD8, 0xFF, 0xE0])))
        XCTAssertTrue(ImageFile.hasImageSignature(Data("RIFF\u{0}\u{0}\u{0}\u{0}WEBP".utf8)))
        XCTAssertFalse(ImageFile.hasImageSignature(Data("RIFF\u{0}\u{0}\u{0}\u{0}WAVE".utf8)))
        XCTAssertFalse(ImageFile.hasImageSignature(Data("not an image".utf8)))
    }

    func testBundledImagesAreReadable() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/ThreadsDefaults/images").standardized
        let images = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { ["png", "jpg", "jpeg", "webp"].contains($0.pathExtension.lowercased()) }
        XCTAssertFalse(images.isEmpty)
        for image in images { XCTAssertTrue(ImageFile.isReadable(image), image.lastPathComponent) }
    }

    /// Sealed with AES-256-GCM under PBKDF2-HMAC-SHA256("fixture-password", salt 00..0f, 100 000 rounds),
    /// generated once on macOS with CommonCrypto.
    static let sealedFixture = "ukgqDPcUx6NnshiJylsyxHrvx2qiYG6ESf2UAGy0fC6V7kHHWunU+Qn7PN2Q"
}
