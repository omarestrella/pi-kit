/// The extensions of a harness: its tools, prompt sections, hooks and tasks.
/// It serves one harness, and can change while that is open.
@MainActor
public final class Registry {
  let id: Int
  let runtime: PiRuntime
  private var handlers: [String] = []

  public init(in runtime: PiRuntime) throws {
    self.runtime = runtime
    id = runtime.nextID()
    try runtime.run("createRegistry", ["id": .int(id)])
  }

  isolated deinit {
    handlers.forEach(runtime.functions.remove)
    runtime.removeRegistry(id)
  }

  /// Adds an extension, or replaces the one of the same name. Calls and tasks
  /// that already run keep the code they started with until their next step.
  public func install(_ agentExtension: AgentExtension) throws {
    let definition = try agentExtension.definition { handler in
      let id = runtime.functions.add(handler)
      handlers.append(id)
      return id
    }
    try runtime.run("install", ["id": .int(id), "extension": definition])
  }

  public func uninstall(_ name: String) throws {
    try runtime.run("uninstall", ["id": .int(id), "name": .string(name)])
  }
}
