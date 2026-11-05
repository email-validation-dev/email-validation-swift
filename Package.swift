// swift-tools-version:6.0
// Official Swift SDK for the email-validation.org REST API.
// Homepage: https://email-validation.org/docs/sdks/swift/
// Author: email-validation.org <support@email-validation.org>
// Licence: MIT (see LICENSE).
import Foundation
import PackageDescription

var targets: [Target] = [
    .target(
        name: "EmailValidation",
        dependencies: [.product(name: "Crypto", package: "swift-crypto")]
    )
]
// The test target is declared only when its folder is present.
if FileManager.default.fileExists(atPath: Context.packageDirectory + "/Tests/EmailValidationTests") {
    targets.append(.testTarget(name: "EmailValidationTests", dependencies: ["EmailValidation"]))
}

let package = Package(
    name: "EmailValidation",
    platforms: [.macOS(.v12), .iOS(.v15), .tvOS(.v15), .watchOS(.v8)],
    products: [
        .library(name: "EmailValidation", targets: ["EmailValidation"])
    ],
    dependencies: [
        // HMAC-SHA256 for webhook signatures (re-exports CryptoKit on Apple platforms).
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"6.0.0")
    ],
    targets: targets,
    swiftLanguageModes: [.v6]
)
