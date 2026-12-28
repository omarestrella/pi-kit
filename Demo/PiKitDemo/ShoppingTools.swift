import Foundation
import PiKit

struct ShoppingItem: Codable, Equatable, Identifiable, Sendable {
  var name: String
  var isChecked = false

  var id: String { name.lowercased() }
}

extension AgentDocument where Value == [ShoppingItem] {
  /// The list lives in the agent's database, so the tools, the extensions and
  /// the views all read and change the same one.
  static var shoppingList: Self { AgentDocument("shopping_list", in: .agent, initial: []) }
}

// MARK: - Tools

/// The model reads the name, description and parameters, and PiKit checks its
/// arguments against the parameters before `run`.
struct AddItems: AgentTool {
  struct Arguments: Decodable { var items: [String] }

  let name = "add_items"
  let label = "Add items"
  let description = "Adds items to the shopping list."
  let parameters = JSONSchema.object([
    .required("items", .array(
      of: .string(minLength: 1), minItems: 1, description: "One entry per item, with its amount, such as \"Limes (3)\"."
    )),
  ])
  let rerunsAfterRestart = true

  func run(_ arguments: Arguments, _ context: ToolContext) async throws -> ToolResult {
    try await context.update(.shoppingList) { list in
      for name in arguments.items where !list.contains(where: { $0.id == name.lowercased() }) {
        list.append(ShoppingItem(name: name))
      }
    }
    return .text("Added \(arguments.items.formatted())")
  }
}

struct RemoveItems: AgentTool {
  struct Arguments: Decodable { var items: [String] }

  let name = "remove_items"
  let label = "Remove items"
  let description = "Removes items from the shopping list."
  let parameters = JSONSchema.object([
    .required("items", .array(
      of: .string(minLength: 1), minItems: 1, description: "The items as the list spells them."
    )),
  ])
  let rerunsAfterRestart = true

  func run(_ arguments: Arguments, _ context: ToolContext) async throws -> ToolResult {
    let ids = Set(arguments.items.map { $0.lowercased() })
    try await context.update(.shoppingList) { list in
      list.removeAll { ids.contains($0.id) }
    }
    return .text("Removed \(arguments.items.formatted())")
  }
}
