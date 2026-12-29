import PiKit

/// A conversation with the model's side written in advance.
enum Sample {
  static let prompt = "Make a list for tacos, then take off the limes. I have some."

  static let turns: [ScriptedTurn] = [
    .tool("add_items", ["items": ["Tortillas", "Ground beef", "Cheddar", "Limes"]]),
    .tool("remove_items", ["items": ["Limes"]]),
    .text("Your taco list is ready."),
  ]
}

extension ModelChoice {
  /// The name PiKit gives the scripted model.
  static let sample = ModelChoice(provider: "scripted", id: "model", name: "Sample", reasoning: "none")
}
