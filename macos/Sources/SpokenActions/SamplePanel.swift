import SwiftUI

struct SamplePanel: View {
    @ObservedObject var model: Pilot
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            HStack {
                Text("Sample conversation").font(.headline)
                Spacer()
                Text("Simulated sends  \(model.sendCount)").monospacedDigit().foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 12) {
                Label(model.message.thread.isEmpty ? "No contact selected" : model.message.thread.capitalized,
                      systemImage: "person.crop.circle.fill").font(.title3.weight(.medium))
                ScrollView {
                    Text(model.message.body.isEmpty ? "No draft" : model.message.body)
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }.frame(height: 68)
                if model.review {
                    HStack {
                        Button("Cancel") { model.stop() }
                        Spacer()
                        Button("Simulate send to " + model.message.thread.capitalized) { model.approve() }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }.padding(18).background(.background, in: RoundedRectangle(cornerRadius: 14))
            if let sent = model.sent {
                Text("Last simulation · \(sent.thread.capitalized) — \(sent.body)").lineLimit(2)
            }
        }
    }
}
