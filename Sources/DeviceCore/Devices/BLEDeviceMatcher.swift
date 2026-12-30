import Foundation
import HIDPP

/// Matches the short HID++ product name against the longer GAP/GATT name
/// CoreBluetooth exposes for the same peripheral. Only generic marketing
/// tokens may differ, so distinct models such as "MX Keys" and "MX Keys Mini"
/// stay separate.
enum BLEDeviceMatcher {
    private static let genericTokens: Set<String> = [
        "advanced", "ergonomic", "mouse", "keyboard", "trackball", "wireless", "bluetooth",
        "for", "mac", "macos", "windows", "universal", "business", "edition",
        "graphite", "pale", "gray", "grey", "white", "black", "rose",
    ]

    static func matches(hidName: String, bleInfo: BLEPeripheralInfo) -> Bool {
        if matches(hidName, bleInfo.name) { return true }
        if let model = bleInfo.modelNumber, matches(hidName, model) { return true }
        return false
    }

    static func matches(_ lhs: String, _ rhs: String) -> Bool {
        let a = tokens(lhs)
        let b = tokens(rhs)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }

        let (shorter, longer) = a.count <= b.count ? (a, b) : (b, a)
        guard shorter.count < longer.count else { return false }

        var index = 0
        for token in longer {
            if index < shorter.count, token == shorter[index] {
                index += 1
            } else if genericTokens.contains(token) {
                continue
            } else {
                return false
            }
        }
        return index == shorter.count
    }

    private static func tokens(_ value: String) -> [String] {
        value
            .folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }
}
