import Foundation

/// Checks the signature NXP writes over a chip's UID at the factory: ECDSA on secp128r1 with the UID
/// itself as the digest (AN11341, AN11350). CryptoKit has no curve this small. A match means NXP made
/// a chip with this UID, not that this tag is that chip: a copy can repeat both.
enum PM5NXPSignature {
    /// Public keys for Ultralight EV1 and NTAG21x from the pinned client, crypto/originality.c:34-49.
    private static let keys = [
        Point(Number(0x494E1A386D3D3CFE, 0x3DC10E5DE68A499B), Number(0x1C202DB5B132393E, 0x89ED19FE5BE8BC61)),
        Point(Number(0x90933BDCD6E99B4E, 0x255E3DA55389A827), Number(0x564E11718E017292, 0xFAF23226A96614B8)),
        Point(Number(0xA748B6A632FBEE2C, 0x0897702B33BEA1C0), Number(0x74998E17B84ACA04, 0xFF267E5D2C91F6DC))
    ]
    private static let field = Modulus(value: Number(0xFFFFFFFDFFFFFFFF, 0xFFFFFFFFFFFFFFFF))
    private static let order = Modulus(value: Number(0xFFFFFFFE00000000, 0x75A30D1B9038A115))
    private static let generator = Point(Number(0x161FF7528B899B2D, 0x0C28607CA52C5B86),
                                         Number(0xCF5AC8395BAFEB13, 0xC02DA292DDED7A83))

    static func isValid(_ signature: Data, uid: Data) -> Bool {
        guard signature.count == 32, (1...15).contains(uid.count) else { return false }
        let r = Number(bigEndian: signature.prefix(16)), s = Number(bigEndian: signature.suffix(16))
        guard r != .zero, s != .zero, r < order.value, s < order.value, r < field.value else { return false }
        let inverse = order.inverse(s)
        let first = order.multiply(Number(bigEndian: uid), inverse)
        let second = order.multiply(r, inverse)
        return keys.contains { key in
            let point = sum(first, generator, second, key)
            // Compares r with x/z² without another inversion.
            return point.z != .zero && field.multiply(r, field.multiply(point.z, point.z)) == point.x
        }
    }

    // MARK: - Curve

    /// Jacobian coordinates. Zero z is the point at infinity.
    private struct Point {
        var x: Number, y: Number, z: Number
        static let infinity = Point(.one, .one, .zero)
        init(_ x: Number, _ y: Number, _ z: Number = .one) { (self.x, self.y, self.z) = (x, y, z) }
    }

    private static func sum(_ a: Number, _ p: Point, _ b: Number, _ q: Point) -> Point {
        var result = Point.infinity
        for index in (0..<128).reversed() {
            result = double(result)
            if a.bit(index) { result = add(result, p) }
            if b.bit(index) { result = add(result, q) }
        }
        return result
    }

    /// Relies on this curve's a = -3.
    private static func double(_ p: Point) -> Point {
        guard p.z != .zero else { return p }
        let zz = field.multiply(p.z, p.z), yy = field.multiply(p.y, p.y)
        let product = field.multiply(field.subtract(p.x, zz), field.add(p.x, zz))
        let slope = field.add(field.twice(product), product)
        let xyy4 = field.twice(field.twice(field.multiply(p.x, yy)))
        let yyyy8 = field.twice(field.twice(field.twice(field.multiply(yy, yy))))
        let x = field.subtract(field.multiply(slope, slope), field.twice(xyy4))
        return Point(x, field.subtract(field.multiply(slope, field.subtract(xyy4, x)), yyyy8),
                     field.twice(field.multiply(p.y, p.z)))
    }

    private static func add(_ p: Point, _ q: Point) -> Point {
        if p.z == .zero { return q }
        if q.z == .zero { return p }
        let pz2 = field.multiply(p.z, p.z), qz2 = field.multiply(q.z, q.z)
        let px = field.multiply(p.x, qz2), qx = field.multiply(q.x, pz2)
        let py = field.multiply(p.y, field.multiply(qz2, q.z)), qy = field.multiply(q.y, field.multiply(pz2, p.z))
        let h = field.subtract(qx, px), r = field.subtract(qy, py)
        if h == .zero { return r == .zero ? double(p) : .infinity }
        let h2 = field.multiply(h, h), h3 = field.multiply(h2, h), base = field.multiply(px, h2)
        let x = field.subtract(field.subtract(field.multiply(r, r), h3), field.twice(base))
        let y = field.subtract(field.multiply(r, field.subtract(base, x)), field.multiply(py, h3))
        return Point(x, y, field.multiply(h, field.multiply(p.z, q.z)))
    }

    // MARK: - Arithmetic

    /// An unsigned 128-bit number. The standard library's needs iOS 18.
    private struct Number: Equatable {
        var high: UInt64, low: UInt64
        static let zero = Number(0, 0), one = Number(0, 1)

        init(_ high: UInt64, _ low: UInt64) { (self.high, self.low) = (high, low) }

        init(bigEndian bytes: Data) {
            self.init(0, 0)
            for byte in bytes { (high, low) = (high << 8 | low >> 56, low << 8 | UInt64(byte)) }
        }

        func bit(_ index: Int) -> Bool { (index < 64 ? low >> index : high >> (index - 64)) & 1 == 1 }

        static func < (a: Self, b: Self) -> Bool { a.high == b.high ? a.low < b.low : a.high < b.high }

        func adding(_ other: Self) -> (sum: Self, overflow: Bool) {
            let lower = low.addingReportingOverflow(other.low)
            let upper = high.addingReportingOverflow(other.high)
            let carried = upper.partialValue.addingReportingOverflow(lower.overflow ? 1 : 0)
            return (Self(carried.partialValue, lower.partialValue), upper.overflow || carried.overflow)
        }

        /// Wraps around below zero.
        func subtracting(_ other: Self) -> Self {
            let lower = low.subtractingReportingOverflow(other.low)
            return Self(high &- other.high &- (lower.overflow ? 1 : 0), lower.partialValue)
        }
    }

    /// Arithmetic modulo a prime. Every operand is already below it.
    private struct Modulus {
        let value: Number

        func add(_ a: Number, _ b: Number) -> Number {
            let (sum, overflow) = a.adding(b)
            return overflow || !(sum < value) ? sum.subtracting(value) : sum
        }

        func twice(_ a: Number) -> Number { add(a, a) }

        func subtract(_ a: Number, _ b: Number) -> Number {
            a < b ? a.adding(value).sum.subtracting(b) : a.subtracting(b)
        }

        func multiply(_ a: Number, _ b: Number) -> Number {
            var result = Number.zero
            for index in (0..<128).reversed() {
                result = twice(result)
                if b.bit(index) { result = add(result, a) }
            }
            return result
        }

        func inverse(_ a: Number) -> Number {
            let exponent = value.subtracting(Number(0, 2))
            var result = Number.one
            for index in (0..<128).reversed() {
                result = multiply(result, result)
                if exponent.bit(index) { result = multiply(result, a) }
            }
            return result
        }
    }
}
