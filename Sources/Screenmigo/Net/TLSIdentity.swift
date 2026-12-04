import Foundation
import CryptoKit
import Network
import Security
import ScreenmigoPrivate

/// Creates (once) and loads a self-signed certificate so tablets can use HTTPS.
/// A secure context unlocks hardware H.264 decoding (WebCodecs) and Screen Wake Lock in browsers.
/// The key never enters the keychain: it lives in ~/Library/Application Support/Screenmigo/tls.
enum TLSIdentityProvider {
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Screenmigo/tls", isDirectory: true)
    }

    static func makeTLSOptions() -> NWProtocolTLS.Options? {
        guard let identity = loadOrCreateIdentity(), let secIdentity = sec_identity_create(identity) else { return nil }
        let options = NWProtocolTLS.Options()
        let sec = options.securityProtocolOptions
        sec_protocol_options_set_local_identity(sec, secIdentity)
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        sec_protocol_options_add_tls_application_protocol(sec, "http/1.1")
        return options
    }

    static func loadOrCreateIdentity() -> SecIdentity? {
        let keyURL = directory.appendingPathComponent("key.x963")
        let certURL = directory.appendingPathComponent("cert.der")
        if let key = try? Data(contentsOf: keyURL), let cert = try? Data(contentsOf: certURL),
           let identity = makeIdentity(keyX963: key, certificateDER: cert) {
            return identity
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let key = P256.Signing.PrivateKey()
            let certificate = try makeCertificate(key: key)
            try key.x963Representation.write(to: keyURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
            try certificate.write(to: certURL, options: .atomic)
            Log.info("Created a self-signed HTTPS certificate")
            return makeIdentity(keyX963: key.x963Representation, certificateDER: certificate)
        } catch {
            Log.error("Couldn't create the HTTPS certificate: \(error)")
            return nil
        }
    }

    private static func makeIdentity(keyX963: Data, certificateDER: Data) -> SecIdentity? {
        guard let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData) else { return nil }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 256,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(keyX963 as CFData, attributes as CFDictionary, &error) else { return nil }
        return SMCreateIdentity(certificate, key)
    }

    private static func makeCertificate(key: P256.Signing.PrivateKey) throws -> Data {
        let computer = String(NetworkInfo.computerName.prefix(40))
        let name = DER.sequence([
            DER.set([DER.sequence([DER.oid("2.5.4.3"), DER.utf8String("Screenmigo on \(computer)")])]),
            DER.set([DER.sequence([DER.oid("2.5.4.10"), DER.utf8String("Screenmigo")])]),
        ])

        var serial = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, serial.count, &serial)
        serial[0] = (serial[0] & 0x7F) | 0x01

        let now = Date()
        let validity = DER.sequence([
            DER.time(now.addingTimeInterval(-86_400)),
            DER.time(now.addingTimeInterval(86_400 * 3650)),
        ])
        let publicKeyInfo = DER.sequence([
            DER.sequence([DER.oid("1.2.840.10045.2.1"), DER.oid("1.2.840.10045.3.1.7")]),
            DER.bitString(key.publicKey.x963Representation),
        ])

        var altNames: [Data] = [DER.contextPrimitive(2, Data("localhost".utf8))]
        if let host = NetworkInfo.localHostName {
            altNames.append(DER.contextPrimitive(2, Data("\(host).local".utf8)))
        }
        altNames.append(DER.contextPrimitive(7, Data([127, 0, 0, 1])))
        for address in NetworkInfo.ipv4Addresses() {
            let octets = address.ip.split(separator: ".").compactMap { UInt8($0) }
            if octets.count == 4 { altNames.append(DER.contextPrimitive(7, Data(octets))) }
        }

        let extensions = DER.sequence([
            // basicConstraints (critical): not a CA
            DER.sequence([DER.oid("2.5.29.19"), DER.boolean(true), DER.octetString(DER.sequence([]))]),
            // keyUsage (critical): digitalSignature
            DER.sequence([DER.oid("2.5.29.15"), DER.boolean(true), DER.octetString(DER.tlv(0x03, Data([0x07, 0x80])))]),
            // extendedKeyUsage: serverAuth
            DER.sequence([DER.oid("2.5.29.37"), DER.octetString(DER.sequence([DER.oid("1.3.6.1.5.5.7.3.1")]))]),
            // subjectAltName
            DER.sequence([DER.oid("2.5.29.17"), DER.octetString(DER.sequence(altNames))]),
        ])

        let signatureAlgorithm = DER.sequence([DER.oid("1.2.840.10045.4.3.2")]) // ecdsa-with-SHA256
        let tbsCertificate = DER.sequence([
            DER.contextConstructed(0, DER.integer([2])), // v3
            DER.integer(serial),
            signatureAlgorithm,
            name,
            validity,
            name,
            publicKeyInfo,
            DER.contextConstructed(3, extensions),
        ])
        let signature = try key.signature(for: tbsCertificate).derRepresentation
        return DER.sequence([tbsCertificate, signatureAlgorithm, DER.bitString(signature)])
    }
}

/// Just enough ASN.1 DER to build an X.509 certificate.
enum DER {
    static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        out.append(length(content.count))
        out.append(content)
        return out
    }

    static func length(_ n: Int) -> Data {
        if n < 0x80 { return Data([UInt8(n)]) }
        var bytes: [UInt8] = []
        var value = n
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    static func sequence(_ items: [Data]) -> Data { tlv(0x30, items.reduce(into: Data()) { $0.append($1) }) }
    static func set(_ items: [Data]) -> Data { tlv(0x31, items.reduce(into: Data()) { $0.append($1) }) }
    static func boolean(_ value: Bool) -> Data { tlv(0x01, Data([value ? 0xFF : 0x00])) }
    static func octetString(_ content: Data) -> Data { tlv(0x04, content) }
    static func bitString(_ content: Data) -> Data { tlv(0x03, Data([0x00]) + content) }
    static func utf8String(_ string: String) -> Data { tlv(0x0C, Data(string.utf8)) }
    static func contextConstructed(_ tag: UInt8, _ content: Data) -> Data { tlv(0xA0 | tag, content) }
    static func contextPrimitive(_ tag: UInt8, _ content: Data) -> Data { tlv(0x80 | tag, content) }

    static func integer(_ bytes: [UInt8]) -> Data {
        var value = Array(bytes.drop(while: { $0 == 0 }))
        if value.isEmpty { value = [0] }
        if value[0] & 0x80 != 0 { value.insert(0, at: 0) }
        return tlv(0x02, Data(value))
    }

    static func oid(_ dotted: String) -> Data {
        let arcs = dotted.split(separator: ".").compactMap { UInt64($0) }
        var body = Data([UInt8(arcs[0] * 40 + arcs[1])])
        for arc in arcs.dropFirst(2) {
            var chunk: [UInt8] = [UInt8(arc & 0x7F)]
            var value = arc >> 7
            while value > 0 {
                chunk.insert(UInt8(value & 0x7F) | 0x80, at: 0)
                value >>= 7
            }
            body.append(contentsOf: chunk)
        }
        return tlv(0x06, body)
    }

    static func time(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        if calendar.component(.year, from: date) < 2050 {
            formatter.dateFormat = "yyMMddHHmmss'Z'"
            return tlv(0x17, Data(formatter.string(from: date).utf8)) // UTCTime
        }
        formatter.dateFormat = "yyyyMMddHHmmss'Z'"
        return tlv(0x18, Data(formatter.string(from: date).utf8)) // GeneralizedTime
    }
}
