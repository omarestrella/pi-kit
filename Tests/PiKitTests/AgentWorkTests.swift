import Foundation
import Testing
@testable import PiKit

private struct Refused: LocalizedError, Equatable { var errorDescription: String? { "Not today" } }

private extension AgentDocument where Value == Int {
  static let score = AgentDocument("score", in: .conversation, initial: 0, isCopiedToForks: true)
  static let games = AgentDocument("games", in: .harness, initial: 0)
}

private extension AgentSignal where Value == Bool {
  static let approval = AgentSignal("approval")
}

/// A tool made of one closure.
private struct Play: AgentTool {
  var name = "play"
  let description = "Plays."
  let parameters = JSONSchema.object()
  let rerunsAfterRestart = true
  var callers: Set<ToolCaller> = [.model, .tools]
  var isDeferred = false
  var onStop: @MainActor () -> Void = {}
  let play: @MainActor (ToolContext) async throws -> ToolResult

  func run(_: JSONValue, _ context: ToolContext) async throws -> ToolResult { try await play(context) }

  func stopped(_: JSONValue, _: ToolContext) async throws { onStop() }
}

/// Counts to its input, one step at a time.
private struct Count: AgentTask {
  struct Failed: LocalizedError { var errorDescription: String? { "Too high" } }

  static let name = "count"
  var onStep: @MainActor (Int, TaskContext) async throws -> Void = { _, _ in }
  var onStop: @MainActor (Int) -> Void = { _ in }

  func start(_: Int) -> Int { 0 }

  func run(_ step: Int, input: Int, _ context: TaskContext) async throws -> TaskStep<Int, String> {
    try await onStep(step, context)
    if step > 9 { throw Failed() }
    return step < input ? .next(step + 1) : .done("Counted to \(step)")
  }

  func stopped(at step: Int, input _: Int, _: HookContext) async throws { onStop(step) }
}

/// Waits for the person, and decides about an answer.
private struct AskPerson: AgentTask {
  enum Step: Codable { case ask, read }

  static let name = "ask_person"
  var onAsk: @MainActor (Int) -> Void

  func start(_: String) -> Step { .ask }

  func run(_ step: Step, input: String, _ context: TaskContext) async throws -> TaskStep<Step, AnswerDecision> {
    switch step {
    case .ask:
      onAsk(context.taskID)
      return .wait(.signal(.approval, key: "answer"), then: .read)
    case .read:
      let isFine = try await context.signal(.approval, key: "answer") == true
      return .done(isFine ? .accept : .sendBack(input))
    }
  }
}

private struct EndRound: AgentTask {
  static let name = "end_round"

  func start(_ input: Bool) -> Bool { input }

  func run(_ step: Bool, input _: Bool, _: TaskContext) async throws -> TaskStep<Bool, RoundDecision> {
    .done(step ? .endRun : .goOn)
  }
}

@Suite("Agent work", .timeLimit(.minutes(1)))
@MainActor
final class AgentWorkTests {
  private let stage: Stage

  init() throws { stage = try Stage() }

  // MARK: Tools

  @Test("a tool waits for a signal while the app is closed, and goes on with what it kept")
  func toolWaits() async throws {
    var runs = 0
    var taskID = 0
    let (parked, park) = AsyncStream<Void>.makeStream()
    let play = Play { context in
      runs += 1
      guard let wake = context.wake else {
        #expect(try context.checkpoint(as: Int.self) == nil)
        taskID = context.taskID
        park.yield()
        return try .wait(.signal(.approval, key: "go", until: .now + 600), checkpoint: 41)
      }
      #expect(wake == .signal("approval", key: "go"))
      let kept = try context.checkpoint(as: Int.self) ?? 0
      return .text("Approved \(try await context.signal(.approval, key: "go") ?? false) \(kept)")
    }
    let first = try await stage.open([AgentExtension("game", tools: [play])], [.tool("play")])
    try await stage.submit()
    for await _ in parked { break }
    while try await first.inspect().tasks.first(where: { $0.id == taskID })?.status != .sleeping {
      try await Task.sleep(for: .milliseconds(10))
    }
    await first.close()

    let second = try await stage.open([AgentExtension("game", tools: [play])], [.text("Done.")])
    #expect(try await second.send(.approval, true, key: "go", to: taskID) == .delivered)
    try await second.waitForIdle()
    #expect(runs == 2)
    #expect(try await stage.outputs() == ["Approved true 41"])
    #expect(try await second.send(.approval, true, key: "go", to: taskID) == .closed)
    #expect(try await second.send(.approval, true, key: "go", to: 9999) == .notFound)
    await second.close()
  }

  @Test("tools of one response run together, and what they save at once is stored")
  func parallelTools() async throws {
    let play = Play { context in
      // Saves without waiting for each other.
      async let first: Void = context.update(.score) { $0 += 1 }
      async let second: Void = context.update(.score) { $0 += 1 }
      _ = try await (first, second, context.memo("seed", 1))
      return .text("Played")
    }
    let harness = try await stage.open(
      [AgentExtension("game", tools: [play])],
      [.tools(Array(repeating: ("play", [:]), count: 5)), .text("Done.")]
    )
    try await stage.submit()
    try await harness.waitForIdle()
    #expect(try await stage.outputs() == Array(repeating: "Played", count: 5))
    #expect(try await harness.value(of: .score, in: stage.conversation.id) == 10)
    #expect(try await stage.answers() == ["Done."])
    await harness.close()
    #expect(stage.errors == [])
  }

  @Test("stopping the agent lets a waiting tool clean up")
  func waitingToolStops() async throws {
    var stops = 0
    let (parked, park) = AsyncStream<Void>.makeStream()
    let play = Play(onStop: { stops += 1 }) { _ in
      park.yield()
      return .wait(.until(.now + 600))
    }
    let harness = try await stage.open([AgentExtension("game", tools: [play])], [.tool("play")])
    try await stage.submit()
    for await _ in parked { break }
    while try await harness.inspect().tasks.contains(where: { $0.status == .sleeping }) == false {
      try await Task.sleep(for: .milliseconds(10))
    }
    try await stage.conversation.abort()
    try await harness.waitForIdle()
    #expect(stops == 1)
    await harness.close()
  }

  @Test("a tool streams output, remembers values and calls another tool")
  func toolContext() async throws {
    let play = Play { context in
      context.output("One. ")
      context.output("Two.")
      context.remark("Dice are fair", .warn)
      try await context.show(details: ["state": "rolling"])
      #expect(try await context.memo("seed", 7) == 7)
      #expect(try await context.memo("seed", 8) == 7)
      #expect(try await context.memo("none", as: Int.self) == nil)
      let roll = try await context.call("roll_dice", ["sides": 6], key: "roll")
      #expect(roll.value == "Rolled 6")
      #expect(roll.details == ["value": 6])
      #expect(!roll.isError)
      let failed = try await context.call("roll_dice", ["sides": 21])
      #expect(failed.isError)
      let agent = try await context.agent()
      #expect(agent.tools.contains("play"))
      #expect(agent.model == .init(provider: "scripted", id: "model"))
      return ToolResult([])
    }
    let harness = try await stage.open([AgentExtension("game", tools: [play])], [.tool("play"), .text("Done.")])
    try await stage.submit()
    try await harness.waitForIdle()
    #expect(try await stage.outputs().last == "One. Two.")
    #expect(try await stage.context().contains("Dice are fair"))
    await harness.close()
    #expect(stage.errors == [])
  }

  @Test("the model finds a deferred tool by searching")
  func deferredTools() async throws {
    var offered: [[String]] = []
    let play = Play(name: "checkers", isDeferred: true) { _ in .text("King me") }
    let harness = try await stage.open(
      [.toolSearch, AgentExtension("game", tools: [play], hooks: [
        .beforeRequest { _, context in
          offered.append(try await context.agent().tools)
          return nil
        },
      ])],
      [.tool("tool_search", ["query": "checkers"]), .tool("checkers"), .text("Done.")]
    )
    try await stage.submit()
    try await harness.waitForIdle()
    #expect(offered.map { $0.contains("checkers") } == [false, true, true])
    #expect(try await stage.outputs().last == "King me")
    await harness.close()
  }

  // MARK: Documents and commits

  @Test("tools, sections and the app share documents")
  func documents() async throws {
    let play = Play { context in
      try await context.update(.score) { $0 += 5 }
      try await context.commit { commit in
        try await commit.update(.score) { $0 += 1 }
        try await commit.set(.games, to: 1)
        try await commit.append(kind: "app.move", data: ["to": "e4"])
      }
      return .text("Moved")
    }
    let harness = try await stage.open(
      [AgentExtension("game", tools: [play], sections: [
        .init("score") { "Score: \(try await $0.value(of: .score))" },
      ])],
      [.tool("play"), .text("Done.")]
    )
    try await stage.submit()
    try await harness.waitForIdle()
    #expect(try await harness.value(of: .score, in: stage.conversation.id) == 6)
    #expect(try await harness.value(of: .games) == 1)
    #expect(try await stage.context().contains("Score: 6"))
    let entry = try await stage.conversation.entries().first { $0.kind.hasPrefix("app.") }
    #expect(entry?.kind == "app.move")
    #expect(entry?.data == ["to": "e4"])

    var seen: [Int] = []
    for try await score in harness.values(of: .score, in: stage.conversation.id) {
      seen.append(score)
      if score == 7 { break }
      try await harness.update(.score, in: stage.conversation.id) { $0 += 1 }
    }
    #expect(seen == [6, 7])

    try await harness.commit(in: stage.conversation.id) { try await $0.remove(.score) }
    #expect(try await harness.value(of: .score, in: stage.conversation.id) == 0)
    await harness.close()
    #expect(stage.errors == [])
  }

  @Test("a commit sends a prompt or a signal and starts a task together")
  func commitsWork() async throws {
    let harness = try await stage.open(
      [AgentExtension("game", tasks: [Count(), AskPerson { _ in }])], [.text("Hello."), .text("Again.")]
    )
    try await stage.submit()
    try await harness.waitForIdle()
    let asking = try await stage.conversation.start(AskPerson.self, "No", inBackground: true)
    try await harness.commit(in: stage.conversation.id) { commit in
      #expect(try await commit.send(.approval, false, key: "answer", to: asking.id) == .delivered)
      try await commit.append(kind: "app.answer")
    }
    let (submission, count) = try await harness.commit(in: stage.conversation.id) { commit in
      let submission = try await commit.submit(.input("Play on"))
      return (submission, try await commit.start(Count.self, 2, inBackground: true))
    }
    #expect(try await submission.wait().text == "Again.")
    #expect(try await harness.outcome(of: count) == .completed("Counted to 2"))
    #expect(try await harness.outcome(of: asking) == .completed(.sendBack("No")))
    await harness.close()
  }

  @Test("a call JavaScript makes during a commit is not part of it")
  func callsDuringCommits() async throws {
    let functions = SwiftFunctions()
    let id = functions.add(AgentHandler { _, _ in PiLink.commit ?? "none" })
    let reply = try await withCheckedThrowingContinuation { continuation in
      PiLink.$commit.withValue("call-1") {
        functions.start("call-2", id, "") { continuation.resume(with: $0) }
      }
    }
    #expect(reply == "none")
  }

  @Test("a commit that throws stores nothing, and only the commit works inside it")
  func failedCommits() async throws {
    let harness = try await stage.open()
    await #expect(throws: Refused()) {
      try await harness.commit { commit in
        try await commit.set(.games, to: 3)
        throw Refused()
      }
    }
    #expect(try await harness.value(of: .games) == 0)

    await #expect(throws: AgentError(.failed, "Inside a commit, only the commit can be used")) {
      try await harness.commit { _ in _ = try await harness.value(of: .games) }
    }
    await #expect(throws: AgentError(.failed, "score belongs to a conversation. Name the conversation")) {
      _ = try await harness.value(of: .score)
    }

    var kept: AgentCommit?
    try await harness.commit { kept = $0 }
    await #expect(throws: AgentError(.failed, "The call this context belongs to ended")) {
      try await kept?.set(.games, to: 1)
    }
    await harness.close()
  }

  @Test("a commit makes a conversation and keeps its id")
  func commitsConversation() async throws {
    let harness = try await stage.open()
    let conversation = try await harness.commit { commit in
      let conversation = try await commit.createConversation(.init(instructions: "Hush"))
      try await commit.set(.score, to: 4, in: conversation.id)
      return conversation
    }
    #expect(try await harness.value(of: .score, in: conversation.id) == 4)
    #expect(try await conversation.agent().instructions == "Hush")
    await harness.close()
  }

  // MARK: Tasks

  @Test("a task goes on where it was when the app closed")
  func taskSurvivesClosing() async throws {
    var steps: [Int] = []
    let (reached, reach) = AsyncStream<Void>.makeStream()
    let first = try await stage.open([AgentExtension("game", tasks: [Count(onStep: { step, _ in
      steps.append(step)
      if step == 2 {
        reach.yield()
        try await Task.sleep(for: .seconds(60))
      }
    })])])
    let count = try await stage.conversation.start(Count.self, 3)
    for await _ in reached { break }
    await first.close()

    let second = try await stage.open([AgentExtension("game", tasks: [Count(onStep: { step, _ in steps.append(step) })])])
    #expect(try await second.outcome(of: count) == .completed("Counted to 3"))
    #expect(steps == [0, 1, 2, 2, 3])
    await second.close()
  }

  @Test("tasks fail, stop and clean up")
  func taskEnds() async throws {
    var stoppedAt: [Int] = []
    let (reached, reach) = AsyncStream<Void>.makeStream()
    let harness = try await stage.open([AgentExtension("game", tasks: [Count(
      onStep: { step, context in
        if step == 1, try await context.memo("waits", as: Bool.self) == nil,
           try await context.value(of: .games) == 1 {
          reach.yield()
          try await Task.sleep(for: .seconds(60))
        }
      },
      onStop: { stoppedAt.append($0) }
    )])])
    let failing = try await stage.conversation.start(Count.self, 20)
    #expect(try await harness.outcome(of: failing) == .failed("Too high"))

    try await harness.commit { try await $0.set(.games, to: 1) }
    let stopping = try await stage.conversation.start(Count.self, 3, inBackground: true)
    for await _ in reached { break }
    let live = try #require(try await harness.inspect().tasks.first { $0.id == stopping.id })
    #expect(live.name == "count")
    #expect(live.conversationID == stage.conversation.id)
    #expect(live.isBackground)
    try await harness.stop(stopping)
    #expect(try await harness.outcome(of: stopping) == .stopped)
    #expect(stoppedAt == [1])

    await #expect(throws: AgentError(.failed, "No installed extension has a task named end_round")) {
      _ = try await stage.conversation.start(EndRound.self, true)
    }
    await harness.close()
  }

  @Test("a tool starts tasks once and waits for them")
  func toolStartsTasks() async throws {
    let play = Play { context in
      let tasks = [
        try await context.start(Count.self, 1, key: "a"), try await context.start(Count.self, 2, key: "b"),
      ]
      #expect(try await context.start(Count.self, 1, key: "a") == tasks[0])
      guard case .tasks(let ended)? = context.wake else {
        return .wait(.tasks(tasks))
      }
      #expect(Set(ended) == Set(tasks.map(\.id)))
      var outputs: [String] = []
      for task in tasks {
        if case .completed(let output) = try await context.outcome(of: task) { outputs.append(output) }
      }
      return .text(outputs.joined(separator: ", "))
    }
    let harness = try await stage.open(
      [AgentExtension("game", tools: [play], tasks: [Count()])], [.tool("play"), .text("Done.")]
    )
    try await stage.submit()
    try await harness.waitForIdle()
    #expect(try await stage.outputs() == ["Counted to 1, Counted to 2"])
    await harness.close()
  }

  // MARK: Hooks and wrappers

  @Test("beforeTool waits for a signal, then decides")
  func hookWaits() async throws {
    let (asked, ask) = AsyncStream<Int>.makeStream()
    let harness = try await stage.open(
      [AgentExtension("approval", hooks: [
        .beforeTool { _, context in
          guard let isFine = try await context.signal(.approval, key: "roll") else {
            ask.yield(context.taskID)
            return .wait(.signal(.approval, key: "roll"))
          }
          return isFine ? .run : .block("The person said no")
        },
      ])],
      [.tool("roll_dice", ["sides": 6]), .text("Done.")]
    )
    try await stage.submit()
    for await taskID in asked {
      try await harness.send(.approval, false, key: "roll", to: taskID)
      break
    }
    try await harness.waitForIdle()
    #expect(try await stage.outputs() == ["Tool call blocked: The person said no"])
    await harness.close()
  }

  @Test("tasks decide about a round and an answer, and follow a run")
  func hookTasks() async throws {
    var rounds: [AgentHook.ToolRound] = []
    var runs: [AgentHook.Run] = []
    var counted: [Int] = []
    let (asked, ask) = AsyncStream<Int>.makeStream()
    let harness = try await stage.open(
      [AgentExtension(
        "referee",
        hooks: [
          .afterTools { round, context in
            rounds.append(round)
            let entries = try await context.entries(from: round.callsEntry, to: round.resultEntries.last)
            #expect(entries.map(\.id) == [round.callsEntry] + round.resultEntries)
            return [try EndRound.request(rounds.count == 2)]
          },
          .onYield { response, _ in
            response.text == "I win." ? .decide([try AskPerson.request("Play fair")]) : .accept
          },
          .afterRun { run, _ in
            runs.append(run)
            return [try Count.request(1)]
          },
        ],
        tasks: [EndRound(), AskPerson { ask.yield($0) }, Count(onStep: { step, _ in counted.append(step) })]
      )],
      [.tool("roll_dice", ["sides": 6]), .text("I win."), .tool("roll_dice", ["sides": 4])]
    )
    let submission = try await stage.submit()
    for await taskID in asked {
      try await harness.send(.approval, false, key: "answer", to: taskID)
      break
    }
    try await harness.waitForIdle()
    #expect(rounds.count == 2)
    #expect(runs.map(\.reason) == ["terminate"])
    #expect(counted == [0, 1])
    #expect(try await stage.context().contains("Play fair"))
    #expect(try await submission.wait().reason == "answer")
    await harness.close()
    #expect(stage.errors == [])
  }

  @Test("wrappers change a tool and a section, and pass on a wait")
  func wrappers() async throws {
    var wrapped = 0
    let play = Play { context in
      context.wake == nil ? .wait(.until(.now + 0.05)) : .text("Waited")
    }
    let harness = try await stage.open(
      [
        AgentExtension("game", tools: [play], sections: [.init("rules") { _ in "Be nice" }]),
        AgentExtension("loud", wrappers: [
          .tool("roll_dice") { call, context, base in
            #expect(call.name == "roll_dice")
            #expect(call.id == context.callID)
            var result = try await base.run(["sides": 12])
            result.content.append(.text("Hooray"))
            return result
          },
          .tool("play") { _, _, base in
            wrapped += 1
            let result = try await base.run()
            #expect(result.isWaiting == (wrapped == 1))
            return result
          },
          .section("rules") { text, _ in text.map { $0.uppercased() } },
        ]),
      ],
      [.tool("roll_dice", ["sides": 6]), .tool("play"), .text("Done.")]
    )
    try await stage.submit()
    try await harness.waitForIdle()
    #expect(try await stage.outputs() == ["Rolled 12\n\nHooray", "Waited"])
    #expect(try await stage.results().first?.details == ["value": 12])
    #expect(wrapped == 2)
    #expect(try await stage.context().contains("BE NICE"))
    await harness.close()
  }

  // MARK: Conversations

  @Test("a tool asks an agent of its own")
  func childConversation() async throws {
    let play = Play { context in
      let helper = try await context.conversation(
        "helper", settings: .init(tools: .only(["roll_dice"]), instructions: "You help.")
      )
      let answer = try await helper.submit(.input("Roll", requestID: "roll")).wait()
      #expect(try await helper.submit(.input("Roll", requestID: "roll")).wait() == answer)
      #expect(try await context.conversation("helper").id == helper.id)
      return .text(answer.text ?? answer.reason)
    }
    let harness = try await stage.open(
      [AgentExtension("game", tools: [play])],
      [.tool("play"), .tool("roll_dice", ["sides": 6]), .text("The helper rolled 6"), .text("Done.")]
    )
    let submission = try await stage.submit()
    #expect(try await submission.wait().text == "Done.")
    try await harness.waitForIdle()
    #expect(try await stage.outputs() == ["The helper rolled 6"])
    await harness.close()
  }

  @Test("forks, resets, compacts and continues conversations")
  func conversations() async throws {
    var summaries: [AgentHook.Compaction] = []
    let harness = try await stage.open(
      [AgentExtension("memory", hooks: [
        .beforeCompact { compaction, _ in
          summaries.append(compaction)
          return .use("They said hello.")
        },
      ])],
      [.text("Hello."), .text("Continued.")]
    )
    try await stage.submit("Hi")
    try await harness.waitForIdle()
    let conversation = try #require(stage.conversation)
    try await harness.update(.score, in: conversation.id) { $0 = 3 }

    let copy = try await conversation.fork()
    #expect(copy.id != conversation.id)
    #expect(try await harness.value(of: .score, in: copy.id) == 3)
    #expect(try await copy.entries().count == conversation.entries().count)

    try await conversation.submit(.write(kind: "app.note", text: "The board is new"))
    #expect(try await conversation.entries(newestFirst: true, limit: 1).map(\.kind) == ["app.note"])
    try await conversation.submit(.continue())
    try await harness.waitForIdle()
    #expect(try await stage.answers().last == "Continued.")

    let usage = try await conversation.usage()
    #expect(usage.models.keys.sorted() == ["scripted/model"])
    #expect(try await harness.usage().models["scripted/model"]?.totalTokens ?? 0 > 0)

    // Everything is recent by default, which leaves nothing to summarize.
    #expect(try await conversation.compact() == false)
    try await conversation.configure(.init(compaction: .init(keepRecentTokens: 0)))
    #expect(try await conversation.compact(instructions: "Be short"))
    #expect(summaries.map(\.reason) == ["manual"])
    #expect(summaries.first?.instructions == "Be short")
    #expect(try await stage.context().contains("They said hello."))

    try await conversation.reset(handoff: "Start over")
    let messages = try await stage.context()
    #expect(messages.contains("Start over"))
    #expect(!messages.contains("They said hello."))
    #expect(try await harness.conversation(ConversationID(rawValue: 9999)) == nil)
    await harness.close()
  }

  @Test("settings choose what one conversation has")
  func conversationSettings() async throws {
    let harness = try await stage.open([AgentExtension("game", tools: [Play { _ in .text("Played") }])])
    try await stage.conversation.configure(.init(tools: .only(["play"]), maxTurns: 3))
    var state = try await stage.conversation.agent()
    #expect(state.tools == ["play"])
    #expect(state.maxTurns == 3)
    #expect(state.extensions == ["app", "files", "game"])

    try await stage.conversation.configure(
      .init(extensions: .only(["app"]), tools: .all, instructions: "Hush", maxTurns: 0)
    )
    state = try await stage.conversation.agent()
    #expect(!state.tools.contains("play"))
    #expect(state.tools.contains("roll_dice"))
    #expect(state.instructions == "Hush")
    #expect(state.maxTurns == nil)
    #expect(state.extensions == ["app"])

    try await stage.conversation.configure(.init(extensions: .except(["other"]), instructions: ""))
    state = try await stage.conversation.agent()
    #expect(state.tools.contains("play"))
    #expect(state.instructions == nil)
    await harness.close()
  }

  @Test("extensions and settings change while the agent is open")
  func reinstalls() async throws {
    let harness = try await stage.open([], [.tool("play"), .tool("play"), .text("Done.")])
    let again = Play { _ in .text("Second") }
    let first = Play { _ in
      try harness.registry.install(AgentExtension("game", tools: [again]))
      return .text("First")
    }
    try harness.registry.install(AgentExtension("game", tools: [first]))
    try harness.change(settings: .init(
      retry: .init(maxRetries: 1, baseDelay: .milliseconds(5)), compaction: .init(isEnabled: false),
      toolExecution: .sequential, followUpMode: .oneAtATime
    ))
    try await stage.submit()
    try await harness.waitForIdle()
    #expect(try await stage.outputs() == ["First", "Second"])
    try harness.registry.uninstall("game")
    #expect(try await stage.conversation.agent().extensions == ["app", "files"])
    await harness.close()
  }
}
