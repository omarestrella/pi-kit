import Foundation
import os
import Testing
@testable import PiKit

@MainActor
final class Credentials: AgentCredentials {
  var saved: [String: String]

  init(_ saved: [String: String] = ["scripted": #"{"type":"api_key","key":"test"}"#]) {
    self.saved = saved
  }

  func credential(for provider: String) -> String? {
    saved[provider]
  }

  func saveCredential(_ credential: String?, for provider: String) {
    saved[provider] = credential
  }

  func refreshCredential(for provider: String) async throws -> String {
    throw AgentError(.failed, "No sign-in to refresh for \(provider)")
  }
}

struct RollDice: AgentTool {
  struct Arguments: Decodable { var sides: Int }

  struct TooManySides: LocalizedError { var errorDescription: String? { "No dice has that many sides" } }

  let name = "roll_dice"
  let label = "Roll dice"
  let description = "Rolls a dice."
  let parameters = JSONSchema.object([.required("sides", .integer(minimum: 2))])
  let rerunsAfterRestart = true

  func run(_ arguments: Arguments, _: ToolContext) async throws -> ToolResult {
    guard arguments.sides <= 20 else {
      throw TooManySides()
    }
    return ToolResult([.text("Rolled \(arguments.sides)")], details: ["value": .integer(Int64(arguments.sides))])
  }
}

/// Runs until it is cancelled.
private struct WaitForever: AgentTool {
  struct Arguments: Decodable {}

  let name = "wait_forever"
  let label = "Wait"
  let description = "Waits."
  let parameters = JSONSchema.object()
  var rerunsAfterRestart = false
  let started: AsyncStream<Void>.Continuation
  let cancelled: AsyncStream<Void>.Continuation

  func run(_: Arguments, _: ToolContext) async throws -> ToolResult {
    started.yield()
    do {
      try await Task.sleep(for: .seconds(60))
    } catch {
      cancelled.yield()
      throw error
    }
    return .text("Waited")
  }
}

@Suite("PiAgent")
@MainActor
struct PiAgentTests {
  private func withFolders(_ use: (_ folder: URL, _ storage: URL) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("pi-kit-\(UUID().uuidString)", isDirectory: true)
    let folder = root.appendingPathComponent("folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try await use(folder, root.appendingPathComponent("storage", isDirectory: true))
  }

  private func prompt(_ requestID: String, _ text: String) -> AgentPrompt {
    AgentPrompt(
      conversationID: "conversation-1", requestID: requestID, text: text, provider: "scripted",
      modelID: "model", reasoning: "none"
    )
  }

  private func tools(in updates: [TranscriptUpdate]) -> [TranscriptRow.Tool] {
    updates.flatMap(\.rows).compactMap { if case .tool(let row) = $0 { row } else { nil } }
  }

  @Test("runs a scripted turn that edits the folder and calls Swift tools")
  func scriptedTurn() async throws {
    try await withFolders { folder, storage in
      try Data(#"{ "name": "app" }"#.utf8).write(to: folder.appendingPathComponent("package.json"))
      var updates: [TranscriptUpdate] = []
      var changed: [String] = []
      var logs: [String] = []
      let agent = try await PiAgent(
        .init(folder: folder, storage: storage, instructions: "You make apps.", tools: [RollDice()]),
        credentials: Credentials(),
        events: .init(
          transcript: { updates.append($0) }, filesChanged: { changed += $0 }, log: { logs.append($0) }
        ),
        scripted: [
          .tool("read", ["path": "package.json"]),
          .tool("write", ["path": "src/App.tsx", "content": "export default 1\n"]),
          .tool("roll_dice", ["sides": 1]),
          .tool("roll_dice", ["sides": 21]),
          .tool("roll_dice", ["sides": 6]),
          .text("I made the app."),
        ]
      )
      try await agent.watch(conversationID: "conversation-1")
      _ = try await agent.submit(prompt("request-1", "Make an app"))
      try await agent.waitForIdle()

      #expect(
        try String(contentsOf: folder.appendingPathComponent("src/App.tsx"), encoding: .utf8)
          == "export default 1\n"
      )
      #expect(changed == ["src/App.tsx"])

      let rolls = tools(in: updates).filter { $0.name == "roll_dice" && [.done, .failed].contains($0.status) }
      #expect(rolls.map(\.status) == [.failed, .failed, .done])
      #expect(rolls.first?.output?.contains("Validation failed") == true)
      #expect(rolls.dropFirst().first?.output == "No dice has that many sides")
      #expect(rolls.last?.label == "Roll dice")
      #expect(rolls.last?.output == "Rolled 6")
      #expect(rolls.last?.details == ["value": 6])

      let said = updates.flatMap(\.rows).contains {
        if case .assistant(let row) = $0 { row.text == "I made the app." } else { false }
      }
      #expect(said)
      #expect(updates.last?.status == AgentStatus(busy: false))
      #expect(FileManager.default.fileExists(atPath: storage.appendingPathComponent("agent.sqlite").path))

      await agent.close()
      #expect(!logs.contains { $0.hasPrefix("[error]") }, "\(logs)")
    }
  }

  @Test("stopping the agent cancels the Swift tool it is waiting for", .timeLimit(.minutes(1)))
  func stopCancelsTool() async throws {
    try await withFolders { folder, storage in
      let (started, start) = AsyncStream<Void>.makeStream()
      let (cancelled, cancel) = AsyncStream<Void>.makeStream()
      let agent = try await PiAgent(
        .init(
          folder: folder, storage: storage, instructions: "",
          tools: [WaitForever(started: start, cancelled: cancel)]
        ),
        credentials: Credentials(), events: .init(), scripted: [.tool("wait_forever")]
      )
      _ = try await agent.submit(prompt("request-1", "Wait"))
      for await _ in started { break }
      try await agent.stop(conversationID: "conversation-1")
      for await _ in cancelled { break }
      try await agent.waitForIdle()
      await agent.close()
    }
  }

  @Test("reads the app's own files and never sees hidden ones")
  func readOnlyAndHidden() async throws {
    try await withFolders { folder, storage in
      try FileManager.default.createDirectory(
        at: folder.appendingPathComponent(".git"), withIntermediateDirectories: true
      )
      try Data("secret".utf8).write(to: folder.appendingPathComponent(".git/HEAD"))
      var updates: [TranscriptUpdate] = []
      let agent = try await PiAgent(
        .init(
          folder: folder, storage: storage, instructions: "",
          readOnlyFolder: .init(path: ".app/skills", files: ["games/SKILL.md": "Make it fun"]),
          hiddenNames: [".git", ".app"]
        ),
        credentials: Credentials(), events: .init(transcript: { updates.append($0) }),
        scripted: [
          .tool("read", ["path": ".app/skills/games/SKILL.md"]), .tool("read", ["path": ".git/HEAD"]),
          .text("Done."),
        ]
      )
      try await agent.watch(conversationID: "conversation-1")
      _ = try await agent.submit(prompt("request-1", "Read"))
      try await agent.waitForIdle()

      let reads = tools(in: updates).filter { [.done, .failed].contains($0.status) }
      #expect(reads.map(\.status) == [.done, .failed])
      #expect(reads.first?.output?.contains("Make it fun") == true)
      #expect(reads.last?.output?.contains("secret") == false)
      await agent.close()
    }
  }

  @Test("reopening the database keeps the conversation")
  func reopens() async throws {
    try await withFolders { folder, storage in
      let configuration = PiAgent.Configuration(folder: folder, storage: storage, instructions: "")
      let first = try await PiAgent(
        configuration, credentials: Credentials(), events: .init(), scripted: [.text("Hello there.")]
      )
      _ = try await first.submit(prompt("request-1", "Hi"))
      try await first.waitForIdle()
      await first.close()

      var rows: [TranscriptRow] = []
      let second = try await PiAgent(
        configuration, credentials: Credentials(), events: .init(transcript: { rows += $0.rows })
      )
      #expect(try await second.conversationIDs() == ["conversation-1"])
      try await second.watch(conversationID: "conversation-1")

      #expect(rows.count == 2)
      if case .user(let row) = rows.first { #expect(row.text == "Hi") } else { Issue.record("no prompt") }
      if case .assistant(let row) = rows.last { #expect(row.text == "Hello there.") } else { Issue.record("no reply") }
      await second.close()
    }
  }

  @Test("unfinished work waits for resume when the app asks", .timeLimit(.minutes(1)))
  func opensWithoutResuming() async throws {
    try await withFolders { folder, storage in
      let (starts, started) = AsyncStream.makeStream(of: Void.self)
      let (_, cancelled) = AsyncStream.makeStream(of: Void.self)
      let tool = WaitForever(rerunsAfterRestart: true, started: started, cancelled: cancelled)
      var runs = starts.makeAsyncIterator()
      var updates: [TranscriptUpdate] = []

      func open(resumesWork: Bool) async throws -> PiAgent {
        try await PiAgent(
          .init(folder: folder, storage: storage, instructions: "Test.", tools: [tool], resumesWork: resumesWork),
          credentials: Credentials(), events: .init(transcript: { updates.append($0) }),
          scripted: [.tool("wait_forever")]
        )
      }

      // Pi reruns the tool of an agent that went away without closing.
      let first = try await open(resumesWork: true)
      _ = try await first.submit(prompt("request-1", "Wait"))
      await runs.next()
      first.runtime.close()

      let second = try await open(resumesWork: false)
      try await second.watch(conversationID: "conversation-1")
      #expect(!updates.isEmpty)
      var ranAgain = false
      let rerun = Task { @MainActor in
        await runs.next()
        ranAgain = true
      }
      try await Task.sleep(for: .milliseconds(500))
      #expect(!ranAgain)

      try await second.resume()
      await rerun.value
      #expect(ranAgain)
      await second.close()
    }
  }

  @Test("refuses a model whose provider has no credential")
  func missingCredential() async throws {
    try await withFolders { folder, storage in
      let agent = try await PiAgent(
        .init(folder: folder, storage: storage, instructions: ""), credentials: Credentials([:]),
        events: .init(), scripted: []
      )
      await #expect(throws: AgentError(.missingCredentials, "Connect scripted before using model")) {
        try await agent.submit(prompt("request-1", "Hi"))
      }
      await agent.close()
    }
  }

  @Test("lists models only for providers with a saved key")
  func models() async throws {
    #expect(try await PiAgent.models(credentials: Credentials([:])).isEmpty)

    let key = #"{"type":"api_key","key":"test-key"}"#
    let models = try await PiAgent.models(credentials: Credentials(["anthropic": key]))

    #expect(!models.isEmpty)
    #expect(Set(models.map(\.provider)) == ["anthropic"])
  }

  @Test("a provider the app describes answers a prompt, and its models can change")
  func customProvider() async throws {
    let (asked, ask) = AsyncStream<String>.makeStream()
    let server = try await TestServer { request in
      ask.yield(request)
      let answer = """
      data: {"id":"1","object":"chat.completion.chunk","created":1,"model":"small","choices":[{"index":0,"delta":{"role":"assistant","content":"Hello from the Mac"},"finish_reason":null}]}

      data: {"id":"1","object":"chat.completion.chunk","created":1,"model":"small","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

      data: [DONE]


      """
      return [.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" + answer)]
    }
    var models: [ModelProvider.Model] = []
    let local = ModelProvider(
      id: "local", name: "Local", baseURL: URL(string: "\(server.url)/v1")!, api: .openAICompletions,
      needsCredential: false
    ) { models }

    try await withFolders { folder, storage in
      let agent = try await PiAgent(
        .init(folder: folder, storage: storage, instructions: "Be brief.", providers: [local]),
        credentials: Credentials([:]), events: .init()
      )
      var prompt = prompt("request-1", "Hi")
      prompt.provider = "local"
      prompt.modelID = "small"
      await #expect(throws: AgentError(.unknownModel, "local/small is not an available model")) {
        try await agent.submit(prompt)
      }

      models = [.init(id: "small", name: "Small", contextWindow: 32_000, maxOutputTokens: 4000)]
      #expect(try await PiAgent.models(providers: [local], credentials: Credentials([:])).map(\.id) == ["small"])

      let submission = try await agent.submit(prompt)
      #expect(try await agent.answer(toSubmission: submission).text == "Hello from the Mac")
      await agent.close()
    }
    let request = await asked.first { _ in true }
    #expect(request?.hasPrefix("POST /v1/chat/completions") == true)
  }

  @Test("an answer whose connection drops is asked for again", .timeLimit(.minutes(1)))
  func droppedConnection() async throws {
    let requests = OSAllocatedUnfairLock(initialState: 0)
    let server = try await TestServer { _ in
      let isFirst = requests.withLock { count in
        count += 1
        return count == 1
      }
      let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
      func chunk(_ choice: String) -> String {
        #"data: {"id":"1","object":"chat.completion.chunk","created":1,"model":"small","choices":[\#(choice)]}"# + "\n\n"
      }
      if isFirst {
        let part = chunk(#"{"index":0,"delta":{"role":"assistant","content":"Hello fr"},"finish_reason":null}"#)
        return [.send(head + "Content-Length: 100000\r\n\r\n" + part), .hangUp]
      }
      let answer = chunk(#"{"index":0,"delta":{"role":"assistant","content":"Hello again"},"finish_reason":null}"#)
        + chunk(#"{"index":0,"delta":{},"finish_reason":"stop"}"#) + "data: [DONE]\n\n"
      return [.send(head + "Connection: close\r\n\r\n" + answer)]
    }
    let local = ModelProvider(
      id: "local", name: "Local", baseURL: URL(string: "\(server.url)/v1")!, api: .openAICompletions,
      needsCredential: false
    ) { [.init(id: "small", name: "Small", contextWindow: 32_000, maxOutputTokens: 4000)] }

    try await withFolders { folder, storage in
      var updates: [TranscriptUpdate] = []
      let agent = try await PiAgent(
        .init(
          folder: folder, storage: storage, instructions: "Be brief.", providers: [local],
          settings: .init(retry: .init(maxRetries: 1, baseDelay: .milliseconds(5)))
        ),
        credentials: Credentials([:]), events: .init(transcript: { updates.append($0) })
      )
      var prompt = prompt("request-1", "Hi")
      prompt.provider = "local"
      prompt.modelID = "small"
      let submission = try await agent.submit(prompt)
      #expect(try await agent.answer(toSubmission: submission).text == "Hello again")

      // The transcript shows the whole answer, not the part before it too.
      try await agent.watch(conversationID: "conversation-1")
      let answers = updates.last?.rows.compactMap { row in
        if case .assistant(let answer) = row { answer.text } else { nil }
      }
      #expect(answers == ["Hello again"])
      await agent.close()
    }
    #expect(requests.withLock { $0 } == 2)
  }
}

@Suite("JSONSchema")
struct JSONSchemaTests {
  @Test("keeps properties in the order they are written")
  func order() {
    let schema = JSONSchema.object([
      .required("url", .string(maxLength: 9, description: #"An "http" URL"#)),
      .optional("mode", .oneOf(["b", "a"])),
      .optional("areas", .array(of: .boolean(), minItems: 1)),
    ])
    #expect(schema.json == #"{"type":"object","required":["url"],"properties":{"url":{"type":"string","maxLength":9,"description":"An \"http\" URL"},"mode":{"anyOf":[{"type":"string","const":"b"},{"type":"string","const":"a"}]},"areas":{"type":"array","items":{"type":"boolean"},"minItems":1}}}"#)
  }
}

@Suite("FolderFiles")
struct FolderFilesTests {
  @Test("refuses paths that leave the folder, including through symbolic links")
  func confinement() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("pi-kit-files-\(UUID().uuidString)", isDirectory: true)
    let outside = FileManager.default.temporaryDirectory
      .appendingPathComponent("pi-kit-outside-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.removeItem(at: root)
      try? FileManager.default.removeItem(at: outside)
    }
    try FileManager.default.createSymbolicLink(
      at: root.appendingPathComponent("link"), withDestinationURL: outside
    )
    let files = FolderFiles(root: root)

    for path in ["../x", "/etc/hosts", "a/../../x", "./a", "a//b"] {
      #expect(throws: FolderFiles.Failure.self) { try files.url(path) }
    }
    #expect(throws: FolderFiles.Failure.self) { try files.write("link/escape.txt", Data()) }
    #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("escape.txt").path))

    try files.write("src/a.txt", Data("a".utf8))
    #expect(try files.readText("src/a.txt") == "a")
    #expect(try files.list("src").map { $0["name"] as? String } == ["a.txt"])
  }
}
