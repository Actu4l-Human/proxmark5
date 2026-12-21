import Foundation

/// User-initiated diagnostic exports should not silently disclose identifiers
/// found during RFID work or the address of a local BWM.
public enum PM5LogRedactor {
    public static func sanitize(_ input: String) -> String {
        var result = input.replacingOccurrences(of: "\u{001B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        let patterns: [(String, String)] = [
            (#"(?im)\b((?:ssid|password|passwd|pwd|passkey|passphrase|psk|key)[ \t]*[:=][ \t]*)[^\r\n]*"#, "$1[REDACTED]"),
            // LF firmware emits decimal aliases after the hex ID. Redact all
            // aliases rather than only hiding the first representation.
            (#"(?im)\b(EM[ \t-]*(?:410x[ \t]+tag|(?:XL[ \t]+)?TAG[ \t]+ID)[ \t]*[:.=]*[ \t]*)(?:0x)?[0-9A-F]{10,}(?:[ \t]*-[ \t]*\([^\r\n)]*\))?"#, "$1[REDACTED]"),
            (#"(?i)\b(UID[ \t]*(?:[:=][ \t]*|[ \t]+))(?:0x)?(?:[0-9A-F]{2}[ :.-]?){3,11}[0-9A-F]{2}(?![0-9A-F])"#, "$1[REDACTED]"),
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
