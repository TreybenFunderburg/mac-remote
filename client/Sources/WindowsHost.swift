import Foundation
import Network
import CryptoKit
import Security

/// Protocol v2, used by the Windows host (host-win/). See
/// PLAN-windows-ipad-iphone.md section 1.6 and host-win/Shared/Pairing.cs.
///
/// Pairing link: mrw2://<host>:<port>?k=<base32 32-byte key>&pin=<hex sha256 of the cert's SPKI>
/// TLS 1.3 with the host's self-signed certificate pinned, then:
///   host -> authChallenge [u8 2][32-byte nonce]
///   client -> hello [u8 2][HMAC-SHA256(key, "mrw2" || nonce || pin)][u32 clientCaps]
/// The link holds the key, so it lives in the Keychain, never in UserDefaults.
struct PairingLink: Equatable {
    var host: String
    var port: UInt16
    var key: Data
    var pin: Data
    /// Which machine wrote the link: "mac" for the Mac host (host-mac/), nil
    /// for the Windows host, whose links have no `os`.
    var os: String?

    init?(_ text: String) {
        guard let c = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              c.scheme == "mrw2", let host = c.host, !host.isEmpty,
              let k = c.queryItems?.first(where: { $0.name == "k" })?.value,
              let p = c.queryItems?.first(where: { $0.name == "pin" })?.value,
              let key = Base32.decode(k), key.count == 32,
              let pin = Data(hex: p), pin.count == 32
        else { return nil }
        self.host = host
        self.port = UInt16(c.port ?? Int(defaultPort))
        self.key = key
        self.pin = pin
        self.os = c.queryItems?.first(where: { $0.name == "os" })?.value
    }

    /// The hello payload answering an authChallenge. `caps`: hello's u32
    /// clientCaps (ClientCaps.control for a control channel).
    func helloPayload(challenge: Data, caps: UInt32 = 0) -> Data? {
        guard challenge.count >= 33, challenge.u8(0) == 2 else { return nil }
        let nonce = challenge.subdata(in: (challenge.startIndex + 1)..<(challenge.startIndex + 33))
        var message = Data("mrw2".utf8)
        message.append(nonce)
        message.append(pin)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key))
        var out = Data([2])
        out.append(Data(mac))
        out.append(Data.from(u32: caps))
        return out
    }

    /// TLS 1.3 only, and the server certificate must match the pin. The verify
    /// block replaces the system's chain evaluation: the cert is self-signed,
    /// and the pin is the whole trust decision.
    func tlsOptions(queue: DispatchQueue) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let sec = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv13)
        let expected = pin
        sec_protocol_options_set_verify_block(sec, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            complete(PairingLink.spkiSHA256(secTrust) == expected)
        }, queue)
        return options
    }

    /// DER SubjectPublicKeyInfo header for an uncompressed P-256 key; the host
    /// only issues P-256 certificates.
    private static let p256SpkiHeader = Data([
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
        0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
    ])

    static func spkiSHA256(_ trust: SecTrust) -> Data? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first,
              let key = SecCertificateCopyKey(leaf),
              let attrs = SecKeyCopyAttributes(key) as? [CFString: Any],
              (attrs[kSecAttrKeyType] as? String) == (kSecAttrKeyTypeECSECPrimeRandom as String),
              (attrs[kSecAttrKeySizeInBits] as? Int) == 256,
              let raw = SecKeyCopyExternalRepresentation(key, nil) as Data?,
              raw.count == 65
        else { return nil }
        return Data(SHA256.hash(data: p256SpkiHeader + raw))
    }
}

enum Base32 {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    static func decode(_ text: String) -> Data? {
        var out = Data()
        var buffer = 0, bits = 0
        for ch in text.uppercased() where ch != "=" {
            guard let v = alphabet.firstIndex(of: ch) else { return nil }
            buffer = (buffer << 5) | v
            bits += 5
            if bits >= 8 {
                out.append(UInt8(truncatingIfNeeded: buffer >> (bits - 8)))
                bits -= 8
            }
            buffer &= (1 << bits) - 1
        }
        return out
    }
}

extension Data {
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var out = Data(capacity: hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        self = out
    }
}

/// The Windows pairing link, in the Keychain (it grants control of the PC).
enum WindowsPairingStore {
    private static let account = "winremote.pairing"

    static func save(_ link: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = Data(link.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
