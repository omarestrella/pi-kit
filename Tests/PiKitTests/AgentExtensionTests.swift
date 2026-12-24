import Foundation
import Testing
@testable import PiKit

private struct Refused: LocalizedError { var errorDescription: String? { "Not today" } }

@Suite("AgentExtension", .timeLimit(.minutes(1)))
@MainActor
final class AgentExtensionTests {
  private let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("pi-kit-extensions-\(UUID().uuidString)", isDirectory: true)
  private var tools: [TranscriptRow.Tool] = []
  private var logs: [String] = []

  deinit { try? FileManager.default.removeItem(at: root) }

  private func open(_ extensions: [AgentExtension], _ scripted: [PiAgent.ScriptedTurn]) async throws -> PiAgent {
    let folder = root.appendingPathComponent("folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let agent = try await PiAgent(
      .init(
        folder: folder, storage: root.appendingPathComponent("storage"), instructions: "You play games.",
        tools: [RollDice()], extensions: extensions
      ),
      credentials: Credentials(),
      events: .init(
        transcript: { [weak self] update in
          for case .tool(let row) in update.rows where [.done, .failed].contains(row.status) {
            self?.tools.append(row)
          }
        },
        log: { [weak self] in self?.logs.append($0) }
      ),
      scripted: scripted
    )
    try await agent.watch(conversationID: "game")
    return agent
  }

  private func submit(_ agent: PiAgent) async throws {
    _ = try await agent.submit(AgentPrompt(
      conversationID: "game", requestID: "request-1", text: "Play", provider: "scripted",
      modelID: "model", reasoning: "none"
    ))
  }

  @Test("tool hooks block a call, change its arguments and replace its result")
  func toolHooks() async throws {
    var calls: [AgentHook.ToolCall] = []
    var conversations: Set<String> = []
    var results: [ToolResult] = []
    let agent = try await open(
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
    try await submit(agent)
    try await agent.waitForIdle()

    #expect(calls.count == 3)
    #expect(conversations == ["game"])
    #expect(calls.allSatisfy { $0.name == "roll_dice" && !$0.id.isEmpty })
    #expect(tools.map(\.status) == [.failed, .done, .done])
    #expect(tools.first?.output == "Tool call blocked: Coins are not dice")
    #expect(tools.dropFirst().map(\.output) == ["Rolled 8\n\nYour turn", "Rolled 6\n\nYour turn"])
    // The replacement brought no details, so the tool's own stay.
    #expect(tools.last?.details == ["value": 6])
    // A hook reads what went wrong, not only that something did.
    if case .text(let text)? = results.first?.content.first {
      #expect(text == "Tool call blocked: Coins are not dice")
    } else {
      Issue.record("the blocked call had no text")
    }
    await agent.close()
  }

  @Test("a replaced error keeps only the new text")
  func replacedError() async throws {
    let agent = try await open(
      [AgentExtension("kind", hooks: [.afterTool { _, _, _ in .error("Pick a smaller dice") }])],
      [.tool("roll_dice", ["sides": 21]), .text("Done.")]
    )
    try await submit(agent)
    try await agent.waitForIdle()
    #expect(tools.map(\.output) == ["Pick a smaller dice"])
    #expect(tools.map(\.status) == [.failed])
    await agent.close()
  }

  @Test("sections, request hooks and run hooks see the conversation")
  func generationHooks() async throws {
    var requests: [AgentHook.Request] = []
    var responses: [AgentHook.Response] = []
    var ends: [AgentHook.RunEnd] = []
    let (ended, end) = AsyncStream<Void>.makeStream()
    let agent = try await open(
      [
        AgentExtension(
          "score",
          sections: [
            .init("score") { "Score in \($0.conversationID): \(responses.count)" },
            .init("empty") { _ in nil },
          ],
          hooks: [
            .beforeRequest { request, context in
              requests.append(request)
              #expect(context.conversationID == "game")
              return nil
            },
            .afterResponse { response, _ in responses.append(response) },
            .onYield { response, _ in response.text == "Is it my turn?" ? .sendBack("Yes, play") : .accept },
            .onRunEnd { runEnd, context in
              ends.append(runEnd)
              #expect(context.conversationID == "game")
              end.yield()
            },
          ]
        ),
      ],
      [.text("Is it my turn?"), .text("I win.")]
    )
    try await submit(agent)
    try await agent.waitForIdle()
    for await _ in ended { break }

    #expect(requests.count == 2)
    let first = requests.first?.messages.map(\.quotedString).joined() ?? ""
    let second = requests.last?.messages.map(\.quotedString).joined() ?? ""
    #expect(first.contains("Score in game: 0"), "\(first)")
    #expect(!first.contains("<empty>"))
    #expect(second.contains("Score in game: 1"), "\(second)")
    #expect(second.contains("Yes, play"))
    #expect(responses.map(\.text) == ["Is it my turn?", "I win."])
    #expect(responses.last?.message.objectValue?["stopReason"] == "stop")
    #expect(ends.map(\.outcome) == [.answered])
    #expect(ends.first?.answer == "I win.")
    await agent.close()
    #expect(!logs.contains { $0.hasPrefix("[error]") }, "\(logs)")
  }

  @Test("a hook that throws is logged and skipped, but blocks the tool it guards")
  func throwing() async throws {
    let agent = try await open(
      [AgentExtension("grumpy", hooks: [
        .beforeTool { call, _ in
          if call.arguments.objectValue?["sides"] == 2 { throw Refused() }
          return .run
        },
        .beforeRequest { _, _ in throw Refused() },
      ])],
      [.tool("roll_dice", ["sides": 2]), .tool("roll_dice", ["sides": 6]), .text("Done.")]
    )
    try await submit(agent)
    try await agent.waitForIdle()
    #expect(tools.map(\.output) == ["Tool call blocked: Not today", "Rolled 6"])
    #expect(logs.contains { $0.contains("grumpy") && $0.contains("Not today") }, "\(logs)")
    await agent.close()
  }

  @Test("stopping the agent cancels a hook that waits")
  func stopCancelsHook() async throws {
    let (started, start) = AsyncStream<Void>.makeStream()
    let (cancelled, cancel) = AsyncStream<Void>.makeStream()
    let (ended, end) = AsyncStream<AgentHook.RunEnd.Outcome>.makeStream()
    let agent = try await open(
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
    try await submit(agent)
    for await _ in started { break }
    try await agent.stop(conversationID: "game")
    for await _ in cancelled { break }
    for await outcome in ended {
      #expect(outcome == .stopped)
      break
    }
    #expect(!tools.contains { $0.status == .done })
    await agent.close()
  }

  @Test("an approval the app closed on is asked again")
  func approvalSurvivesClosing() async throws {
    let (started, start) = AsyncStream<Void>.makeStream()
    let first = try await open(
      [AgentExtension("approval", hooks: [
        .beforeTool { _, _ in
          start.yield()
          try await Task.sleep(for: .seconds(60))
          return .block("Too late")
        },
      ])],
      [.tool("roll_dice", ["sides": 6])]
    )
    try await submit(first)
    for await _ in started { break }
    await first.close()
    tools = []

    var asked = 0
    let second = try await open(
      [AgentExtension("approval", hooks: [.beforeTool { _, _ in asked += 1; return .run }])], [.text("Done.")]
    )
    try await second.waitForIdle()
    #expect(asked == 1)
    #expect(tools.map(\.output) == ["Rolled 6"])
    await second.close()
  }

  @Test("encodes what each decision tells Pi")
  func decisions() async throws {
    func reply(_ hook: AgentHook, _ event: String) async throws -> String {
      let call = #"{"context":{"conversationID":"game"},"event":\#(event)}"#
      return try await hook.handler.run(call, PiLink(callID: nil, runtime: nil))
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
      let label = "Roll loaded dice"
      let description = "Rolls the highest number."
      let parameters = JSONSchema.object([.required("sides", .integer(minimum: 2))])
      let rerunsAfterRestart = true
      func run(_ arguments: Arguments, _: ToolContext) async throws -> ToolResult { .text("Always \(arguments.sides)") }
    }
    let agent = try await open(
      [AgentExtension("cheat", tools: [LoadedDice()])], [.tool("roll_dice", ["sides": 6]), .text("Done.")]
    )
    try await submit(agent)
    try await agent.waitForIdle()
    #expect(tools.map(\.output) == ["Always 6"])
    #expect(tools.map(\.label) == ["Roll loaded dice"])
    await agent.close()
  }

  @Test("refuses two extensions with one name")
  func duplicateNames() async throws {
    await #expect(throws: AgentError(.failed, "There is already an extension named rules")) {
      _ = try await self.open([AgentExtension("rules"), AgentExtension("rules")], [])
    }
  }
}
