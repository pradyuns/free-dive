import SwiftUI
import AppKit

struct DesktopPanel: View {
    @ObservedObject var model: Pilot
    @State private var key = ""
    @State private var providerModel = ""
    @State private var showCloud = false

    private var request: String { model.command.isEmpty ? model.finalText : model.command }
    private var capabilities: String {
        guard let state = model.connection else { return "Disconnected" }
        var found = [String]()
        if state.scrollbar != nil { found.append("Vertical scroll") }
        if let index = state.selection { found.append("Tab \(index + 1) of \(state.tabs.count)") }
        if state.emptyEditor != nil { found.append("Empty editor") }
        return found.isEmpty ? "No supported controls" : found.joined(separator: "  ·  ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(capabilities, systemImage: model.connection == nil ? "link.badge.plus" : "link")
                    .font(.headline)
                Spacer()
                if model.connection != nil {
                    if model.target == .textEdit {
                        Button(model.watching ? "Stop watching (\(model.changes))" : "Watch for 30s") {
                            model.toggleVisual()
                        }
                    }
                    Button("Disconnect") { model.choose(model.target) }
                } else {
                    Button("Accessibility settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    Button("Connect") { model.connect() }.buttonStyle(.borderedProminent).disabled(model.busy)
                }
            }
            if let window = model.connection {
                Text(verbatim: window.title.isEmpty ? "Main window · Title unavailable" : window.title)
                    .font(.headline).lineLimit(2).truncationMode(.middle)
            }
            Text(model.connection == nil
                 ? "Connect to the main window of \(model.target.rawValue). Use a test document or tabs."
                 : model.target == .textEdit
                    ? "Watch checks this window for changes locally. No images are saved or uploaded."
                    : "Navigation uses native controls only. Web page buttons are excluded.")
                .font(.caption).foregroundStyle(.secondary)
            if !model.pendingText.isEmpty {
                Text("Insert expires in 30 seconds.").font(.caption)
                Text(model.pendingText).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Discard") { model.stop() }
                    Button("Insert into empty TextEdit document") { model.insertDraft() }.buttonStyle(.borderedProminent)
                }
            }
            if !model.proposal.isEmpty {
                HStack {
                    Text(model.proposal).fontWeight(.medium)
                    Spacer()
                    Button("Discard") { model.stop() }
                    Button("Run these steps") { model.useProposal() }.disabled(model.busy || model.connection == nil)
                }
            }
            Divider()
            DisclosureGroup("Ask OpenRouter for a navigation plan", isExpanded: $showCloud) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        TextField("provider/model", text: $providerModel)
                        SecureField("API key for this session", text: $key)
                    }
                    Text("Only this text goes to OpenRouter and its provider. Charges may apply.").font(.caption)
                    Text(request.isEmpty ? "Enter a request above." : request)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    HStack {
                        Button("Clear key") { key = "" }
                        Spacer()
                        Button("Send this text to OpenRouter") {
                            model.suggest(request, apiModel: providerModel, key: key)
                        }.disabled(model.busy || request.isEmpty || key.isEmpty || providerModel.isEmpty)
                    }
                }.padding(.top, 6)
            }
        }.padding(16).background(.background, in: RoundedRectangle(cornerRadius: 12))
    }
}
