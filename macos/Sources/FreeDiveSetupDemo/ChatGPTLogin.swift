import AppKit
import CryptoKit
import Network
import Security

enum LoginFailure: Error { case invalid, noPlan }

private extension Data {
    var url64: String {
        base64EncodedString().replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "")
    }
    init(url64: String) throws {
        let base = url64.replacingOccurrences(of: "_", with: "/").replacingOccurrences(of: "-", with: "+")
        guard let decoded = Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4))
        else { throw LoginFailure.invalid }
        self = decoded
    }
}

// Never forward authorization codes, verifiers or tokens to a redirect target.
private final class DirectOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

/// Open-source public client flow. https://developers.openai.com/siwc/token-sharing-open-source/sign-in
enum ChatGPTLogin {
    static let issuer = "https://auth.openai.com"
    static let resource = "https://api.openai.com/v1"
    static let initial = "dynamic_agent_client"
    static let plan = "chatgpt.tokens.use.direct"

    static func callback(_ path: String, state: String, client: String) throws -> (String, String) {
        guard let url = URLComponents(string: path), url.scheme == nil, url.host == nil,
              url.path == "/auth/callback", url.fragment == nil else { throw LoginFailure.invalid }
        var fields = [String: String]()
        for item in url.queryItems ?? [] {
            guard let value = item.value, fields[item.name] == nil else { throw LoginFailure.invalid }
            fields[item.name] = value
        }
        let issued = fields["client_id"] ?? client
        guard fields["state"] == state, fields["error"] == nil, let code = fields["code"], !code.isEmpty,
              !issued.isEmpty, issued != initial, client == initial || client == issued else { throw LoginFailure.invalid }
        return (code, issued)
    }

    private static func form(_ values: [String: String]) -> String {
        var parts = URLComponents()
        parts.queryItems = values.map { URLQueryItem(name: $0.key, value: $0.value) }
        return (parts.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
    }

    private static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else { throw LoginFailure.invalid }
        return Data(bytes).url64
    }

    struct Credential {
        let record, client, subject: String
    }

    @MainActor
    static func connect(defaults: UserDefaults) async throws -> Credential {
        let host = defaults.string(forKey: "fd.oauth.host") ?? "urn:uuid:" + UUID().uuidString.lowercased()
        defaults.set(host, forKey: "fd.oauth.host")
        let client = defaults.string(forKey: "fd.oauth.client") ?? initial
        let verifier = try random(), state = try random(), nonce = try random()
        let callbackServer = try Loopback(state: state)
        defer { callbackServer.close() }
        let redirect = try await callbackServer.start()
        var params = ["client_id": client, "ext_agent_host_id": host, "redirect_uri": redirect,
                      "response_type": "code", "resource": resource, "state": state, "nonce": nonce,
                      "scope": "openid profile email offline_access resource.invoke " + plan,
                      "code_challenge_method": "S256",
                      "code_challenge": Data(SHA256.hash(data: Data(verifier.utf8))).url64]
        if client == initial { params["agent_name_hint"] = "Free Dive" }
        guard let url = URL(string: issuer + "/api/accounts/authorize?" + form(params)),
              NSWorkspace.shared.open(url) else { throw LoginFailure.invalid }
        let path = try await callbackServer.receive()
        let (code, issued) = try callback(path, state: state, client: client)
        var request = URLRequest(url: URL(string: issuer + "/api/accounts/oauth/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form(["client_id": issued, "redirect_uri": redirect,
            "resource": resource, "grant_type": "authorization_code", "code": code,
            "code_verifier": verifier]).utf8)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config, delegate: DirectOnly(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let tokens = try JSONDecoder().decode(Tokens.self, from: await fetch(request, session))
        guard tokens.scope.split(separator: " ").contains(Substring(plan)) else { throw LoginFailure.noPlan }
        let jwks = URLRequest(url: URL(string: issuer + "/.well-known/jwks.json")!)
        let keys = try JSONDecoder().decode(KeySet.self, from: await fetch(jwks, session))
        let identity = try verify(tokens.id_token, keys: keys, client: issued, nonce: nonce)
        guard client == initial || defaults.string(forKey: "fd.oauth.subject") == identity.sub,
              !tokens.access_token.isEmpty, tokens.expires_in > 0 else { throw LoginFailure.invalid }
        let record = Record(tokens: tokens, subject: identity.sub, client: issued, host: host, saved: Date())
        let data = try JSONEncoder().encode(record)
        return Credential(record: String(decoding: data, as: UTF8.self), client: issued, subject: identity.sub)
    }

    private static func fetch(_ request: URLRequest, _ session: URLSession) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw LoginFailure.invalid }
        return data
    }

    private struct Tokens: Codable {
        let id_token, access_token, scope, token_type: String
        let refresh_token: String?
        let expires_in: Int
    }
    private struct Record: Codable {
        let tokens: Tokens
        let subject, client, host: String
        let saved: Date
    }
    struct JWK: Decodable { let kty, kid: String; let n, e: String? }
    struct KeySet: Decodable { let keys: [JWK] }
    struct Header: Decodable { let alg, kid: String }
    struct Claims: Decodable { let iss, sub, aud, nonce: String; let exp: Double }

    static func verify(_ jwt: String, keys: KeySet, client: String, nonce: String) throws -> Claims {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3 else { throw LoginFailure.invalid }
        let header = try JSONDecoder().decode(Header.self, from: Data(url64: parts[0]))
        guard header.alg == "RS256", let key = keys.keys.first(where: { $0.kid == header.kid && $0.kty == "RSA" }),
              let n = key.n, let e = key.e else { throw LoginFailure.invalid }
        // Security.framework imports PKCS#1 public keys as a sequence of positive integers.
        func der(_ tag: UInt8, _ bytes: Data) -> Data {
            let count = bytes.count
            let length: [UInt8] = count < 128 ? [UInt8(count)] : count < 256 ?
                [129, UInt8(count)] : [130, UInt8(count >> 8), UInt8(count & 255)]
            return Data([tag] + length) + bytes
        }
        func integer(_ value: String) throws -> Data {
            let bytes = try Data(url64: value)
            guard let first = bytes.first, bytes.count <= 1024 else { throw LoginFailure.invalid }
            return der(2, first >= 128 ? Data([0]) + bytes : bytes)
        }
        let data = try der(48, integer(n) + integer(e))
        let attrs = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        let signed = Data((parts[0] + "." + parts[1]).utf8)
        guard let publicKey = SecKeyCreateWithData(data as CFData, attrs, nil),
              SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, signed as CFData,
                                    try Data(url64: parts[2]) as CFData, nil) else { throw LoginFailure.invalid }
        let claims = try JSONDecoder().decode(Claims.self, from: Data(url64: parts[1]))
        guard claims.iss == issuer, claims.aud == client, claims.nonce == nonce, !claims.sub.isEmpty,
              claims.exp > Date().timeIntervalSince1970 else { throw LoginFailure.invalid }
        return claims
    }
}
