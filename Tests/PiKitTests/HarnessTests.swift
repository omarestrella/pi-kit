import Foundation
import os
import Testing
@testable import PiKit

/// Runs until it is cancelled.
private struct WaitForever: AgentTool {
  struct Arguments: Decodable {}

  let name = "wait_forever"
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

@Suite("Harness", .timeLimit(.minutes(1)))
@MainActor
struct HarnessTests {
  private let stage: Stage

  init() throws { stage = try Stage() }

  @Test("runs a scripted turn that edits the folder and calls Swift tools")
  func scriptedTurn() async throws {
    try Data(#"{ "name": "app" }"#.utf8).write(to: stage.folder.appendingPathComponent("package.json"))
    let harness = try await stage.open([], [
      .tool("read", ["path": "package.json"]),
      .tool("write", ["path": "src/App.tsx", "content": "export default 1\n"]),
      .tool("roll_dice", ["sides": 1]),
      .tool("roll_dice", ["sides": 21]),
      .tool("roll_dice", ["sides": 6]),
      .text("I made the app."),
    ])
    #expect(try await stage.submit("Make an app").wait().text == "I made the app.")

    let source = stage.folder.appendingPathComponent("src/App.tsx")
    #expect(try String(contentsOf: source, encoding: .utf8) == "export default 1\n")
    #expect(stage.changed == ["src/App.tsx"])

    let results = try await stage.results()
    #expect(results.first?.text.contains(#""name": "app""#) == true)
    let rolls = results.filter { $0.toolName == "roll_dice" }
    #expect(rolls.map(\.isError) == [true, true, false])
    #expect(rolls[0].text.contains("Validation failed"))
    #expect(rolls[1].text == "No dice has that many sides")
    #expect(rolls[2].text == "Rolled 6")
    #expect(rolls[2].details == ["value": 6])
    await harness.close()
    #expect(stage.errors == [])
  }

  @Test("a watch has the conversation so far, what it does now, and ends with the harness")
  func watches() async throws {
    let (started, start) = AsyncStream<Void>.makeStream()
    let (_, cancel) = AsyncStream<Void>.makeStream()
    let harness = try await stage.open(
      [AgentExtension("wait", tools: [WaitForever(started: start, cancelled: cancel)])], [.tool("wait_forever")]
    )
    let prompt = SubmissionDraft.Entry(kind: "app.prompt", data: ["text": "Wait"])
    try await stage.conversation.submit(.input("Wait, please", entry: prompt))
    for await _ in started { break }
    let queued = try await stage.conversation.submit(.input("And then?", requestID: "next", entry: prompt))

    var last = ConversationView()
    for try await view in stage.conversation.watch() {
      last = view
      if view.live.tools.first?.status == .running, !view.inbox.isEmpty { break }
    }
    let entry = try #require(last.entries.first { $0.kind == "app.prompt" })
    #expect(entry.data == ["text": "Wait"])
    #expect(entry.messages.map(\.text) == ["Wait, please"])
    #expect(last.entries.last?.messages.first?.content == [
      .toolCall(.init(id: last.live.tools[0].id, name: "wait_forever", arguments: [:])),
    ])
    #expect(last.live.run != nil)
    #expect(last.inbox.map(\.id) == [queued.id])
    #expect(last.inbox.first?.entry?.data == ["text": "Wait"])

    let work = try await harness.inspect()
    #expect(work.submissions.map(\.isQueued) == [false, true])
    #expect(work.submissions.last?.requestID == "next")
    #expect(try await queued.abort() == .aborted)
    #expect(try await queued.wait().reason == "aborted")

    var isIdle = false
    for try await view in stage.conversation.watch() {
      if view.live.run == nil {
        isIdle = true
        #expect(view.live.runFailure?.reason == "aborted")
        Task { await harness.close() }
      } else if view.inbox.isEmpty {
        try await stage.conversation.abort()
      }
    }
    #expect(isIdle)
    #expect(stage.errors == [])
  }

  @Test("a submission can refuse a busy or an idle conversation")
  func refusals() async throws {
    let (started, start) = AsyncStream<Void>.makeStream()
    let (_, cancel) = AsyncStream<Void>.makeStream()
    let harness = try await stage.open(
      [AgentExtension("wait", tools: [WaitForever(started: start, cancelled: cancel)])], [.tool("wait_forever")]
    )
    func code(_ draft: SubmissionDraft) async -> AgentError.Code? {
      do {
        try await stage.conversation.submit(draft)
        return nil
      } catch {
        return (error as? AgentError)?.code
      }
    }
    #expect(await code(.input("Hi", whenIdle: .reject)) == .idle)
    try await stage.submit()
    for await _ in started { break }
    #expect(await code(.input("Hi", whenBusy: .reject)) == .busy)
    #expect(await code(.continue()) == .busy)
    await harness.close()
  }

  @Test("stopping the conversation cancels the Swift tool it is waiting for")
  func stopCancelsTool() async throws {
    let (started, start) = AsyncStream<Void>.makeStream()
    let (cancelled, cancel) = AsyncStream<Void>.makeStream()
    let harness = try await stage.open(
      [AgentExtension("wait", tools: [WaitForever(started: start, cancelled: cancel)])], [.tool("wait_forever")]
    )
    try await stage.submit()
    for await _ in started { break }
    try await stage.conversation.abort()
    for await _ in cancelled { break }
    try await harness.waitForIdle()
    await harness.close()
  }

  @Test("reads the app's own files and never sees hidden ones")
  func readOnlyAndHidden() async throws {
    let git = stage.folder.appendingPathComponent(".git")
    try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
    try Data("secret".utf8).write(to: git.appendingPathComponent("HEAD"))
    let harness = try await stage.open(
      models: .scripted([
        .tool("read", ["path": ".app/skills/games/SKILL.md"]), .tool("read", ["path": ".git/HEAD"]), .text("Done."),
      ], in: stage.runtime()),
      environment: FolderEnvironment(
        stage.folder, readOnlyFolder: .init(path: ".app/skills", files: ["games/SKILL.md": "Make it fun"]),
        hiddenNames: [".git", ".app"]
      )
    )
    _ = try await stage.submit().wait()
    let reads = try await stage.results()
    #expect(reads.map(\.isError) == [false, true])
    #expect(reads.first?.text.contains("Make it fun") == true)
    #expect(reads.last?.text.contains("secret") == false)
    await harness.close()
  }

  @Test("opening the storage again keeps the conversation")
  func reopens() async throws {
    let first = try await stage.open([], [.text("Hello there.")])
    _ = try await stage.submit("Hi").wait()
    await first.close()
    await #expect(throws: AgentError(.failed, "The harness is closed")) { try await first.inspect() }

    let second = try await stage.open()
    let texts = try await stage.conversation.entries().flatMap(\.messages).filter { $0.role != .system }.map(\.text)
    #expect(texts == ["Hi", "Hello there."])
    await second.close()
  }

  @Test("unfinished work waits for resume")
  func opensWithoutResuming() async throws {
    let (starts, started) = AsyncStream.makeStream(of: Void.self)
    let (_, cancelled) = AsyncStream.makeStream(of: Void.self)
    let wait = AgentExtension(
      "wait", tools: [WaitForever(rerunsAfterRestart: true, started: started, cancelled: cancelled)]
    )
    var runs = starts.makeAsyncIterator()

    // Pi reruns the tool of an app that went away without closing.
    let first = try await stage.open([wait], [.tool("wait_forever")])
    try await stage.submit()
    await runs.next()
    first.models.runtime.close()

    let second = try await stage.open([wait], resumes: false)
    #expect(try await !stage.conversation.entries().isEmpty)
    var ranAgain = false
    let rerun = Task { @MainActor in
      await runs.next()
      ranAgain = true
    }
    try await Task.sleep(for: .milliseconds(500))
    #expect(!ranAgain)

    try second.resume()
    await rerun.value
    #expect(ranAgain)
    await second.close()
  }

  @Test("two harnesses of one runtime keep to their own folders and storage")
  func sharedRuntime() async throws {
    let other = try Stage()
    let runtime = try stage.runtime()
    func open(_ stage: Stage, _ text: String) async throws -> Harness {
      try await stage.open(
        models: .scripted([.tool("write", ["path": "a.txt", "content": .string(text)]), .text(text)], in: runtime),
        environment: FolderEnvironment(stage.folder)
      )
    }
    let harnesses = try await [open(stage, "one"), open(other, "two")]
    let answers = try await [stage.submit(), other.submit()]
    #expect(try await answers[0].wait().text == "one")
    await harnesses[0].close()
    #expect(try await answers[1].wait().text == "two")
    await harnesses[1].close()
    for (stage, text) in [(stage, "one"), (other, "two")] {
      #expect(try String(contentsOf: stage.folder.appendingPathComponent("a.txt"), encoding: .utf8) == text)
    }
  }

  @Test("models, registries and runtimes go away with their last use")
  func lifetimes() async throws {
    weak var runtime: PiRuntime?
    weak var registry: Registry?
    do {
      let harness = try await stage.open([], [.text("Hello.")])
      _ = try await stage.submit().wait()
      runtime = harness.models.runtime
      registry = harness.registry
      await harness.close()
    }
    // Pi's last timers may hold on for a moment.
    for _ in 0 ..< 100 where runtime != nil || registry != nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(registry == nil)
    #expect(runtime == nil)
  }
}

@Suite("Models", .timeLimit(.minutes(1)))
@MainActor
struct ModelsTests {
  @Test("lists models only for providers with a saved key")
  func available() async throws {
    let credentials = Credentials()
    let models = try Models(credentials: credentials, in: PiRuntime())
    #expect(try await models.available().isEmpty)

    credentials.saved["anthropic"] = #"{"type":"api_key","key":"test-key"}"#
    let available = try await models.available()
    #expect(Set(available.map(\.provider)) == ["anthropic"])
    let first = try #require(available.first)
    #expect(try models.model(first.id, provider: "anthropic") == first)
    #expect(try models.model("nothing", provider: "anthropic") == nil)
  }

  @Test("refuses two providers of one name")
  func duplicates() throws {
    #expect(throws: AgentError(.failed, "There is already a provider named openai")) {
      try Models([.openAI, .openAI], credentials: Credentials(), in: PiRuntime())
    }
  }

  @Test("a provider the app describes answers, and its models can change")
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
    var list: [ModelProvider.Model] = []
    let local = ModelProvider(
      id: "local", name: "Local", baseURL: URL(string: "\(server.url)/v1")!, api: .openAICompletions,
      needsCredential: false
    ) { list }

    let models = try Models([local], credentials: Credentials(), in: PiRuntime())
    #expect(try models.model("small", provider: "local") == nil)
    list = [.init(id: "small", name: "Small", contextWindow: 32_000, maxOutputTokens: 4000)]
    #expect(try await models.available().map(\.id) == ["small"])

    let stage = try Stage()
    let harness = try await stage.open(models: models, model: .init(provider: "local", id: "small"))
    #expect(try await stage.submit().wait().text == "Hello from the Mac")
    await harness.close()
    let request = await asked.first { _ in true }
    #expect(request?.hasPrefix("POST /v1/chat/completions") == true)
  }

  @Test("an answer whose connection drops is asked for again")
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

    let stage = try Stage()
    let harness = try await stage.open(
      models: Models([local], credentials: Credentials(), in: stage.runtime()),
      model: .init(provider: "local", id: "small"),
      settings: .init(retry: .init(maxRetries: 1, baseDelay: .milliseconds(5)))
    )
    #expect(try await stage.submit().wait().text == "Hello again")
    await harness.close()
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

  @Test("says when an object can have other properties")
  func additionalProperties() {
    #expect(JSONSchema.object().json == #"{"type":"object","properties":{}}"#)
    #expect(
      JSONSchema.object(additionalProperties: true).json
        == #"{"type":"object","properties":{},"additionalProperties":true}"#
    )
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
