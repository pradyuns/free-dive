import Carbon
import Network
import Security
import Foundation

@MainActor
func checkSetup() {
    let suite = "SetupDemoTests." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    let vault = MemoryKeys()
    let session = Setup(store: store, keys: vault)
    precondition(session.page == .provider && session.provider == .chatGPT)
    precondition(!session.storeKey("not-a-chatgpt-login"))
    session.choose(.openRouter)
    checkSignIn()
    checkIdentity()
    session.grantRequired()
    session.save()
    precondition(!session.configured)
    precondition(!session.storeKey("   "))
    vault.fail = true
    precondition(!session.storeKey("test-only"))
    precondition(!session.configured && session.keyError)
    vault.fail = false
    precondition(session.storeKey("fixture-original"))
    precondition(session.storeKey("fixture-replaced"))
    precondition(vault.values[session.provider] == "fixture-replaced")
    precondition(!String(describing: store.dictionaryRepresentation()).contains("fixture-"))
    precondition(session.settings && !session.running && !session.voice)
    precondition(session.surface == .setup)
    session.press()
    session.grantRequired()
    session.save()
    session.press() // repeat from the blocked hold
    precondition(!session.running && !session.available.contains(.microphone))
    session.release()
    session.press()
    precondition(session.mode == .quick && !session.microphoneOn && session.scope == .mail)
    session.press()
    session.release()
    precondition(!session.running)
    session.start()
    let first = session.id
    session.press()
    session.release()
    precondition(session.mode == .continuous && session.id == first)
    session.focus(.notes)
    precondition(session.scope == .notes && session.mode == .continuous && session.id != first)
    session.stop()
    session.openSettings()
    session.setVoice(true)
    precondition(!session.running && session.missing == [.microphone])
    session.grantRequired()
    precondition(session.disclosure.contains("audio"))
    session.choose(.anthropic)
    precondition(!session.hasKey)
    precondition(session.storeKey("fixture-second"))
    precondition(session.disclosure.contains("transcript") && !session.disclosure.contains("audio"))
    session.save()
    session.start()
    precondition(session.microphoneOn)
    let reopened = Setup(store: store, keys: vault)
    precondition(reopened.page == .home)
    precondition(!reopened.running && !reopened.settings && reopened.voice && reopened.provider == .anthropic)
    precondition(reopened.surface == .idle)
    reopened.openSettings()
    reopened.setVoice(false)
    reopened.cancelSettings()
    precondition(reopened.surface == .idle && reopened.voice)
    reopened.start()
    precondition(reopened.surface == .active)
    reopened.stop()
    precondition(reopened.surface == .idle)
    reopened.press()
    precondition(reopened.microphoneOn && reopened.surface == .active)
    reopened.stop()
    reopened.press()
    precondition(!reopened.running)
    reopened.release()
    reopened.press()
    precondition(reopened.mode == .quick)
    reopened.release()
    session.receive(costMicros: 12500, session: session.id)
    precondition(session.cost == 12500)
    session.receive(costMicros: nil, session: session.id)
    precondition(session.cost == nil)
    for issue in Health.allCases {
        let old = session.id
        session.simulate(issue)
        precondition(session.surface == .recovery)
        precondition(!session.running && !session.microphoneOn && session.id != old)
        session.start()
        precondition(!session.running)
        session.clear(issue)
        precondition(!session.running && session.ready)
        session.start()
        precondition(session.running && session.id != old)
        session.receive(costMicros: 90000, session: old)
        precondition(session.cost == nil)
    }
    session.simulate(.monitor)
    session.simulate(.privacy)
    session.clear(.monitor)
    session.start()
    precondition(!session.running && session.issue == .privacy)
    session.clear(.privacy)
    precondition(!session.running)
    session.start()
    session.focus(nil)
    precondition(!session.running && !session.ready)
    session.focus(.mail)
    precondition(!session.running)
    session.start()
    session.stop()
    precondition(!session.running && session.cost == nil && !session.microphoneOn)
    session.openSettings()
    session.removeKey()
    precondition(!session.hasKey && !session.ready)
    precondition(Setup(store: store, keys: vault).settings)
    precondition(vault.values[.openRouter] == "fixture-replaced")
    print("One-time setup, shortcut, continuous use, scope, recovery and cost checks passed.")
}

/// Send Carbon notifications directly to this app. No system keyboard events.
@MainActor
func checkShortcut() {
    let state = Setup(keys: MemoryKeys())
    state.choose(.openAI)
    precondition(state.storeKey("test-only"))
    state.grantRequired()
    state.save()
    let shortcut = Shortcut()
    guard shortcut.install(for: state) else {
        print("Shortcut unavailable. Check for a conflicting binding.")
        exit(1)
    }
    defer { shortcut.uninstall() }
    func notify(_ kind: Int) {
        var event: EventRef?
        precondition(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kind),
                                 GetCurrentEventTime(), 0, &event) == noErr)
        defer { ReleaseEvent(event) }
        var key = EventHotKeyID(signature: 0x4644444D, id: 1)
        precondition(SetEventParameter(event, EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &key) == noErr)
        precondition(SendEventToEventTarget(event, GetApplicationEventTarget()) == noErr)
    }
    notify(kEventHotKeyPressed)
    precondition(state.mode == .quick)
    notify(kEventHotKeyReleased)
    precondition(!state.running)
    state.start()
    notify(kEventHotKeyPressed)
    notify(kEventHotKeyReleased)
    precondition(state.mode == .continuous)
    state.stop()
    print("Registered shortcut and verified app-local Carbon press and release.")
}

func checkSignIn() {
    let path = "/auth/callback?state=test&client_id=issued&code=code"
    func parse(_ input: String, client: String = ChatGPTLogin.initial) -> String? {
        try? ChatGPTLogin.callback(input, state: "test", client: client).1
    }
    precondition(parse(path) == "issued")
    precondition(parse(path, client: "different") == nil)
    precondition(parse(path + "&state=test") == nil)
    precondition(parse(path + "&error=access_denied") == nil)
    precondition(parse(path.replacingOccurrences(of: "test", with: "wrong")) == nil)
    precondition(parse("/auth/callback?code=a&state=test") == nil)
    precondition(parse("/auth/callback?code=a&state=test", client: "known") == "known")
}

@MainActor
func checkLocal() async throws {
    let keys = KeychainKeys(service: "org.freedive.check." + UUID().uuidString)
    defer { _ = keys.remove(.openAI) }
    precondition(keys.write("fixture-one", for: .openAI))
    precondition(keys.contains(.openAI) && !keys.contains(.anthropic))
    precondition(keys.write("fixture-two", for: .openAI))
    precondition(keys.remove(.openAI) && !keys.contains(.openAI))
    print("Temporary Keychain add, replace, isolation and removal passed.")
}

@MainActor
func checkLoginStorage() async throws {
    let suite = "LoginTests." + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    let keys = MemoryKeys()
    let setup = Setup(store: store, keys: keys)
    let credential = ChatGPTLogin.Credential(record: "synthetic", client: "issued", subject: "fixture")
    keys.fail = true
    try setup.saveLogin(credential)
    precondition(setup.keyError && !setup.hasKey)
    keys.fail = false
    let cancelled = Task { @MainActor in try setup.saveLogin(credential) }
    cancelled.cancel()
    do { try await cancelled.value; preconditionFailure() } catch is CancellationError {}
    precondition(!keys.contains(.chatGPT))
    precondition(store.string(forKey: "fd.oauth.client") == nil && store.string(forKey: "fd.oauth.subject") == nil)
    try setup.saveLogin(credential)
    precondition(keys.values[.chatGPT] == "synthetic" && setup.hasKey)
    precondition(store.string(forKey: "fd.oauth.client") == "issued" && store.string(forKey: "fd.oauth.subject") == "fixture")
    precondition(keys.remove(.chatGPT))
    let stale = Setup(store: store, keys: keys)
    precondition(stale.canDisconnectSavedAccount)
    keys.fail = true
    stale.removeKey()
    precondition(stale.canDisconnectSavedAccount && stale.keyError)
    keys.fail = false
    stale.removeKey()
    precondition(!stale.canDisconnectSavedAccount && !stale.keyError)
    precondition(store.string(forKey: "fd.oauth.client") == nil && store.string(forKey: "fd.oauth.subject") == nil)
    print("Login storage, cancellation and saved account recovery passed.")
}

@MainActor
func checkLoopback() async throws {
    let loop = try Loopback(state: "fixture", readTimeout: .seconds(1))
    defer { loop.close() }
    let url = try await loop.start()
    precondition(url.hasPrefix("http://127.0.0.1:"))
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    func request(_ query: String, status: Int) async throws {
        let request = URLRequest(url: URL(string: url + "?" + query)!, timeoutInterval: 4)
        let (_, response) = try await session.data(for: request)
        precondition((response as? HTTPURLResponse)?.statusCode == status)
    }
    for _ in 0..<4 {
        for query in ["code=a", "state=other", "state=fixture&state=other"] {
            try await request(query, status: 400)
        }
    }
    let port = NWEndpoint.Port(rawValue: UInt16(URL(string: url)!.port!))!
    var idle = [NWConnection]()
    defer { for connection in idle { connection.cancel() } }
    for _ in 0..<8 {
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        idle.append(connection)
        connection.start(queue: .main)
        await withCheckedContinuation { continuation in
            connection.send(content: Data("GET /auth/callback?".utf8), completion: .contentProcessed { error in
                precondition(error == nil)
                continuation.resume()
            })
        }
    }
    try await Task.sleep(for: .milliseconds(1500))
    for query in ["state=fixture&code=ok", "state=fixture&error=access_denied"] {
        try await request(query, status: 200)
        let path = try await loop.receive()
        precondition(path == "/auth/callback?" + query)
    }
    print("Loopback connection retirement, read timeout and callback state routing passed.")
}

// Generate an ephemeral signing key so the real JWT verifier runs without a login.
func checkIdentity() {
    func encode(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary
    let key = SecKeyCreateRandomKey(attributes, nil)!
    let publicBytes = SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(key)!, nil)! as Data
    // Security exports RSA-2048 with e=65537 as a PKCS#1 DER sequence.
    precondition(publicBytes.count == 270 && publicBytes.suffix(5) == Data([2, 3, 1, 0, 1]))
    let jwk = ChatGPTLogin.JWK(kty: "RSA", kid: "test", n: encode(publicBytes.subdata(in: 9..<265)), e: "AQAB")
    let keys = ChatGPTLogin.KeySet(keys: [jwk])
    func token(_ expiry: Int) -> String {
        let header = encode(Data(#"{"alg":"RS256","kid":"test"}"#.utf8))
        let payload = encode(Data("""
        {"iss":"https://auth.openai.com","aud":"issued","nonce":"expected","exp":\(expiry),"sub":"fixture"}
        """.utf8))
        let signed = header + "." + payload
        let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(signed.utf8) as CFData, nil)!
        return signed + "." + encode(signature as Data)
    }
    let valid = token(Int(Date().timeIntervalSince1970) + 60)
    func accepts(_ jwt: String, client: String = "issued", nonce: String = "expected") -> Bool {
        (try? ChatGPTLogin.verify(jwt, keys: keys, client: client, nonce: nonce).sub) == "fixture"
    }
    precondition(accepts(valid))
    precondition(!accepts(valid, client: "other") && !accepts(valid, nonce: "other"))
    precondition(!accepts(token(1)) && !accepts(valid + "AA"))
}
