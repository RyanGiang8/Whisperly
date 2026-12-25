import SwiftUI

/// The Names & Words window: type a word to add it, or let Whisperly pick
/// them up from your corrections.
struct WordsView: View {
    @ObservedObject var vocabulary: Vocabulary
    @State private var new = ""
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                TextField("Add a name or word", text: $new)
                    .textFieldStyle(.roundedBorder)
                    .focused($typing)
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(new.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            List {
                ForEach(vocabulary.entries) { entry in
                    HStack(alignment: .firstTextBaseline) {
                        Text(entry.word).fontWeight(.medium)
                        if !entry.heard.isEmpty {
                            Text("heard as " + entry.heard.joined(separator: ", "))
                                .foregroundStyle(.secondary).font(.callout)
                        }
                        Spacer()
                        Button { vocabulary.remove(entry) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove \(entry.word)")
                    }
                    .padding(.vertical, 3)
                }
            }
            .listStyle(.bordered)
            .frame(height: 230)
            .overlay {
                if vocabulary.entries.isEmpty {
                    Text("Add people, places and brands, spelled the way you like them.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(width: 240)
                }
            }
            Toggle("Learn names when I fix them after dictating", isOn: $vocabulary.learns)
            Text("This list stays on your Mac.").font(.callout).foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(width: 380)
        .onAppear { typing = true }
    }

    private func add() {
        vocabulary.add(new)
        new = ""
        typing = true
    }
}
