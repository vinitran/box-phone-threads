// swift-tools-version: 5.9
import Foundation
import PackageDescription

// The macOS app uses CryptoKit and the SDK's SQLite3 module. The headless Linux build gets the same
// SHA256/HMAC/AES.GCM API from swift-crypto and SQLite from libsqlite3-dev, so the Mac build stays unchanged.
#if os(Linux)
let dependencies: [Package.Dependency] = [.package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0")]
let platformTargets: [Target.Dependency] = [.product(name: "Crypto", package: "swift-crypto"), "CSQLite3"]
let systemTargets: [Target] = [.systemLibrary(name: "CSQLite3", path: "Linux/CSQLite3", providers: [.apt(["libsqlite3-dev"])])]
#else
let dependencies: [Package.Dependency] = []
let platformTargets: [Target.Dependency] = []
let systemTargets: [Target] = []
#endif

// PHONE_FARM_HEADLESS=1 builds the same window-less program on macOS that Linux always builds: no SwiftUI, only the
// core (ADB, ROM Profiles, USB bridge, Threads runner, CLI) that the web page drives. One core for both systems.
let headless = ProcessInfo.processInfo.environment["PHONE_FARM_HEADLESS"] == "1"
let swiftSettings: [SwiftSetting] = headless ? [.define("PHONE_FARM_HEADLESS")] : []

let package = Package(
    name: "PhoneFarm",
    platforms: [.macOS(.v13)],
    dependencies: dependencies,
    targets: systemTargets + [
        .executableTarget(name: "PhoneFarm", dependencies: platformTargets, swiftSettings: swiftSettings, linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "PhoneFarmTests", dependencies: ["PhoneFarm"])
    ]
)
