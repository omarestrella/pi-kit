import Foundation
import PiKit

extension AgentExtension {
  /// What the agent is: its tools and its system prompt. PiKit writes the
  /// sections again before each request, so the model always knows the list,
  /// whoever changed it.
  static var shopping: AgentExtension {
    AgentExtension("shopping", tools: [AddItems(), RemoveItems()], sections: [
      .init("identity", isTagged: false) { _ in
        """
        You keep a shopping list with the person. Change it with your tools when they ask, and answer in a \
        sentence or two. They see the list, so don't repeat it.
        """
      },
      .init("shopping_list") { context in
        let list = try await context.value(of: .shoppingList)
        guard !list.isEmpty else { return "The list is empty." }
        return list.map { "- [\($0.isChecked ? "x" : " ")] \($0.name)" }.joined(separator: "\n")
      },
    ])
  }

  /// A hook runs at one point of the agent's work. This one runs before each
  /// tool call, and waits for the person's answer before items are removed. When
  /// the app is closed meanwhile, it asks again the next time.
  static func askFirst(_ ask: @escaping @MainActor (_ items: [String]) async -> Bool) -> AgentExtension {
    AgentExtension("ask_first", hooks: [
      .beforeTool { call, _ in
        guard call.name == "remove_items" else { return .run }
        let items = call.arguments.decoded(as: RemoveItems.Arguments.self)?.items ?? []
        return await ask(items) ? .run : .block("The person wants to keep them on the list.")
      },
    ])
  }

  /// An extension can have several parts. The section tells the model about the
  /// limit, and the hook enforces it: the model reads why its call was blocked.
  static var expressLane: AgentExtension {
    let limit = 10
    return AgentExtension(
      "express_lane",
      sections: [
        .init("express_lane") { _ in "The person uses the express lane, which takes \(limit) items at most." },
      ],
      hooks: [
        .beforeTool { call, context in
          guard call.name == "add_items" else { return .run }
          let added = call.arguments.decoded(as: AddItems.Arguments.self)?.items.count ?? 0
          let count = try await context.value(of: .shoppingList).count
          guard count + added > limit else { return .run }
          return .block("The express lane takes \(limit) items, and the list already has \(count).")
        },
      ]
    )
  }
}

/// The extensions people turn on and off while the app runs.
enum OptionalExtension: String, CaseIterable, Identifiable {
  case askFirst = "ask_first"
  case expressLane = "express_lane"

  var id: Self { self }

  var title: String {
    switch self {
    case .askFirst: "Ask Before Removing"
    case .expressLane: "Express Lane"
    }
  }

  var summary: String {
    switch self {
    case .askFirst: "Waits for your answer"
    case .expressLane: "Ten items at most"
    }
  }
}
