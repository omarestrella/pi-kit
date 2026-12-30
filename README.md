# PiKit

PiKit runs [Pi](https://github.com/earendil-works/pi), the coding agent, inside an iOS or macOS app. It gives Swift the pieces of [Pi's durable harness](https://github.com/earendil-works/pi/tree/main/packages/durable) under Pi's own names, and you make your agent from them. Pi's loop, storage and model providers run in JavaScriptCore; everything your app adds is Swift. It depends on no other Swift package.

## Install

You need Xcode 27, Node 24 or later, and an app for iOS 27 or macOS 27.

```sh
git clone https://github.com/omarestrella/pi-kit.git
cd pi-kit
npm install
```

`npm install` also bundles Pi into `Sources/PiKit/Resources`. The bundle is not in the repository, so add PiKit to your app from this folder, not by its GitHub URL. In Xcode, choose File > Add Package Dependencies > Add Local. In a `Package.swift`:

```swift
.package(path: "../pi-kit")
```

## Demo

`Demo/PiKitDemo.xcodeproj` is a shopping list that a person and an agent keep together, for iPhone, iPad and Mac. After `npm install`, open it in Xcode and run it. To run it on a device, choose your team under Signing & Capabilities.

**Play the Sample** runs a scripted conversation. **Choose a Model** takes an Anthropic, OpenAI or OpenRouter API key, and then you can ask for anything.

- `ShoppingTools.swift` has the two tools, which add and remove items.
- `ShoppingExtensions.swift` has the extensions. One has the tools and the prompt, one asks before items are removed, and one limits the list to ten items. The puzzle piece in the toolbar turns the last two on and off.
- `ShoppingAgent.swift` makes the agent: it opens the harness, and follows the list and the conversation.
- `Turn.swift` turns the conversation's entries into what the panel shows.

## Use

```swift
import PiKit

struct RollDice: AgentTool {
  struct Arguments: Decodable { var sides: Int }

  let name = "roll_dice"
  let description = "Rolls a dice and returns the number."
  let parameters = JSONSchema.object([.required("sides", .integer(minimum: 2))])
  let rerunsAfterRestart = true

  func run(_ arguments: Arguments, _ context: ToolContext) async throws -> ToolResult {
    .text("\(Int.random(in: 1 ... arguments.sides))")
  }
}

let pi = try PiRuntime()
let models = try Models(credentials: keychain, in: pi)

let registry = try Registry(in: pi)
try registry.install(.fileTools)
try registry.install(AgentExtension(
  "game",
  tools: [RollDice()],
  sections: [.init("identity", isTagged: false) { _ in "You help people play." }]
))

let harness = try await Harness.open(
  SQLiteStorage(database), models: models, registry: registry, environment: FolderEnvironment(folder)
)
try harness.resume()

let conversation = try await harness.createConversation(.init(
  model: .init(provider: "anthropic", id: modelID), reasoning: "medium"
))
let submission = try await conversation.submit(.input("Roll for me"))
print(try await submission.wait().text ?? "No answer")
```

- **`PiRuntime`** is the JavaScriptCore context. One is enough for an app.
- **`Models`** are what some providers offer. `AgentCredentials` supplies their API keys or sign-ins, and `available()` lists the models that are ready to use, with the reasoning levels they accept. `Models.scripted` replaces them with fixed turns in tests.
- **`Registry`** has the harness's extensions, which can be installed and uninstalled while it is open. The model has only the tools and the prompt you install. `.fileTools` has the tools that read and edit files, `.patchTool` the `apply_patch` tool OpenAI's models are trained on, and `.toolSearch` the one that finds deferred tools.
- **`Harness`** runs conversations and saves each step in `SQLiteStorage`. After it opens, unfinished work waits for `resume()`, or for a call that gives it something to do. Everything can be read meanwhile.
- **`FolderEnvironment`** is the folder the file tools work in, and nothing outside it. `hiddenNames` keeps files from the model, and `readOnlyFolder` gives it files that are not on disk, such as skills.

`keychain` is a class of yours that keeps the credentials:

```swift
final class Keychain: AgentCredentials {
  func credential(for provider: String) -> String? {
    // Such as {"type":"api_key","key":"…"}
    readFromKeychain(provider)
  }

  func saveCredential(_ credential: String?, for provider: String) {
    writeToKeychain(credential, provider)
  }
}
```

## Conversations

Keep a conversation's `id` to get it back with `harness.conversation(_:)`. `harness.root()` is one that every storage has.

`submit` takes a draft:

- `.input` is something to answer. `whenBusy` says whether it runs after the current work, joins it, or is refused. An `entry` gives it a kind and data of your own in the history.
- `.write` adds an entry of your own, which starts no work.
- `.continue` goes on with work that failed or was stopped.

A `requestID` makes it safe to submit the same thing twice. The `Submission` you get back waits for the answer, or withdraws what is still queued. `abort()` stops the conversation.

`watch()` gives a `ConversationView` now and after each change:

```swift
for try await view in conversation.watch() {
  history = view.entries       // what is saved
  current = view.live          // the run, the answer so far, and tools that run
  waiting = view.inbox         // submissions that wait for the current work
}
```

Entries hold pi-ai's messages, and what they look like is up to your app. The view starts with the newest entries, and `entries(to: view.before)` reads the ones before. When a run fails, `view.live.runFailure` says why.

Conversations can also be forked, reset and compacted. `ConversationSettings` chooses the model, tools, extensions and instructions of one conversation, and `AgentSettings` sets retries, compaction and queues for all of them.

## Model providers

Pi's own OpenAI, Anthropic and OpenRouter providers are there from the start. They take an API key and know their models. Describe any other service that has one of their APIs:

```swift
let ollama = ModelProvider(
  id: "ollama", name: "Ollama", baseURL: URL(string: "http://mac.local:11434/v1")!,
  api: .openAICompletions, needsCredential: false
) {
  [.init(id: "gpt-oss:20b", name: "GPT-OSS 20B", contextWindow: 131_072, maxOutputTokens: 32_000)]
}

let models = try Models([ollama, .anthropic], credentials: keychain, in: pi)
```

- The closure returns the models the service has now. PiKit asks it whenever it needs them, so the list can change.
- For a service people sign in to, save an `oauth` credential. When it is about to expire, PiKit calls `refreshCredential(for:)`, and your app does the refresh.
- `compat` on a model says what sets the service apart from others with its API, in [pi-ai's format](https://github.com/earendil-works/pi/tree/main/packages/ai#openai-compatibility-settings).

## Extensions

An extension groups tools, prompt sections, hooks, wrappers and tasks under a name:

```swift
let houseRules = AgentExtension(
  "house_rules",
  tools: [RollDice()],
  sections: [.init("score") { context in "The score is \(try await context.value(of: .score))." }],
  hooks: [
    .beforeTool { call, context in
      guard call.name == "delete" else { return .run }
      return await askPerson(call) ? .run : .block("The person said no")
    },
    .onRunEnd { end, context in notify(end.answer ?? "The run stopped") },
  ],
  wrappers: [
    .tool("roll_dice") { call, context, base in
      var result = try await base.run()
      result.content.append(.text("Your turn"))
      return result
    },
  ],
  tasks: [Reminder()]
)
```

Install it in the registry. Installing another of the same name replaces it. Each function gets a context: what it can read, remember and start from where it runs.

| Hook                    | When                                    | What it can do                                                  |
| ----------------------- | --------------------------------------- | --------------------------------------------------------------- |
| `beforeTool`            | Before a tool runs                      | Run it, change its arguments, block it, or wait                 |
| `afterTool`             | After a tool ran or failed              | Replace the result                                              |
| `afterTools`            | After every tool of one response        | Run tasks, which can end the run                                |
| `beforeRequest`         | Before each model request               | Replace the messages, for that request                          |
| `beforeProviderRequest` | Before the request goes to the provider | Replace its body, such as to set a field only that provider has |
| `afterResponse`         | After each model response               | Watch                                                           |
| `onYield`               | When the model gives its final answer   | Send it back to work, or let tasks decide                       |
| `afterRun`              | After a run answered                    | Run tasks before the conversation is free again                 |
| `onRunEnd`              | When a run ended, however it ended      | Watch                                                           |
| `beforeCompact`         | Before older messages become a summary  | Write the summary, or decline                                   |

These are [Pi's hooks](https://github.com/earendil-works/pi/tree/main/packages/durable#hooks) under their own names.

PiKit checks each tool call against the tool's `parameters` before your code runs. Stopping the conversation cancels the Swift task of its tools.

## Work that outlives the app

A tool can return `.wait` instead of a result. Nothing runs meanwhile, and the tool runs again when the wait is over, even if the app was closed in between:

```swift
static let approval = AgentSignal<Bool>("approval")

func run(_ order: Order, _ context: ToolContext) async throws -> ToolResult {
  guard let isApproved = try await context.signal(Self.approval, key: "order") else {
    showApproval(order, taskID: context.taskID)
    return .wait(.signal(Self.approval, key: "order"))
  }
  return .text(isApproved ? "Ordered" : "The person said no")
}

// When the person decides:
try await harness.send(OrderTool.approval, true, key: "order", to: taskID)
```

An `AgentTask` is work of your own that Pi saves after each step. Tools, hooks, other tasks and the app start one with `start` or `request`, and wait for it with `outcome(of:)` or `.wait(.tasks([…]))`. A step the app closed on runs again.

An `AgentDocument` is a value in the storage, for the whole harness, one conversation or one task. `update` changes one, `commit` changes several and starts tasks, creates conversations or submits prompts with them, and `harness.values(of:)` follows one, such as for a view.

Inside a tool or task, `context.conversation(_:)` opens a conversation with a second agent.

These parts of Pi have no Swift side: code mode and tool namespaces, telemetry, other storage and environments, observers of the task graph, and migrations of tasks and documents.

## How it runs

JavaScriptCore has the JavaScript language but no web platform, so PiKit brings the part Pi uses. `src/platform/` has `fetch`, streams, URLs, abort signals and text encoding, on top of a few Swift functions in `ScriptHost.swift` for requests, timers, random numbers and logs. It is only what Pi and its model clients need: `fetch` sends text, and there are no uploads. When an update to Pi needs more, add it there.

Requests keep no cookies or cache. The storage goes through `AgentDatabase.swift`.

## Working on it

`src/` holds the TypeScript, and `Sources/PiKit` the Swift.

```sh
npm run build      # after changing src/
npm run typecheck
npm test
swift test         # runs the bundle, so build it first
```

## License

PiKit is under the [Apache License 2.0](LICENSE). Pi is under the MIT License. The build puts the licenses of everything in the bundle in `Sources/PiKit/Resources/licenses`, and they ship inside your app.
