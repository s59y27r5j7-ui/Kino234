import Foundation
import Security

/// 115 直链接口（proapi.115.com/app/chrome/downurl 等）的 m115 加解密。
///
/// 算法依据开源实现 SheltonZhu/115driver 的 pkg/crypto/m115
/// （源自 fake115uploader 的 RsaCipher），流程：
/// - 加密：生成 16 字节随机 key；明文先与派生 key（长度 4）异或、
///   整体反转、再与固定 client key 异或；拼上随机 key 后按
///   117 字节分块做 RSA PKCS#1 v1.5 公钥加密（1024 位），
///   结果 Base64 编码后作为表单参数 `data` 发送。
/// - 解密：响应 `data` 是 Base64 的 RSA 密文（128 字节一块）；
///   服务端用私钥做 PKCS#1 填充加密，客户端对每块做公钥指数
///   运算还原填充块，取 0x00 分隔后的内容；拼回后前 16 字节是
///   服务端随机 key，其余依次与派生 key（长度 12）异或、反转、
///   与本次请求随机 key 的派生 key（长度 4）异或，得到 JSON 明文。
enum M115Cipher {

    /// 115 固定 RSA 公钥模数（1024 位，指数 65537）。
    private static let modulusHex =
        "8686980c0f5a24c4b9d43020cd2c22703ff3f450756529058b1cf88f09b86021"
        + "36477198a6e2683149659bd122c33592fdb5ad47944ad1ea4d36c6b172aad633"
        + "8c3bb6ac6227502d010993ac967d1aef00f0c8e038de2e4d3bc2ec368af2e9f1"
        + "0a6f1eda4f7262f136420c07c331b871bf139f74f3010e3c4fe57df3afb71683"

    /// 异或派生用的固定种子表（gKts）。
    private static let xorKeySeed: [UInt8] = [
        0xf0, 0xe5, 0x69, 0xae, 0xbf, 0xdc, 0xbf, 0x8a,
        0x1a, 0x45, 0xe8, 0xbe, 0x7d, 0xa6, 0x73, 0xb8,
        0xde, 0x8f, 0xe7, 0xc4, 0x45, 0xda, 0x86, 0xc4,
        0x9b, 0x64, 0x8b, 0x14, 0x6a, 0xb4, 0xf1, 0xaa,
        0x38, 0x01, 0x35, 0x9e, 0x26, 0x69, 0x2c, 0x86,
        0x00, 0x6b, 0x4f, 0xa5, 0x36, 0x34, 0x62, 0xa6,
        0x2a, 0x96, 0x68, 0x18, 0xf2, 0x4a, 0xfd, 0xbd,
        0x6b, 0x97, 0x8f, 0x4d, 0x8f, 0x89, 0x13, 0xb7,
        0x6c, 0x8e, 0x93, 0xed, 0x0e, 0x0d, 0x48, 0x3e,
        0xd7, 0x2f, 0x88, 0xd8, 0xfe, 0xfe, 0x7e, 0x86,
        0x50, 0x95, 0x4f, 0xd1, 0xeb, 0x83, 0x26, 0x34,
        0xdb, 0x66, 0x7b, 0x9c, 0x7e, 0x9d, 0x7a, 0x81,
        0x32, 0xea, 0xb6, 0x33, 0xde, 0x3a, 0xa9, 0x59,
        0x34, 0x66, 0x3b, 0xaa, 0xba, 0x81, 0x60, 0x48,
        0xb9, 0xd5, 0x81, 0x9c, 0xf8, 0x6c, 0x84, 0x77,
        0xff, 0x54, 0x78, 0x26, 0x5f, 0xbe, 0xe8, 0x1e,
        0x36, 0x9f, 0x34, 0x80, 0x5c, 0x45, 0x2c, 0x9b,
        0x76, 0xd5, 0x1b, 0x8f, 0xcc, 0xc3, 0xb8, 0xf5,
    ]

    /// 加密时与明文异或的固定 client key（gKeyL）。
    private static let xorClientKey: [UInt8] = [
        0x78, 0x06, 0xad, 0x4c, 0x33, 0x86, 0x5d, 0x18, 0x4c, 0x01, 0x3f, 0x46,
    ]

    private static let keyLength = 128 // 1024 位

    /// 生成一次请求用的 16 字节随机 key（加密与解密必须用同一个）。
    static func generateKey() -> [UInt8] {
        var key = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, key.count, &key)
        return key
    }

    /// 加密请求明文，返回 Base64 字符串（表单参数 data）。
    static func encode(_ plain: Data, key: [UInt8]) -> String? {
        var body = [UInt8](plain)
        xorTransform(&body, key: deriveKey(seed: key, size: 4))
        body.reverse()
        xorTransform(&body, key: xorClientKey)
        let buffer = key + body
        guard let encrypted = rsaEncrypt(buffer) else { return nil }
        return encrypted.base64EncodedString()
    }

    /// 解密响应 data（Base64），返回 JSON 明文。
    static func decode(_ base64: String, key: [UInt8]) -> Data? {
        guard let cipher = Data(base64Encoded: base64),
              let decrypted = rsaPublicDecrypt([UInt8](cipher)),
              decrypted.count > 16 else { return nil }
        var output = Array(decrypted[16...])
        xorTransform(&output, key: deriveKey(seed: Array(decrypted[..<16]), size: 12))
        output.reverse()
        xorTransform(&output, key: deriveKey(seed: key, size: 4))
        return Data(output)
    }

    // MARK: - XOR

    private static func deriveKey(seed: [UInt8], size: Int) -> [UInt8] {
        var key = [UInt8](repeating: 0, count: size)
        for i in 0..<size {
            key[i] = (seed[i] &+ xorKeySeed[size * i]) ^ xorKeySeed[size * (size - i - 1)]
        }
        return key
    }

    private static func xorTransform(_ data: inout [UInt8], key: [UInt8]) {
        let mod = data.count % 4
        if mod > 0 {
            for i in 0..<mod {
                data[i] ^= key[i % key.count]
            }
        }
        for i in mod..<data.count {
            data[i] ^= key[(i - mod) % key.count]
        }
    }

    // MARK: - RSA

    private static func publicKey() -> SecKey? {
        // 构造 PKCS#1 RSAPublicKey DER：SEQUENCE { INTEGER modulus, INTEGER 65537 }
        guard let modulus = Data(hexString: modulusHex) else { return nil }
        func derLength(_ length: Int) -> [UInt8] {
            if length < 0x80 { return [UInt8(length)] }
            var bytes: [UInt8] = []
            var value = length
            while value > 0 {
                bytes.insert(UInt8(value & 0xff), at: 0)
                value >>= 8
            }
            return [0x80 | UInt8(bytes.count)] + bytes
        }
        func derInteger(_ bytes: [UInt8]) -> [UInt8] {
            var content = bytes
            if let first = content.first, first & 0x80 != 0 {
                content.insert(0, at: 0)
            }
            return [0x02] + derLength(content.count) + content
        }
        let content = derInteger([UInt8](modulus)) + derInteger([0x01, 0x00, 0x01])
        let der = Data([0x30] + derLength(content.count) + content)
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: 1024,
        ]
        return SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil)
    }

    /// 分块 RSA PKCS#1 v1.5 公钥加密（每块明文至多 117 字节）。
    private static func rsaEncrypt(_ input: [UInt8]) -> Data? {
        guard let key = publicKey() else { return nil }
        var output = Data()
        var offset = 0
        while offset < input.count {
            let size = min(keyLength - 11, input.count - offset)
            let chunk = Data(input[offset..<(offset + size)])
            guard let encrypted = SecKeyCreateEncryptedData(
                key, .rsaEncryptionPKCS1, chunk as CFData, nil) as Data? else { return nil }
            output.append(encrypted)
            offset += size
        }
        return output
    }

    /// 对每块密文做公钥指数运算，还原 PKCS#1 填充块后
    /// 取 0x00 分隔符之后的内容并拼接。
    ///
    /// 注意：不能用 SecKeyCreateEncryptedData(.rsaEncryptionRaw) 做
    /// 这一步——实测它对 128 字节整块做公钥指数运算不可靠（响应
    /// 解密失败），故改手写大整数模幂（见 BigUInt），与 115driver
    /// 的 big.Int.Exp(c, e, N) 完全等价。
    private static func rsaPublicDecrypt(_ input: [UInt8]) -> [UInt8]? {
        guard input.count % keyLength == 0,
              let modulusData = Data(hexString: modulusHex) else { return nil }
        let modulus = BigUInt(bigEndianBytes: [UInt8](modulusData))
        var output: [UInt8] = []
        var offset = 0
        while offset < input.count {
            let block = Array(input[offset..<(offset + keyLength)])
            let cipher = BigUInt(bigEndianBytes: block)
            // 指数 65537 = 2^16 + 1：平方 16 次再乘一次底数。
            let recovered = cipher.modPow65537(modulus: modulus)
            let bytes = recovered.bigEndianBytes(paddedTo: keyLength)
            // 填充块形如 00 01 FF...FF 00 明文；首字节 0x00 之后
            // 找分隔符 0x00（与 115driver 一致：跳过填充头两字节
            // 再找第一个 0x00，避免把首字节当分隔符取到填充内容）。
            guard bytes.count == keyLength,
                  let separator = bytes[2...].firstIndex(of: 0) else { return nil }
            output.append(contentsOf: bytes[(separator + 1)...])
            offset += keyLength
        }
        return output
    }
}

/// 最小大整数：[UInt32] 小端肢，仅实现模幂需要的比较/加/减/移位。
/// 模乘用倍加法（double-and-add），1024 位、指数 65537 时每块
/// 约 18 次模乘，运算量在毫秒级，播放取链场景足够。
private struct BigUInt: Comparable {
    /// 小端肢，已去除高位零肢；零为 [0]。
    private(set) var limbs: [UInt32]

    init(limbs: [UInt32]) {
        var trimmed = limbs
        while trimmed.count > 1, trimmed.last == 0 { trimmed.removeLast() }
        self.limbs = trimmed.isEmpty ? [0] : trimmed
    }

    init(bigEndianBytes bytes: [UInt8]) {
        var limbs: [UInt32] = []
        var index = bytes.count
        while index > 0 {
            var limb: UInt32 = 0
            for shift in stride(from: 0, to: 32, by: 8) {
                index -= 1
                if index < 0 { break }
                limb |= UInt32(bytes[index]) << UInt32(shift)
            }
            limbs.append(limb)
        }
        self.init(limbs: limbs)
    }

    var isZero: Bool { limbs == [0] }
    var isOdd: Bool { limbs[0] & 1 == 1 }

    static func == (lhs: BigUInt, rhs: BigUInt) -> Bool {
        lhs.limbs == rhs.limbs
    }

    static func < (lhs: BigUInt, rhs: BigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count {
            return lhs.limbs.count < rhs.limbs.count
        }
        for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) {
            if lhs.limbs[i] != rhs.limbs[i] {
                return lhs.limbs[i] < rhs.limbs[i]
            }
        }
        return false
    }

    static func + (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        var result: [UInt32] = []
        var carry: UInt64 = 0
        for i in 0..<max(lhs.limbs.count, rhs.limbs.count) {
            let a: UInt64 = i < lhs.limbs.count ? UInt64(lhs.limbs[i]) : 0
            let b: UInt64 = i < rhs.limbs.count ? UInt64(rhs.limbs[i]) : 0
            let sum = a + b + carry
            result.append(UInt32(truncatingIfNeeded: sum))
            carry = sum >> 32
        }
        if carry > 0 { result.append(UInt32(carry)) }
        return BigUInt(limbs: result)
    }

    /// 要求 lhs >= rhs。
    static func - (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        var result: [UInt32] = []
        var borrow: Int64 = 0
        for i in 0..<lhs.limbs.count {
            let a = Int64(lhs.limbs[i])
            let b: Int64 = i < rhs.limbs.count ? Int64(rhs.limbs[i]) : 0
            var diff = a - b - borrow
            if diff < 0 {
                diff += Int64(1) << 32
                borrow = 1
            } else {
                borrow = 0
            }
            result.append(UInt32(diff))
        }
        return BigUInt(limbs: result)
    }

    func shiftedRightByOne() -> BigUInt {
        var result = limbs
        var carry: UInt32 = 0
        for i in stride(from: result.count - 1, through: 0, by: -1) {
            let newCarry = result[i] & 1
            result[i] = (result[i] >> 1) | (carry << 31)
            carry = newCarry
        }
        return BigUInt(limbs: result)
    }

    /// (self + other) mod modulus，要求两者都小于 modulus。
    func addMod(_ other: BigUInt, modulus: BigUInt) -> BigUInt {
        let sum = self + other
        return sum >= modulus ? sum - modulus : sum
    }

    /// (self * other) mod modulus，要求两者都小于 modulus。
    /// 倍加法：逐位扫描 other，累加倍增的 self。
    func mulMod(_ other: BigUInt, modulus: BigUInt) -> BigUInt {
        var result = BigUInt(limbs: [0])
        var current = self
        var bits = other
        while !bits.isZero {
            if bits.isOdd {
                result = result.addMod(current, modulus: modulus)
            }
            bits = bits.shiftedRightByOne()
            if !bits.isZero {
                current = current.addMod(current, modulus: modulus)
            }
        }
        return result
    }

    /// self^65537 mod modulus（65537 = 2^16 + 1）。
    func modPow65537(modulus: BigUInt) -> BigUInt {
        // 密文块小于 2^1024、模数大于 2^1023，故至多减一次模数
        // 即可把底数约化到模数以内，满足 mulMod 的前提。
        var base = self
        if base >= modulus { base = base - modulus }
        var result = base
        for _ in 0..<16 {
            result = result.mulMod(result, modulus: modulus)
        }
        return result.mulMod(base, modulus: modulus)
    }

    /// 大端字节，左侧补零到指定长度。
    func bigEndianBytes(paddedTo length: Int) -> [UInt8] {
        var bytes: [UInt8] = []
        for limb in limbs.reversed() {
            bytes.append(UInt8(truncatingIfNeeded: limb >> 24))
            bytes.append(UInt8(truncatingIfNeeded: limb >> 16))
            bytes.append(UInt8(truncatingIfNeeded: limb >> 8))
            bytes.append(UInt8(truncatingIfNeeded: limb))
        }
        while bytes.count > length, bytes.first == 0 { bytes.removeFirst() }
        if bytes.count < length {
            bytes = [UInt8](repeating: 0, count: length - bytes.count) + bytes
        }
        return bytes
    }
}

private extension Data {
    init?(hexString: String) {
        let chars = Array(hexString)
        guard chars.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        var index = 0
        while index < chars.count {
            guard let byte = UInt8(String(chars[index...(index + 1)]), radix: 16) else {
                return nil
            }
            bytes.append(byte)
            index += 2
        }
        self = Data(bytes)
    }
}
