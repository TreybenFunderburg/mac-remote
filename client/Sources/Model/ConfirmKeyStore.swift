import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// The Face ID confirm key (plan 3.2) in its own Keychain item:
/// confirmKey = HKDF(pairing key, "cwb-confirm"), stored with
/// SecAccessControl(.biometryCurrentSet or .devicePasscode). Proofs for
/// high-risk actions and Move anyway are made only from this item, read with
/// the LAContext the user just passed Face ID (or the passcode) on. Adding the
/// item needs no Face ID; reading it does.
enum ConfirmKeyStore {
    static let service = "winremote.confirm"

    /// The item's access rule: Face ID with the fingers/face enrolled now, or
    /// the device passcode. The item never leaves this device.
    static func accessControl() -> SecAccessControl? {
        SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                        [.biometryCurrentSet, .or, .devicePasscode], nil)
    }

    /// One item per pairing. The account name is a hash of the pairing key,
    /// never the key.
    static func account(pairingKey: Data) -> String {
        "confirm." + SHA256.hash(data: pairingKey).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Stores the key for this pairing if it is not there yet.
    @discardableResult
    static func ensure(pairingKey: Data) -> Bool {
        let acct = account(pairingKey: pairingKey)
        if exists(acct) { return true }
        guard let access = accessControl() else { return false }
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: acct,
            kSecValueData as String: ConfirmProof.deriveKey(pairingKey: pairingKey),
            kSecAttrAccessControl as String: access,
        ]
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    /// True if the item is there. Never prompts.
    static func exists(_ acct: String) -> Bool {
        let ctx = LAContext()
        ctx.interactionNotAllowed = true
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: acct,
            kSecReturnAttributes as String: true,
            kSecUseAuthenticationContext as String: ctx,
        ]
        let st = SecItemCopyMatching(q as CFDictionary, nil)
        return st == errSecSuccess || st == errSecInteractionNotAllowed
    }

    /// The key, read with `context`. A context that already passed Face ID
    /// for this item's rule (LocalAuthGate) reads it without a second prompt;
    /// any other asks for Face ID here. Nil if Face ID or the passcode was not
    /// given, or the item can't be made (no device passcode). Call off the
    /// main thread: the Keychain may wait for the user.
    static func load(pairingKey: Data, context: LAContext, reason: String) -> Data? {
        guard ensure(pairingKey: pairingKey) else { return nil }
        context.localizedReason = reason
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(pairingKey: pairingKey),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data, data.count == 32 else { return nil }
        return data
    }
}

/// Face ID results waiting for the host's nonce, by request id. The gate puts
/// the confirmed LAContext here; the proof takes it (once) to read the key.
@MainActor
enum ConfirmAuthorizations {
    private static var contexts: [String: (LAContext, Date)] = [:]
    /// How long a Face ID result can wait for its nonce (the host's nonce lives 90 s).
    static let lifetime: TimeInterval = 90

    static func put(_ requestId: String, _ context: LAContext) {
        let now = Date()
        contexts = contexts.filter { now.timeIntervalSince($0.value.1) < lifetime }
        contexts[requestId] = (context, now)
    }

    static func take(_ requestId: String) -> LAContext? {
        guard let (ctx, at) = contexts.removeValue(forKey: requestId), Date().timeIntervalSince(at) < lifetime else { return nil }
        return ctx
    }
}
