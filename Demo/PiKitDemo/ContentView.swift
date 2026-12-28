import SwiftUI

struct ContentView: View {
  @Environment(ShoppingAgent.self) private var shopping
  @State private var isChoosingModel = false

  var body: some View {
    Group {
      if shopping.model == nil {
        WelcomeView(chooseModel: { isChoosingModel = true })
      } else {
        NavigationStack {
          ShoppingListView()
            .safeAreaBar(edge: .bottom) {
              AgentPanel(chooseModel: { isChoosingModel = true })
            }
            .navigationTitle("Shopping List")
            .toolbar {
              // MARK: Extensions
              Menu("Extensions", systemImage: "puzzlepiece.extension") {
                ForEach(OptionalExtension.allCases) { optional in
                  Toggle(isOn: Binding {
                    shopping.extensions.contains(optional)
                  } set: { isOn in
                    Task { await shopping.set(optional, isOn: isOn) }
                  }) {
                    Text(optional.title)
                    Text(optional.summary)
                  }
                }
              }
              Button("Model", systemImage: "cpu") { isChoosingModel = true }
            }
        }
      }
    }
    .sheet(isPresented: $isChoosingModel) { ModelView() }
    .alert("Something Went Wrong", isPresented: Binding {
      shopping.errorMessage != nil
    } set: { isShown in
      if !isShown { shopping.errorMessage = nil }
    }) {} message: {
      Text(shopping.errorMessage ?? "")
    }
  }
}

// MARK: - The list

struct ShoppingListView: View {
  @Environment(ShoppingAgent.self) private var shopping

  var body: some View {
    let inCart = shopping.list.filter(\.isChecked)

    List {
      ForEach(shopping.list.filter { !$0.isChecked }) { ShoppingItemRow(item: $0) }
      if !inCart.isEmpty {
        Section("In the Cart") {
          ForEach(inCart) { ShoppingItemRow(item: $0) }
        }
      }
    }
    .listStyle(.plain)
    .scrollDismissesKeyboard(.immediately)
    .animation(.snappy, value: shopping.list)
    .overlay {
      if shopping.list.isEmpty, !shopping.status.busy, shopping.model != .sample {
        // MARK: Suggestions
        // It covers the list, so it scrolls itself, which also dismisses the keyboard.
        ScrollView {
          ContentUnavailableView {
            Label("What Are You Making?", systemImage: "carrot")
          } description: {
            Text("Say what you need, and the agent writes the list.")
          } actions: {
            ForEach(["Tacos for four", "Breakfast for the week", "Snacks for a road trip"], id: \.self) { prompt in
              Button(prompt) { Task { await shopping.submit(prompt) } }
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .tint(.primary)
          }
        }
        .defaultScrollAnchor(.center)
        .scrollBounceBehavior(.always)
        .scrollDismissesKeyboard(.immediately)
      }
    }
  }
}

struct ShoppingItemRow: View {
  @Environment(ShoppingAgent.self) private var shopping
  let item: ShoppingItem

  var body: some View {
    Button {
      Task { await shopping.toggle(item) }
    } label: {
      HStack(spacing: 14) {
        Image(systemName: item.isChecked ? "checkmark.circle.fill" : "circle")
          .font(.title2)
          .foregroundStyle(item.isChecked ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
          .contentTransition(.symbolEffect(.replace))
        Text(item.name)
          .foregroundStyle(item.isChecked ? .secondary : .primary)
        Spacer(minLength: 0)
      }
      .padding(.vertical, 6)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .listRowSeparator(.hidden)
    .accessibilityAddTraits(item.isChecked ? .isSelected : [])
  }
}

#Preview {
  ContentView()
    .environment(ShoppingAgent())
    .tint(.green)
}
