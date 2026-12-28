import PiKit
import SwiftUI

/// Floats over the list with the latest request, what the agent does about it, and the composer.
struct AgentPanel: View {
  @Environment(ShoppingAgent.self) private var shopping
  @State private var text = ""
  let chooseModel: () -> Void

  var body: some View {
    VStack(spacing: 10) {
      if !shopping.latestTurn.isEmpty {
        // MARK: Latest turn
        VStack(alignment: .leading, spacing: 14) {
          // A long answer scrolls, and a short one takes only the room it needs.
          ViewThatFits(in: .vertical) {
            TurnView()
            ScrollView { TurnView() }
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
          if shopping.status.busy {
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
      } else if !shopping.status.busy {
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
    .animation(.snappy, value: shopping.rows)
    .animation(.snappy, value: shopping.status)
    .animation(.snappy, value: shopping.questions.count)
  }

  private func send() {
    guard !text.isEmpty else { return }
    let prompt = text
    text = ""
    Task { await shopping.submit(prompt) }
  }
}

// MARK: - The transcript

private struct TurnView: View {
  @Environment(ShoppingAgent.self) private var shopping

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      ForEach(shopping.latestTurn) { TranscriptRowView(row: $0) }
      if shopping.status.busy, shopping.questions.isEmpty {
        HStack(spacing: 10) {
          ProgressView().controlSize(.small).frame(width: 22)
          Text(shopping.status.activity ?? "Working")
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

struct TranscriptRowView: View {
  let row: TranscriptRow

  var body: some View {
    switch row {
    case .user(let message):
      Text(message.text)
        .font(.subheadline)
        .foregroundStyle(.secondary)
    case .assistant(let message):
      if !message.text.isEmpty {
        Text(LocalizedStringKey(message.text))
      }
    case .tool(let call):
      // The activity line covers a call that still runs.
      if ![.queued, .running].contains(call.status) {
        ToolCallView(call: call)
      }
    case .error(let failure):
      VStack(alignment: .leading, spacing: 2) {
        Label("The model couldn’t answer", systemImage: "exclamationmark.triangle.fill")
          .font(.headline)
          .symbolRenderingMode(.multicolor)
        Text(failure.reason)
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
    case .entry:
      // The demo adds no entries of its own.
      EmptyView()
    }
  }
}

/// One line for each tool call: what it did, or why an extension blocked it.
private struct ToolCallView: View {
  let call: TranscriptRow.Tool

  private var icon: (name: String, color: Color) {
    switch (call.status, call.name) {
    case (.failed, _), (.stopped, _): ("hand.raised.circle.fill", .orange)
    case (_, "remove_items"): ("minus.circle.fill", .red)
    default: ("plus.circle.fill", .green)
    }
  }

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Image(systemName: icon.name)
        .foregroundStyle(icon.color)
        .frame(width: 22)
      Text(call.output?.replacing("Tool call blocked: ", with: "") ?? call.label)
    }
    .font(.subheadline)
  }
}

private extension TranscriptRow.Failure {
  /// The provider's own words. Some come as JSON after the status code.
  var reason: String {
    guard let start = text.firstIndex(of: "{"),
          let body = try? JSONDecoder().decode(JSONValue.self, from: Data(text[start...].utf8)),
          let message = body.objectValue?["error"]?.objectValue?["message"]?.stringValue
    else { return text }
    return message
  }
}
