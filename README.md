# PiKit

PiKit runs [Pi](https://github.com/earendil-works/pi), the coding agent, inside an iOS or macOS app. Pi's own loop, storage and model providers run in JavaScriptCore; everything your app adds is Swift. It depends on no other Swift package.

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
- `ShoppingExtensions.swift` has the extensions. One puts the list in the prompt, one asks before items are removed, and one limits the list to ten items. The puzzle piece in the toolbar turns the last two on and off.
- `ShoppingAgent.swift` opens the agent with them and follows its transcript.

## Use

```swift
import PiKit

struct RollDice: AgentTool {
  struct Arguments: Decodable { var sides: Int }

  let name = "roll_dice"
  let label = "Roll dice"
  let description = "Rolls a dice and returns the number."
  let parameters = JSONSchema.object([.required("sides", .integer(minimum: 2))])
  let rerunsAfterRestart = true

  func run(_ arguments: Arguments, _ context: ToolContext) async throws -> ToolResult {
    .text("\(Int.random(in: 1 ... arguments.sides))")
  }
}

let agent = try await PiAgent(
  .init(folder: project, storage: storage, instructions: "You help people play.", tools: [RollDice()]),
  credentials: keychain,
  events: .init(transcript: { update in show(update) })
)

try await agent.watch(conversationID: "game")
_ = try await agent.submit(AgentPrompt(
  conversationID: "game", requestID: UUID().uuidString, text: "Roll for me",
  provider: "anthropic", modelID: modelID, reasoning: "medium"
))
```

- **Folder.** The agent reads and edits the files in `folder`, and nothing outside it. `hiddenNames` keeps files from it, and `readOnlyFolder` gives it files that are not on disk, such as skills.
- **Tools.** PiKit checks each call against `parameters` before your code runs. Stopping the agent cancels the tool's task. The tools for the files in `folder` are built in; `hasFileTools: false` leaves them out.
- **Storage.** Conversations live in an SQLite database in `storage`. Unfinished work resumes when the app opens it again. With `resumesWork: false` it waits for `resume()`, or for a call that gives the agent something to do, such as a prompt. Conversations can still be read.
- **Models.** `providers` says where models come from, `AgentCredentials` supplies their API keys or sign-ins, and `PiAgent.models(providers:credentials:)` lists what they can use. See [Model providers](#model-providers).
- **Tests.** Pass `scripted:` to replace the model with fixed turns.

`keychain` is a class of yours that keeps the credentials. `PiAgent.models(credentials:)` then lists the models it has a key for, with the `modelID` and `reasoning` levels a prompt takes:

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

## Model providers

Pi's own OpenAI, Anthropic and OpenRouter providers are there from the start. They take an API key and know their models. Describe any other service that has one of their APIs:

```swift
let ollama = ModelProvider(
  id: "ollama", name: "Ollama", baseURL: URL(string: "http://mac.local:11434/v1")!,
  api: .openAICompletions, needsCredential: false
) {
  [.init(id: "gpt-oss:20b", name: "GPT-OSS 20B", contextWindow: 131_072, maxOutputTokens: 32_000)]
}

PiAgent.Configuration(folder: project, storage: storage, instructions: "…", providers: [ollama, .anthropic])
```

- The closure returns the models the service has now. PiKit asks it whenever it needs them, so the list can change.
- For a service people sign in to, save an `oauth` credential. When it is about to expire, PiKit calls `refreshCredential(for:)`, and your app does the refresh.
- `compat` on a model says what sets the service apart from others with its API, in [pi-ai's format](https://github.com/earendil-works/pi/tree/main/packages/ai#openai-compatibility-settings).
- A failed request is an `error` row in the transcript, with the `provider` and what it said. Its `code` is `missingCredentials` when the provider has to be connected again.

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
    .onRunEnd { end, context in notify(end.answer ?? "The agent stopped") },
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

Pass it in the configuration's `extensions`, or add it to an open agent with `install`. Each function gets a context: what it can read, remember and start from where it runs.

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
try await agent.send(OrderTool.approval, true, key: "order", to: taskID)
```

An `AgentTask` is work of your own that Pi saves after each step. Tools, hooks, other tasks and the app start one with `start` or `request`, and wait for it with `outcome(of:)` or `.wait(.tasks([…]))`. A step the app closed on runs again.

An `AgentDocument` is a value in the agent's database, for the whole agent, one conversation or one task. `update` changes one, `commit` changes several and starts tasks or sends prompts with them, and `PiAgent.values(of:)` follows one, such as for a view.

Inside a tool or task, `context.conversation(_:)` opens a conversation with a second agent.

## The rest of the agent

`PiAgent` also forks, resets and compacts conversations, continues a failed run, reads their history and usage, and lists live tasks. `ConversationSettings` chooses the tools, extensions and instructions of one conversation. `AgentSettings` sets retries, compaction and queues for all of them.

These parts of Pi have no Swift side: code mode and tool namespaces, telemetry, other storage, observers of the task graph, and migrations of tasks and documents.

## How it runs

JavaScriptCore has the JavaScript language but no web platform, so PiKit brings the part Pi uses. `src/platform/` has `fetch`, streams, URLs, abort signals and text encoding, on top of a few Swift functions in `ScriptHost.swift` for requests, timers, random numbers and logs. It is only what Pi and its model clients need: `fetch` sends text, and there are no uploads. When an update to Pi needs more, add it there.

Requests keep no cookies or cache. Conversations go through `AgentDatabase.swift`.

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
