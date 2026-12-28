import PiKit
import SwiftUI

/// Takes an API key and lists the models it can use.
struct ModelView: View {
  private struct Connection: Equatable {
    var provider = "anthropic"
    var key = ""
  }

  @Environment(ShoppingAgent.self) private var shopping
  @Environment(\.dismiss) private var dismiss
  @State private var connection = Connection()
  @State private var models: [ModelChoice] = []
  @State private var selection: ModelChoice?

  var body: some View {
    NavigationStack {
      Form {
        // MARK: Key
        Section {
          Picker("Provider", selection: $connection.provider) {
            Text("Anthropic").tag("anthropic")
            Text("OpenAI").tag("openai")
            Text("OpenRouter").tag("openrouter")
          }
          SecureField("API Key", text: $connection.key)
        } footer: {
          Text("The key stays in the Keychain and goes only to its provider.")
        }

        // MARK: Model
        Picker("Model", selection: $selection) {
          Text("None").tag(ModelChoice?.none)
          ForEach(models, id: \.self) { Text($0.name).tag(Optional($0)) }
        }
        .disabled(models.isEmpty)
      }
      .formStyle(.grouped)
      .scrollDismissesKeyboard(.immediately)
      .navigationTitle("Model")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { dismiss() }
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Done") {
              guard let selection else { return }
              dismiss()
              Task { await shopping.use(selection) }
            }
            .disabled(selection == nil)
          }
        }
    }
    .presentationDetents([.medium, .large])
    .onAppear {
      let provider = ModelChoice.saved?.provider ?? connection.provider
      connection = Connection(provider: provider, key: shopping.keys.key(for: provider))
    }
    .onChange(of: connection.provider) { _, provider in
      connection.key = shopping.keys.key(for: provider)
    }
    .task(id: connection) { await loadModels() }
  }

  private func loadModels() async {
    do {
      // Waits until the person stops typing.
      try await Task.sleep(for: .milliseconds(300))
      shopping.keys.save(key: connection.key, for: connection.provider)
      let available = try await PiAgent.models(credentials: shopping.keys)
      models = available.filter { $0.provider == connection.provider && $0.isOffered }.map(ModelChoice.init)
      selection = models.first { $0 == ModelChoice.saved }
    } catch is CancellationError {
      // The key or provider changed.
    } catch {
      shopping.errorMessage = error.localizedDescription
    }
  }
}
