import Foundation
import JavaScriptCore
import Network
import Testing
@testable import PiKit

@MainActor
private final class NoCredentials: AgentCredentials {
  func credential(for _: String) -> String? { nil }
  func saveCredential(_: String?, for _: String) {}
  func refreshCredential(for _: String) async throws -> String { "" }
}

/// Answers every connection with what `answer` makes of the request's text.
/// Give small answers a content type: without one, `URLSession` waits for more
/// bytes to guess it from.
final class TestServer: Sendable {
  /// `hold` goes on when its stream has something, and `hangUp` closes the
  /// connection there.
  enum Step { case send(String), hold(AsyncStream<Void>), hangUp }

  private let listener: NWListener
  let closed: AsyncStream<Void>

  init(answer: @escaping @Sendable (String) -> [Step]) async throws {
    let listener = try NWListener(using: .tcp, on: .any)
    let (closed, close) = AsyncStream<Void>.makeStream()
    self.listener = listener
    self.closed = closed
    listener.newConnectionHandler = { connection in
      connection.start(queue: .global())
      connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
        let steps = answer(String(decoding: data ?? Data(), as: UTF8.self))
        Task {
          for step in steps {
            switch step {
            case .send(let text):
              connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
            case .hold(let stream):
              for await _ in stream { break }
            case .hangUp:
              connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
              return
            }
          }
          // Hanging up first could lose what was just sent.
          connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
            close.yield()
            connection.cancel()
          }
        }
      }
    }
    await withCheckedContinuation { continuation in
      listener.stateUpdateHandler = { state in
        if case .ready = state {
          listener.stateUpdateHandler = nil
          continuation.resume()
        }
      }
      listener.start(queue: .global())
    }
  }

  var url: String { "http://127.0.0.1:\(listener.port!.rawValue)" }

  deinit { listener.cancel() }
}

/// Runs scripts against the bundle's own web platform, in JavaScriptCore.
@Suite("Platform", .timeLimit(.minutes(1)))
@MainActor
struct PlatformTests {
  private final class Logs { var lines: [String] = [] }

  private let logs = Logs()
  private let runtime: AgentRuntime

  init() throws {
    let scratch = FileManager.default.temporaryDirectory
      .appendingPathComponent("pi-kit-platform-\(UUID().uuidString)", isDirectory: true)
    runtime = try AgentRuntime(
      folder: scratch, storage: scratch, credentials: NoCredentials(),
      events: .init(log: { [logs] in logs.lines.append($0) })
    )
  }

  /// The JSON of what the body of an async function returns.
  private func run(_ body: String) async throws -> String {
    let context = runtime.host.context
    let object = try #require(
      context.evaluateScript("({ async run() { return JSON.stringify(await (async () => { \(body) })()) } })")
    )
    return try await runtime.host.call(object, "run", "")
  }

  @Test("parses URLs", arguments: [
    ("https://Example.com", "https://example.com/"),
    ("HTTPS://example.com:443/a/../b?q=1#top", "https://example.com/b?q=1#top"),
    ("http://user:pass@example.com:8080/", "http://user:pass@example.com:8080/"),
    ("https://example.com/a b", "https://example.com/a%20b"),
    ("https://0x7f.1/", "https://127.0.0.1/"),
    ("https://2130706433", "https://127.0.0.1/"),
    ("https://1.2.3.4.", "https://1.2.3.4/"),
    ("https://[::1]:81/", "https://[::1]:81/"),
    ("mailto:a@example.com", "mailto:a@example.com"),
  ])
  func urls(_ input: String, _ href: String) async throws {
    #expect(try await run("return new URL('\(input)').href") == "\"\(href)\"")
  }

  @Test("refuses text that is not a URL", arguments: ["", "example.com", "/path", "https://", "https://999.1.1.1"])
  func invalidURLs(_ input: String) async throws {
    #expect(try await run("return URL.canParse('\(input)')") == "false")
    await #expect(throws: AgentError.self) { try await run("new URL('\(input)')") }
  }

  @Test("resolves and changes URLs")
  func changesURLs() async throws {
    #expect(try await run("""
    const url = new URL("../c?x=1", "https://user:pass@example.com/a/b/d#old");
    url.username = ""; url.password = "";
    url.searchParams.append("y", "a b");
    const first = url.href;
    url.search = "q=100%25 é"; url.hash = "end";
    return [first, url.href, url.searchParams.get("q"), url.origin, url.host];
    """) == #"["https://example.com/a/c?x=1&y=a+b","https://example.com/a/c?q=100%25%20%C3%A9#end","100% é","https://example.com","example.com"]"#)
  }

  @Test("runs timers, clocks and random numbers")
  func system() async throws {
    #expect(try await run("""
    const calls = [];
    const start = performance.now();
    const cancelled = setTimeout(() => calls.push("cancelled"), 5);
    clearTimeout(cancelled);
    setTimeout(() => calls.push("late"), 40);
    setTimeout((value) => calls.push(value), 1, "soon");
    setImmediate((value) => calls.push(value), "immediate");
    queueMicrotask(() => calls.push("microtask"));
    await new Promise((resolve) => setTimeout(resolve, 80));
    const bytes = crypto.getRandomValues(new Uint8Array(64));
    return [calls, performance.now() - start >= 79, new Set(bytes).size > 8,
      /^[0-9a-f-]{36}$/.test(crypto.randomUUID())];
    """) == #"[["microtask","immediate","soon","late"],true,true,true]"#)
  }

  @Test("logs messages and uncaught errors")
  func logging() async throws {
    _ = try await run("""
    console.warn("careful", { a: 1 }, new TypeError("bad", { cause: "why" }));
    setTimeout(() => { throw new Error("lost") }, 0);
    await new Promise((resolve) => setTimeout(resolve, 20));
    """)
    #expect(logs.lines == [
      #"[warn] careful {"a":1} TypeError: bad (caused by why)"#, "[error] Uncaught Error: lost",
    ])
  }

  @Test("sends a request and streams the answer as it arrives")
  func streams() async throws {
    let (seen, see) = AsyncStream<Void>.makeStream()
    let server = try await TestServer { request in
      if request.hasPrefix("GET /seen") {
        see.yield()
        return [.send("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")]
      }
      let isRight = request.hasPrefix("POST /chat HTTP/1.1")
        && request.lowercased().contains("authorization: bearer key") && !request.lowercased().contains("cookie:")
      return [
        .send("HTTP/1.1 201 Created\r\nContent-Type: text/event-stream\r\nX-Right: \(isRight)\r\nSet-Cookie: a=1\r\nTransfer-Encoding: chunked\r\n\r\n4\r\none\n\r\n"),
        .hold(seen), .send("6\r\ntwo é\r\n"), .send("0\r\n\r\n"),
      ]
    }
    #expect(try await run("""
    const response = await fetch("\(server.url)/chat", {
      method: "POST", headers: { authorization: "Bearer key" }, body: "{}",
    });
    const reader = response.body.getReader();
    const decoder = new TextDecoder();
    const first = decoder.decode((await reader.read()).value, { stream: true });
    // The server sends the rest only now, so the first part came on its own.
    await fetch("\(server.url)/seen");
    let rest = "";
    for (let next; !(next = await reader.read()).done;) rest += decoder.decode(next.value, { stream: true });
    return [response.status, response.headers.get("X-Right"), first, rest];
    """) == #"[201,"true","one\n","two é"]"#)
  }

  @Test("follows, refuses or returns a redirect as asked")
  func redirects() async throws {
    let server = try await TestServer { request in
      request.hasPrefix("GET /old")
        ? [.send("HTTP/1.1 302 Found\r\nLocation: /new\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")]
        : [.send("HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\nnew")]
    }
    #expect(try await run("""
    const url = "\(server.url)/old";
    const followed = await fetch(url);
    const manual = await fetch(url, { redirect: "manual" });
    const refused = await fetch(url, { redirect: "error" }).catch((error) => error.message);
    return [followed.url.endsWith("/new"), await followed.text(), manual.status, manual.headers.get("location"), refused];
    """) == #"[true,"new",302,"/new","The server redirected the request"]"#)
  }

  @Test("a redirect takes keys along only within the same origin")
  func redirectedKeys() async throws {
    let answer: @Sendable (String) -> [TestServer.Step] = { request in
      let text = request.lowercased()
      let seen = ["x-api-key", "authorization", "x-custom", "content-type"].filter { text.contains("\($0):") }.joined(separator: " ")
      if request.hasPrefix("POST /again") {
        return [.send("HTTP/1.1 307 Temporary Redirect\r\nLocation: /end\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")]
      }
      return [.send("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(seen.utf8.count)\r\nConnection: close\r\n\r\n\(seen)")]
    }
    let other = try await TestServer(answer: answer)
    let elsewhere = "\(other.url)/again"
    let server = try await TestServer { request in
      request.hasPrefix("POST /away")
        ? [.send("HTTP/1.1 307 Temporary Redirect\r\nLocation: \(elsewhere)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")]
        : answer(request)
    }
    #expect(try await run("""
    const init = { method: "POST", body: "{}", headers: {
      "x-api-key": "key", authorization: "Bearer key", "x-custom": "key", "content-type": "application/json",
    } };
    const away = await fetch("\(server.url)/away", init);
    const same = await fetch("\(server.url)/again", init);
    return [await away.text(), (await same.text()).includes("x-api-key")];
    """) == #"["content-type",true]"#)
  }

  @Test("closes the connection when the request is aborted")
  func aborts() async throws {
    let server = try await TestServer { _ in
      [.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 100\r\n\r\npart")]
    }
    #expect(try await run("""
    const controller = new AbortController();
    const response = await fetch("\(server.url)", { signal: controller.signal });
    setTimeout(() => controller.abort(), 20);
    return response.text().catch((error) => error.name);
    """) == #""AbortError""#)
    for await _ in server.closed { break }
  }

  @Test("receives a large answer that is read slowly")
  func backpressure() async throws {
    let body = String(repeating: "0123456789abcdef", count: 256 * 1024)
    let server = try await TestServer { _ in
      [.send("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body)]
    }
    #expect(try await run("""
    const response = await fetch("\(server.url)");
    await new Promise((resolve) => setTimeout(resolve, 100));
    const text = await response.text();
    return [text.length, text === "0123456789abcdef".repeat(\(256 * 1024))];
    """) == "[4194304,true]")
  }

  @Test("reports a server that cannot be reached")
  func unreachable() async throws {
    #expect(try await run("""
    return fetch("http://127.0.0.1:1/").catch((error) => error instanceof TypeError && error.message.length > 0);
    """) == "true")
  }

  @Test("calls a dropped connection a network error, which Pi tries again")
  func droppedConnection() async throws {
    let server = try await TestServer { _ in
      [.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 100\r\n\r\npart"), .hangUp]
    }
    let message = try await run("return (await fetch('\(server.url)')).text().catch((error) => error.message)")
    #expect(message.hasPrefix("\"Network error: "))
  }

  @Test("only failures that can pass are worded as network errors", arguments: [
    (URLError.Code.networkConnectionLost, true), (.notConnectedToInternet, true), (.timedOut, true),
    (.serverCertificateUntrusted, false), (.appTransportSecurityRequiresSecureConnection, false),
    (.badServerResponse, false),
  ])
  func failureWords(code: URLError.Code, isTemporary: Bool) {
    #expect(HTTPClient.message(for: URLError(code)).hasPrefix("Network error: ") == isTemporary)
  }

  @Test("closing ends calls that are waiting")
  func closing() async throws {
    let waiting = Task { try await run("await new Promise(() => {})") }
    try await Task.sleep(for: .milliseconds(20))
    runtime.close()
    await #expect(throws: CancellationError.self) { try await waiting.value }
    await #expect(throws: CancellationError.self) { try await run("return 1") }
  }
}

@Suite("AgentDatabase")
struct AgentDatabaseTests {
  @Test("keeps values, reports errors, and reopens")
  func values() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("pi-kit-\(UUID().uuidString).sqlite")
    defer {
      for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: url.path + suffix)
      }
    }
    let database = try AgentDatabase(url: url)
    _ = try database.rows("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT, size REAL) STRICT")
    _ = try database.rows("INSERT INTO items VALUES (?, ?, ?)", [1.0, "a\0é", 1.5])
    _ = try database.rows("INSERT INTO items VALUES (?, ?, ?)", [9_007_199_254_740_991.0, "", NSNull()])

    #expect(throws: AgentDatabase.Failure.self) { try database.rows("SELECT * FROM missing") }
    #expect(throws: AgentDatabase.Failure.self) { try database.rows("INSERT INTO items VALUES (1, 'b', 2)") }
    #expect(throws: AgentDatabase.Failure.self) { try database.rows("SELECT 1; SELECT 2") }
    #expect(throws: AgentDatabase.Failure.self) { try database.rows("SELECT ?") }
    #expect(throws: AgentDatabase.Failure.self) { try database.rows("SELECT x'00' AS bytes") }
    database.close()
    #expect(throws: AgentDatabase.Failure.self) { try database.rows("SELECT 1") }

    let rows = try AgentDatabase(url: url).rows("SELECT * FROM items ORDER BY id")
    #expect(rows.map { $0["name"] as? String } == ["a\0é", ""])
    #expect(rows.map { $0["id"] as? Int } == [1, 9_007_199_254_740_991])
    #expect(rows.map { $0["size"] as? Double } == [1.5, nil])
  }
}
