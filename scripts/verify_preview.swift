// Verify the published bytes with Swell's pinned public key alone. This is
// deliberately independent of the private key used by generate_appcast.
import CryptoKit
import Foundation

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data("Swell preview verification failed. \(reason)\n".utf8))
    exit(1)
}

func verify(_ directory: URL, publicKey: URL, build: String) throws {
    let name = "Swell-macOS-arm64.zip"
    let source = "https://github.com/gabearro/Swell/releases/download/preview/"
    let namespace = "http://www.andymatuschak.org/xml-namespaces/sparkle"
    let encoded = try String(contentsOf: publicKey, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    guard let bytes = Data(base64Encoded: encoded) else { fail("Invalid public key.") }
    let key = try Curve25519.Signing.PublicKey(rawRepresentation: bytes)

    // Sparkle 2.11 appends one signature comment after the signed XML.
    let feed = try Data(contentsOf: directory.appendingPathComponent("appcast.xml"))
    guard let marker = feed.range(of: Data("<!-- sparkle-signatures:\n".utf8), options: .backwards),
          let trailer = String(data: feed[marker.upperBound...], encoding: .utf8) else {
        fail("No signed appcast.")
    }
    let signed = feed.prefix(marker.lowerBound)
    let lines = trailer.components(separatedBy: "\n")
    let prefix = "edSignature: "
    guard lines.count == 4, lines[0].hasPrefix(prefix), lines[1] == "length: \(signed.count)",
          lines[2] == "-->", lines[3].isEmpty,
          let signature = Data(base64Encoded: String(lines[0].dropFirst(prefix.count))),
          key.isValidSignature(signature, for: signed) else { fail("Appcast signature mismatch.") }

    let document = try XMLDocument(data: signed, options: [.nodeLoadExternalEntitiesNever])
    guard let channels = document.rootElement()?.elements(forName: "channel"), channels.count == 1,
          let channel = channels.first,
          channel.elements(forLocalName: "bundleIdentifier", uri: namespace).map(\.stringValue) == ["dev.cps.cpstorrent"],
          channel.elements(forName: "item").count == 1, let item = channel.elements(forName: "item").first,
          item.elements(forLocalName: "version", uri: namespace).map(\.stringValue) == [build],
          item.elements(forLocalName: "minimumSystemVersion", uri: namespace).map(\.stringValue) == ["14.0"],
          item.elements(forLocalName: "hardwareRequirements", uri: namespace).map(\.stringValue) == ["arm64"],
          item.elements(forName: "enclosure").count == 1, let asset = item.elements(forName: "enclosure").first,
          asset.attribute(forName: "url")?.stringValue == source + name else {
        fail("Incorrect bundle, build, platform or download URL.")
    }
    let archive = try Data(contentsOf: directory.appendingPathComponent(name), options: .mappedIfSafe)
    guard asset.attribute(forName: "length")?.stringValue == String(archive.count),
          let value = asset.attribute(forLocalName: "edSignature", uri: namespace)?.stringValue,
          let signature = Data(base64Encoded: value),
          key.isValidSignature(signature, for: archive) else { fail("Archive signature or size mismatch.") }
    print("Verified the signed Swell feed and \(name) for build \(build).")
}

guard CommandLine.arguments.count == 4 else { fail("Supply a release directory, public key file and build number.") }
do {
    try verify(URL(fileURLWithPath: CommandLine.arguments[1]), publicKey: URL(fileURLWithPath: CommandLine.arguments[2]),
               build: CommandLine.arguments[3])
} catch {
    fail(error.localizedDescription)
}
