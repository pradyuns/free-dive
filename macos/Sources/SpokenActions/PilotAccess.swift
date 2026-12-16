import AppKit
import ApplicationServices
import AVFoundation
import Speech
import SwiftUI

/// Status queries only. No capture, events, downloads or permission requests.
struct PilotAccess: Sendable {
    enum Status: String, Sendable {
        case ready = "Ready"
        case needsPermission = "Permission needed"
        case denied = "Access off"
        case unopened = "Open the app to check"
        case unavailable = "Unavailable"
        case unknown = "Couldn’t check"
    }

    let microphone: Status
    let dictation: Status
    let accessibility: Status
    let recording: Status
    let notes: Status
    let editor: Status

    var rows: [(String, Status)] {
        [("Microphone", microphone), ("On-device US English", dictation),
         ("Window control", accessibility), ("Optional window watch", recording),
         ("Create in Notes", notes), ("Create in TextEdit", editor)]
    }

    private static func automation(_ bundle: String) -> Status {
        let address = NSAppleEventDescriptor(bundleIdentifier: bundle)
        let value = AEDeterminePermissionToAutomateTarget(address.aeDesc, typeWildCard, typeWildCard, false)
        switch value {
        case noErr: return .ready
        case OSStatus(errAEEventWouldRequireUserConsent): return .needsPermission
        case OSStatus(errAEEventNotPermitted): return .denied
        case OSStatus(procNotFound): return .unopened
        default: return .unknown
        }
    }

    static func check() async -> Self {
        let mic: Status = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .ready
        case .notDetermined: .needsPermission
        case .denied, .restricted: .denied
        @unknown default: .unknown
        }
        var installed = false
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            installed = await DictationTranscriber.installedLocales.contains { $0.identifier(.bcp47) == "en-US" }
        }
        #endif
        let speechAvailable = installed
        return await Task.detached {
            Self(microphone: mic, dictation: speechAvailable ? .ready : .unavailable,
                 accessibility: AXIsProcessTrusted() ? .ready : .needsPermission,
                 recording: CGPreflightScreenCaptureAccess() ? .ready : .needsPermission,
                 notes: automation("com.apple.Notes"), editor: automation("com.apple.TextEdit"))
        }.value
    }
}

struct PilotAccessPanel: View {
    @State private var snapshot: PilotAccess?
    @State private var refresh = 0
    private func requestWindowAccess() {
        // Only invoked from the user's explicit choice. Preflight stays silent.
        // Value of kAXTrustedCheckOptionPrompt, imported as a mutable C global.
        let key = "AXTrustedCheckOptionPrompt"
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        refresh += 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("This Mac").font(.title3.bold())
            Text("Checking status leaves your mic and windows alone. Buttons below open macOS settings or request access.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let snapshot {
                ForEach(snapshot.rows, id: \.0) { name, state in
                    HStack {
                        Text(name)
                        Spacer()
                        Text(state.rawValue).foregroundStyle(state == .ready ? Color.green : Color.secondary)
                    }
                }
                if snapshot.accessibility != .ready {
                    Button("Allow window control…") { requestWindowAccess() }
                    Text("macOS will ask about Accessibility. This lets Free Dive scroll and switch tabs in the window you select.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ProgressView().controlSize(.small)
            }
            Divider()
            Text("Speak requests microphone access. Creating a note or document may request Automation. Only Watch needs Screen Recording.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Privacy & Security") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Spacer()
                Button("Check again") { snapshot = nil; refresh += 1 }.disabled(snapshot == nil)
            }
        }
        .padding(18).frame(width: 370)
        .task(id: refresh) {
            let status = await PilotAccess.check()
            guard !Task.isCancelled else { return }
            snapshot = status
        }
    }
}
