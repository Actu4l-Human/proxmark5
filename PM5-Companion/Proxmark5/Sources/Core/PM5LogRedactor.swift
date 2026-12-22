import Foundation

/// User-initiated diagnostic exports should not silently disclose identifiers
/// found during RFID work or the address of a local BWM.
public enum PM5LogRedactor {
    static func strippingANSI(_ input: String) -> String {
        input.replacingOccurrences(of: "\u{001B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
    }

    public static func sanitize(_ input: String) -> String {
        var result = strippingANSI(input)
        let patterns: [(String, String)] = [
            // Keep the decoder label, never its raw bits, short IDs, or decimal aliases.
            (#"(?im)\b(TAG ID:|AWID Found - Bit length:|IO Prox XSF\()[^\r\n]*"#, "$1 [REDACTED]"),
            (#"(?i)\b((?:FC|Card|Wiegand|Raw)[ \t]*:[ \t]*)(?:0x)?[0-9A-F]+"#, "$1[REDACTED]"),
            (#"(?i)\bXSF\(\d+\)[0-9A-F]+:\d+"#, "[REDACTED]"),
            (#"(?im)\b((?:ssid|password|passwd|pwd|passkey|passphrase|psk|key)[ \t]*[:=][ \t]*)[^\r\n]*"#, "$1[REDACTED]"),
            // LF firmware emits decimal aliases after the hex ID. Redact all
            // aliases rather than only hiding the first representation.
            (#"(?im)\b(EM[ \t-]*(?:410x[ \t]+tag|(?:XL[ \t]+)?TAG[ \t]+ID)[ \t]*[:.=]*[ \t]*)(?:0x)?[0-9A-F]{10,}(?:[ \t]*-[ \t]*\([^\r\n)]*\))?"#, "$1[REDACTED]"),
            // The desktop client writes the byte length in parentheses: "UID(4): ..", "UID(7): ..".
            (#"(?i)\b(UID(?:[ \t]*\([0-9]{1,2}\))?[ \t]*(?:[:=][ \t]*|[ \t]+))(?:0x)?(?:[0-9A-F]{2}[ :.-]?){1,11}[0-9A-F]{2}(?![0-9A-F])"#, "$1[REDACTED]"),
            (#"(?i)\b((?:MAC[ \t]*[:=]?|address[ \t]*[:=]?)[ \t]*)[0-9A-F]{2}(?::[0-9A-F]{2}){5}\b"#, "$1[REDACTED]"),
            (#"(?i)\b((?:10|127)\.(?:\d{1,3}\.){2}\d{1,3}|192\.168\.(?:\d{1,3}\.)\d{1,3}|172\.(?:1[6-9]|2\d|3[01])\.(?:\d{1,3}\.)\d{1,3}|169\.254\.(?:\d{1,3}\.)\d{1,3})\b"#, "[PRIVATE IP]"),
            (#"(?i)(?<![a-z0-9])[0-9A-F]{8,24}(?![a-z0-9])"#, "[REDACTED]"),
        ]
        for (pattern, replacement) in patterns {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return result
    }
}
