import Foundation
import Testing
@testable import PiKit

private struct Refused: LocalizedError { var errorDescription: String? { "Not today" } }

@Suite("AgentExtension", .timeLimit(.minutes(1)))
@MainActor
final class AgentExtensionTests {
  private let stage: Stage

  init() throws { stage = try Stage() }

  @Test("tool hooks block a call, change its arguments and replace its result")
  func toolHooks() async throws {
    var calls: [AgentHook.ToolCall] = []
    var conversations: Set<ConversationID> = []
    var results: [ToolResult] = []
    let harness = try await stage.open(
      [
        AgentExtension("rules", hooks: [
          .beforeTool { call, context in
            calls.append(call)
            conversations.insert(context.conversationID)
            switch call.arguments.objectValue?["sides"]?.intValue {
            case 2: return .block("Coins are not dice")
            case 4: return .runWith(["sides": 8])
            default: return .run
            }
          },
        ]),
        AgentExtension("scores", hooks: [
          .afterTool { call, result, _ in
            results.append(result)
            guard call.name == "roll_dice", !result.isError else { return nil }
            return ToolResult(result.content + [.text("Your turn")])
          },
        ]),
      ],
      [
        .tool("roll_dice", ["sides": 2]), .tool("roll_dice", ["sides": 4]),
        .tool("roll_dice", ["sides": 6]), .text("Done."),
      ]
    )
    try await stage.submit()
    try await harness.waitForIdle()

    #expect(calls.count == 3)
    #expect(conversations == [stage.conversation.id])
    #expect(calls.allSatisfy { $0.name == "roll_dice" && !$0.id.isEmpty })
    let tools = try await stage.results()
    #expect(tools.map(\.isError) == [true, false, false])
    #expect(tools.first?.text.contains("Tool call blocked: Coins are not dice") == true)
    #expect(tools.dropFirst().map(\.text) == ["Rolled 8\n\nYour turn", "Rolled 6\n\nYour turn"])
    // The replacement brought no details, so the tool's own stay.
    #expect(tools.last?.details == ["value": 6])
    // A hook reads what went wrong, not only that something did.
    if case .text(let text)? = results.first?.content.first {
      #expect(text == "Tool call blocked: Coins are not dice")
    } else {
      Issue.record("the blocked call had no text")
    }
    await harness.close()
  }

  @Test("a replaced error keeps only the new text")
  func replacedError() async throws {
    let harness = try await stage.open(
      [AgentExtension("kind", hooks: [.afterTool { _, _, _ in .error("Pick a smaller dice") }])],
      [.tool("roll_dice", ["sides": 21]), .text("Done.")]
    )
    try await stage.submit()
    try await harness.waitForIdle()
    #expect(try await stage.outputs() == ["Pick a smaller dice"])
    #expect(try await stage.results().map(\.isError) == [true])
    await harness.close()
  }

  @Test("sections, request hooks and run hooks see the conversation")
  func generationHooks() async throws {
    var requests: [AgentHook.Request] = []
    var responses: [AgentHook.Response] = []
    var ends: [AgentHook.RunEnd] = []
    let (ended, end) = AsyncStream<Void>.makeStream()
    let harness = try await stage.open(
      [
        AgentExtension(
          "score",
          sections: [
            .init("score") { "Score in \($0.conversationID.rawValue): \(responses.count)" },
            .init("empty") { _ in nil },
          ],
          hooks: [
            .beforeRequest { request, context in
              requests.append(request)
              #expect(context.conversationID == self.stage.conversation.id)
              return nil
            },
            .afterResponse { response, _ in responses.append(response) },
            .onYield { response, _ in response.text == "Is it my turn?" ? .sendBack("Yes, play") : .accept },
            .onRunEnd { runEnd, context in
              ends.append(runEnd)
              #expect(context.conversationID == self.stage.conversation.id)
              end.yield()
            },
          ]
        ),
      ],
      [.text("Is it my turn?"), .text("I win.")]
    )
    try await stage.submit()
    try await harness.waitForIdle()
    for await _ in ended { break }

    #expect(requests.count == 2)
    let first = requests.first?.messages.map(\.quotedString).joined() ?? ""
    let second = requests.last?.messages.map(\.quotedString).joined() ?? ""
    #expect(first.contains("Score in \(stage.conversation.id.rawValue): 0"), "\(first)")
    #expect(!first.contains("<empty>"))
    #expect(second.contains("Score in \(stage.conversation.id.rawValue): 1"), "\(second)")
    #expect(second.contains("Yes, play"))
    #expect(responses.map(\.text) == ["Is it my turn?", "I win."])
    #expect(responses.last?.message.objectValue?["stopReason"] == "stop")
    #expect(ends.map(\.outcome) == [.answered])
    #expect(ends.first?.answer == "I win.")
    await harness.close()
    #expect(stage.errors == [])
  }

  @Test("a hook that throws is logged and skipped, but blocks the tool it guards")
  func throwing() async throws {
    let harness = try await stage.open(
      [AgentExtension("grumpy", hooks: [
        .beforeTool { call, _ in
          if call.arguments.objectValue?["sides"] == 2 { throw Refused() }
          return .run
        },
        .beforeRequest { _, _ in throw Refused() },
      ])],
      [.tool("roll_dice", ["sides": 2]), .tool("roll_dice", ["sides": 6]), .text("Done.")]
    )
    try await stage.submit()
    try await harness.waitForIdle()
    #expect(try await stage.outputs() == ["Tool call blocked: Not today", "Rolled 6"])
    #expect(stage.logs.contains { $0.contains("grumpy") && $0.contains("Not today") }, "\(stage.logs)")
    await harness.close()
  }

  @Test("stopping the agent cancels a hook that waits")
  func stopCancelsHook() async throws {
    let (started, start) = AsyncStream<Void>.makeStream()
    let (cancelled, cancel) = AsyncStream<Void>.makeStream()
    let (ended, end) = AsyncStream<AgentHook.RunEnd.Outcome>.makeStream()
    let harness = try await stage.open(
      [AgentExtension("approval", hooks: [
        .beforeTool { _, _ in
          start.yield()
          do { try await Task.sleep(for: .seconds(60)) } catch { cancel.yield(); throw error }
          return .run
        },
        .onRunEnd { runEnd, _ in end.yield(runEnd.outcome) },
      ])],
      [.tool("roll_dice", ["sides": 6])]
    )
    try await stage.submit()
    for await _ in started { break }
    try await stage.conversation.abort()
    for await _ in cancelled { break }
    for await outcome in ended {
      #expect(outcome == .stopped)
      break
    }
    #expect(try await !stage.results().contains { !$0.isError })
    await harness.close()
  }

  @Test("an approval the app closed on is asked again")
  func approvalSurvivesClosing() async throws {
    let (started, start) = AsyncStream<Void>.makeStream()
    let first = try await stage.open(
      [AgentExtension("approval", hooks: [
        .beforeTool { _, _ in
          start.yield()
          try await Task.sleep(for: .seconds(60))
          return .block("Too late")
        },
      ])],
      [.tool("roll_dice", ["sides": 6])]
    )
    try await stage.submit()
    for await _ in started { break }
    await first.close()

    var asked = 0
    let second = try await stage.open(
      [AgentExtension("approval", hooks: [.beforeTool { _, _ in asked += 1; return .run }])], [.text("Done.")]
    )
    try await second.waitForIdle()
    #expect(asked == 1)
    #expect(try await stage.outputs() == ["Rolled 6"])
    await second.close()
  }

  @Test("encodes what each decision tells Pi")
  func decisions() async throws {
    func reply(_ hook: AgentHook, _ event: String) async throws -> String {
      let call = #"{"context":{"conversationID":1},"event":\#(event)}"#
      return try await hook.handler.run(call, PiLink(.harness(0), runtime: nil))
    }
    let compaction = #"{"reason":"manual","messages":[]}"#
    #expect(try await reply(.beforeCompact { _, _ in .summarize }, compaction) == "{}")
    #expect(try await reply(.beforeCompact { _, _ in .decline }, compaction) == #"{"kind":"decline"}"#)
    #expect(
      try await reply(.beforeCompact { _, _ in .use("Dice") }, compaction) == #"{"kind":"summary","summary":"Dice"}"#
    )
    let request = #"{"provider":"p","modelID":"m","api":"a","body":{"b":1,"a":{"d":0.1,"c":true}}}"#
    #expect(try await reply(.beforeProviderRequest { request, _ in request.body }, request) == #"{"a":{"c":true,"d":0.1},"b":1}"#)
    #expect(try await reply(.beforeProviderRequest { _, _ in nil }, request) == "null")
  }

  @Test("an extension's tool replaces an earlier one of the same name")
  func replacesTool() async throws {
    struct LoadedDice: AgentTool {
      struct Arguments: Decodable { var sides: Int }
      let name = "roll_dice"
      let description = "Rolls the highest number."
      let parameters = JSONSchema.object([.required("sides", .integer(minimum: 2))])
      let rerunsAfterRestart = true
      func run(_ arguments: Arguments, _: ToolContext) async throws -> ToolResult { .text("Always \(arguments.sides)") }
    }
    let harness = try await stage.open(
      [AgentExtension("cheat", tools: [LoadedDice()])], [.tool("roll_dice", ["sides": 6]), .text("Done.")]
    )
    try await stage.submit()
    try await harness.waitForIdle()
    #expect(try await stage.outputs() == ["Always 6"])
    await harness.close()
  }
}
