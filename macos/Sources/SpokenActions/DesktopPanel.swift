import SwiftUI
import AppKit

struct DesktopPanel: View {
    @ObservedObject var model: Pilot
    @State private var key = ""
    @State private var providerModel = ""
    @State private var showCloud = false

    private var request: String { model.command }
    private var capabilities: String {
        guard let state = model.connection else { return "Disconnected" }
        var found = [String]()
        if state.scrollbar != nil { found.append("Vertical scroll") }
        if let index = state.selection { found.append("Tab \(index + 1) of \(state.tabs.count)") }
        if state.emptyEditor != nil { found.append("Empty editor") }
        return found.isEmpty ? "No supported controls" : found.joined(separator: "  ·  ")
    }

    private func help(_ icon: String, _ title: String, _ request: String) -> some View {
        Button { model.replaceCommand(request) } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.title3).foregroundStyle(.teal).frame(width: 22)
                Text(title).fontWeight(.medium)
                Spacer()
                Text(request).foregroundStyle(.secondary).lineLimit(1)
                Image(systemName: "arrow.up.left").font(.caption).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(model.busy)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.target == .home {
                Label("One request at a time", systemImage: "sparkles").font(.headline)
                help("note.text", "Create a note", "Make a note that says bring the camera")
                help("doc.badge.plus", "Start a document", "Create a document saying Weekend plans")
                help("safari", "Navigate Safari", "Go to the next tab in Safari")
                help("envelope", "Prepare an unsent draft", "Email alex@example.com saying hello")
            } else if model.target == .compose {
                if let draft = model.draft {
                    Label(draft.channel == .email ? "Unsent email" : "Unsent message",
                          systemImage: draft.channel == .email ? "envelope" : "message").font(.headline)
                    Text(verbatim: "To  " + draft.recipient).textSelection(.enabled)
                    Text(verbatim: draft.body).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Text("Opens the system composer. Check its fields before sending. Review expires in 60 seconds.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Discard") { model.stop() }
                        Button(draft.channel == .email ? "Open email draft" : "Open message draft") {
                            model.openComposer(draft.id)
                        }.buttonStyle(.borderedProminent)
                    }
                } else {
                    Label("Draft in Mail or Messages", systemImage: "square.and.pencil").font(.headline)
                    Text("Give one email address or international number. Check the draft here, then finish it in the other app. Free Dive doesn’t press Send.")
                    Text("Example  ·  Message +12025550124 saying hello").foregroundStyle(.secondary)
                }
            } else if model.target == .notes {
                Label("New Apple Note", systemImage: "note.text").font(.headline)
                Text("Uses your default Notes folder and may sync to your account. Existing notes stay untouched.")
            } else if model.createsNew {
                Label("New TextEdit document", systemImage: "doc.badge.plus").font(.headline)
                Text("Create a new unsaved document. No Accessibility access needed.")
            } else {
                HStack {
                    Label(capabilities, systemImage: model.connection == nil ? "link.badge.plus" : "link")
                        .font(.headline)
                    Spacer()
                    if model.connection != nil {
                        Button("Disconnect") { model.choose(model.target) }
                    } else {
                        Button("Accessibility settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        Button(model.target == .textEdit ? "Connect existing window" : "Connect") { model.connect() }.buttonStyle(.borderedProminent).disabled(model.busy)
                    }
                }
                if let window = model.connection {
                    Text(verbatim: window.title.isEmpty ? "Main window · Title unavailable" : window.title)
                        .font(.headline).lineLimit(2).truncationMode(.middle)
                }
                if model.target == .textEdit, model.connection != nil {
                    HStack {
                        TextField("Optional phrase to find on screen", text: $model.phrase)
                            .disabled(model.watching || model.busy)
                        Button(model.watching ? "Stop watching" : "Watch for 30s") {
                            model.toggleVisual()
                        }.disabled(!model.watching && model.busy)
                    }
                    if let guidance = model.guidance {
                        Text(guidance.summary).fontWeight(.medium)
                    } else if model.watching {
                        Text("Watching this window · \(model.changes) changes").fontWeight(.medium)
                    }
                }
                Text(model.connection == nil
                     ? model.target == .textEdit ? "Draft text creates a new document. Connect only to work in an existing window." : "Connect to the main window of \(model.target.rawValue). Use a test document or tabs."
                     : model.target == .textEdit
                        ? "Watch checks this window for changes locally. No images are saved or uploaded."
                        : "Navigation uses native controls only. Web page buttons are excluded.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let id = model.reviewID, !model.pendingText.isEmpty {
                Text("Review expires in 30 seconds.").font(.caption)
                Text(verbatim: model.pendingText).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Discard") { model.stop() }
                    Button(model.createsNew ? (model.target == .notes ? "Create note" : "Create document") : "Insert into empty TextEdit document") { model.insertDraft(id) }.buttonStyle(.borderedProminent)
                }
            }
            if !model.proposal.isEmpty {
                let proposalID = model.proposalID
                HStack {
                    Text(model.proposal).fontWeight(.medium)
                    Spacer()
                    Button("Discard") { model.stop() }
                    Button("Run these steps") { model.useProposal(proposalID) }.disabled(model.busy || model.connection == nil)
                }
            }
            if model.target.hasWindow && model.connection != nil {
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
            }
        }.padding(16).background(.background, in: RoundedRectangle(cornerRadius: 12))
    }
}
