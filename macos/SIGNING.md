# Local Free Dive signing

The Swift host is packaged as `FreeDive.app` with the identifier `org.freedive.FreeDive` and macOS 14 minimum. Debug and release use the same metadata, hardened runtime and microphone entitlement. The host currently runs a scaffold and exits. Packaging alone cannot exercise protected features.

macOS checks the app's [designated requirement](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements) when recognizing a signed build. Keep the signer, identifier and launch location consistent for local tests. A different distribution certificate can change the requirement. The [audio input entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.device.audio-input) allows a hardened app to use audio input when the user gives permission. It does not grant microphone access by itself.

## Select a local identity

1. Use an Apple Development identity for your team. If you need one, sign into Xcode, select your team under Settings → Accounts, open Manage Certificates and add Apple Development. Keep the private key in your login Keychain. Each contributor selects their own identity.
2. Run `scripts/setup-dev-cert.sh --list`. Choose the 40-character fingerprint of a valid code-signing identity you intend to use for Free Dive. If the certificate is missing from the list, check for a matching private key, expiry and trust in Keychain Access.
3. Run `scripts/setup-dev-cert.sh YOUR_FINGERPRINT`. Only the public fingerprint is stored in the ignored `macos/.build/dev-signing-identity` file. Reselect after deleting that folder. Set `FREE_DIVE_SIGNING_IDENTITY` for a one-off override. An invalid selection stops the build.

Never commit a private key, certificate export, signing password or provisioning credentials. These scripts do not create certificates, modify trust, or change privacy settings.

## Build and inspect

Run from the repository root. Quit any previous build before replacing it.

```sh
app=$(scripts/build-mac-app.sh debug)
codesign -d -r- "$app"
"$app/Contents/MacOS/FreeDiveMacHost" --smoke-check
app=$(scripts/build-mac-app.sh release)
codesign -d -r- "$app"
open "$app"
```

Both configurations replace `macos/.build/signed/FreeDive.app` only after signature verification. This is local development packaging. Release selects compiler optimization. Developer ID distribution and notarization belong to CHA-30.

For a packaging check without a certificate, run `macos/Tests/bundle.sh`. It builds both configurations with explicit ad hoc signatures under `macos/.build/package-test` and verifies the identifier, executable, entitlements and smoke check. Do not grant this test copy privacy access. The mock path remains available through `cargo run --locked -p fd-daemon`.

## Permission persistence after CHA-10

Use the signed app via `open "$app"` once the host can request the relevant permissions. Launching the binary from a terminal can attribute permissions to a different process.

1. Start a synthetic test session, grant only the requested permissions and verify actual microphone samples, a permitted window frame and an Accessibility read against the fixture. Record macOS version, signer's public fingerprint and the designated requirement locally.
2. Quit, rebuild debug after a source change and relaunch from the same path. Repeat with release. For each run record whether each capability worked, prompted again or was denied. A matching bundle ID alone is insufficient evidence.
3. If a grant is denied, open System Settings → Privacy & Security and inspect Microphone, Screen & System Audio Recording and Accessibility. Enable only the intended Free Dive app, quit and reopen it. If the wrong copy appears, check the path and signing requirement before granting access again. Avoid system-wide permission resets.
4. Verify the mock runner while grants are denied. Keep the Linear persistence check open until the observations are recorded.
