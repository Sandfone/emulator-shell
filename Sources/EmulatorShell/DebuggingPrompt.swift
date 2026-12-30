import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// What the emulator asks: whose key it is, and where its buttons are.
struct DebuggingPrompt: Equatable {
    let fingerprint: String
    let allow: CGPoint
    let always: CGPoint?

    /// From uiautomator's dump of the screen.
    static func parse(_ xml: String) -> DebuggingPrompt? {
        guard let start = xml.range(of: "<?xml"), let end = xml.range(of: "</hierarchy>"), start.lowerBound < end.lowerBound else { return nil }
        let reader = NodeReader()
        let parser = XMLParser(data: Data(xml[start.lowerBound..<end.upperBound].utf8))
        parser.delegate = reader
        guard parser.parse(), let fingerprint = reader.fingerprint, let allow = reader.centers["android:id/button1"] else { return nil }
        return DebuggingPrompt(fingerprint: fingerprint, allow: allow, always: reader.centers["android:id/alwaysUse"])
    }

    private final class NodeReader: NSObject, XMLParserDelegate {
        var fingerprint: String?
        var centers: [String: CGPoint] = [:]

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            guard attributes["package"] == "com.android.systemui", let id = attributes["resource-id"] else { return }
            if let range = attributes["text"]?.range(of: "([0-9A-F]{2}:){15}[0-9A-F]{2}", options: .regularExpression) {
                fingerprint = attributes["text"].map { String($0[range]) }
            }
            // [576,900][1630,984]
            let numbers = (attributes["bounds"] ?? "").split(whereSeparator: { "[],".contains($0) }).compactMap { Double($0) }
            if numbers.count == 4, !id.isEmpty { centers[id] = CGPoint(x: (numbers[0] + numbers[2]) / 2, y: (numbers[1] + numbers[3]) / 2) }
        }
    }
}
