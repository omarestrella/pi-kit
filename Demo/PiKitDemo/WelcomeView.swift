import SwiftUI

struct WelcomeView: View {
  private struct Feature: Identifiable {
    var symbol: String
    var title: String
    var text: String
    var id: String { title }
  }

  @Environment(ShoppingAgent.self) private var shopping
  let chooseModel: () -> Void

  private let features = [
    Feature(symbol: "wrench.and.screwdriver", title: "Tools", text: "The agent adds and removes items with two tools written in Swift."),
    Feature(symbol: "puzzlepiece.extension", title: "Extensions", text: "They show it the list, ask you before it removes anything, and can hold it to ten items."),
    Feature(symbol: "cpu", title: "Your Model", text: "Play a scripted sample, or use your own API key."),
  ]

  var body: some View {
    ScrollView {
      VStack(spacing: 40) {
        // MARK: Title
        VStack(spacing: 16) {
          Image(systemName: "checklist")
            .font(.system(size: 56, weight: .medium))
            .foregroundStyle(.tint)
          Text("PiKit Demo")
            .font(.largeTitle.bold())
          Text("A shopping list you keep with an agent")
            .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)

        // MARK: Features
        VStack(alignment: .leading, spacing: 28) {
          ForEach(features) { feature in
            HStack(spacing: 18) {
              Image(systemName: feature.symbol)
                .font(.title)
                .foregroundStyle(.tint)
                .frame(width: 44)
              VStack(alignment: .leading, spacing: 2) {
                Text(feature.title).font(.headline)
                Text(feature.text).foregroundStyle(.secondary)
              }
            }
          }
        }
      }
      .padding(.horizontal, 32)
      .padding(.top, 72)
      .frame(maxWidth: 520)
      .frame(maxWidth: .infinity)
    }
    .scrollBounceBehavior(.basedOnSize)
    .safeAreaBar(edge: .bottom) {
      // MARK: Actions
      VStack(spacing: 12) {
        Button { Task { await shopping.playSample() } } label: {
          Text("Play the Sample").frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        Button(action: chooseModel) {
          Text("Choose a Model").frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
      }
      .font(.headline)
      .controlSize(.extraLarge)
      .padding(.horizontal, 24)
      .padding(.bottom, 12)
      .frame(maxWidth: 480)
    }
  }
}

#Preview {
  WelcomeView(chooseModel: {})
    .environment(ShoppingAgent())
    .tint(.green)
}
