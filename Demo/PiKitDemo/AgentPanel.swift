import PiKit
import SwiftUI

/// Floats over the list with the latest request, what the agent does about it, and the composer.
struct AgentPanel: View {
  @Environment(ShoppingAgent.self) private var shopping
  @State private var text = ""
  let chooseModel: () -> Void

  var body: some View {
    let turn = Turn(shopping.view)
    VStack(spacing: 10) {
      if turn.request != nil {
        // MARK: Latest turn
        VStack(alignment: .leading, spacing: 14) {
          // A long answer scrolls, and a short one takes only the room it needs.
          ViewThatFits(in: .vertical) {
            TurnView(turn: turn)
            ScrollView { TurnView(turn: turn) }
          }
          .frame(maxHeight: 280)
          .fixedSize(horizontal: false, vertical: true)

          if let question = shopping.questions.first {
            // MARK: Question
            Text("Remove \(question.items.formatted())?")
              .font(.headline)
            HStack {
              Button { question.answer(isAllowed: false) } label: {
                Text("Keep").frame(maxWidth: .infinity)
              }
              .buttonStyle(.bordered)
              Button { question.answer(isAllowed: true) } label: {
                Text("Remove").frame(maxWidth: .infinity)
              }
              .buttonStyle(.borderedProminent)
              .tint(.red)
            }
            .buttonBorderShape(.capsule)
            .controlSize(.large)
          }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
      }

      if shopping.model != .sample {
        // MARK: Composer
        HStack(spacing: 8) {
          TextField("Add, remove or plan a meal", text: $text)
            .textFieldStyle(.plain)
            .onSubmit(send)
          if shopping.isBusy {
            Button("Stop", systemImage: "stop.fill") { Task { await shopping.stop() } }
          } else {
            Button("Send", systemImage: "arrow.up", action: send)
              .disabled(text.isEmpty)
          }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.circle)
        .padding(.leading, 18)
        .padding([.vertical, .trailing], 8)
        .glassEffect(.regular.interactive(), in: .capsule)
      } else if !shopping.isBusy {
        // MARK: After the sample
        Button(action: chooseModel) {
          Text("Choose a Model to Go On").font(.headline).frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .controlSize(.extraLarge)
      }
    }
    .padding(.horizontal, 16)
    .padding(.bottom, 8)
    .frame(maxWidth: 560)
    .animation(.snappy, value: turn)
    .animation(.snappy, value: shopping.questions.count)
  }

  private func send() {
    guard !text.isEmpty else { return }
    let prompt = text
    text = ""
    Task { await shopping.submit(prompt) }
  }
}

// MARK: - The turn

private struct TurnView: View {
  @Environment(ShoppingAgent.self) private var shopping
  let turn: Turn

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let request = turn.request {
        Text(request)
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
      ForEach(turn.steps.indices, id: \.self) { index in
        switch turn.steps[index] {
        case .answer(let text):
          Text(LocalizedStringKey(text))
        case .toolCall(let name, let output, let isError):
          ToolCallView(name: name, output: output, isError: isError)
        }
      }
      if let failure = turn.failure {
        VStack(alignment: .leading, spacing: 2) {
          Label("The model couldn’t answer", systemImage: "exclamationmark.triangle.fill")
            .font(.headline)
            .symbolRenderingMode(.multicolor)
          Text(providerMessage(in: failure))
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
      }
      if let activity = turn.activity, shopping.questions.isEmpty {
        HStack(spacing: 10) {
          ProgressView().controlSize(.small).frame(width: 22)
          Text(activity)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  /// The provider's own words. Some come as JSON after the status code.
  private func providerMessage(in failure: String) -> String {
    guard let start = failure.firstIndex(of: "{"),
          let body = try? JSONDecoder().decode(JSONValue.self, from: Data(failure[start...].utf8)),
          let message = body.objectValue?["error"]?.objectValue?["message"]?.stringValue
    else { return failure }
    return message
  }
}

/// One line for each tool call: what it did, or why an extension blocked it.
private struct ToolCallView: View {
  let name: String
  let output: String
  let isError: Bool

  private var icon: (name: String, color: Color) {
    switch (isError, name) {
    case (true, _): ("hand.raised.circle.fill", .orange)
    case (_, "remove_items"): ("minus.circle.fill", .red)
    default: ("plus.circle.fill", .green)
    }
  }

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Image(systemName: icon.name)
        .foregroundStyle(icon.color)
        .frame(width: 22)
      Text(output.replacing("Tool call blocked: ", with: ""))
    }
    .font(.subheadline)
  }
}
