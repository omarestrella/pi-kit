import Foundation

/// The JSON Schema of a tool's arguments. Properties reach the model in the
/// order they are written, which keeps the prompt cacheable between launches.
public struct JSONSchema: Sendable {
  let json: String

  private init(_ fields: [(name: String, json: String?)]) {
    json = "{" + fields.compactMap { field in
      field.json.map { "\(Self.quoted(field.name)):\($0)" }
    }.joined(separator: ",") + "}"
  }

  public static func string(
    minLength: Int? = nil, maxLength: Int? = nil, description: String? = nil
  ) -> JSONSchema {
    JSONSchema([
      ("type", quoted("string")), ("minLength", minLength.map(String.init)),
      ("maxLength", maxLength.map(String.init)), ("description", description.map(quoted)),
    ])
  }

  /// A string that is one of `values`.
  public static func oneOf(_ values: [String]) -> JSONSchema {
    let options = values.map { JSONSchema([("type", quoted("string")), ("const", quoted($0))]).json }
    return JSONSchema([("anyOf", "[" + options.joined(separator: ",") + "]")])
  }

  public static func integer(
    minimum: Int? = nil, maximum: Int? = nil, description: String? = nil
  ) -> JSONSchema {
    JSONSchema([
      ("type", quoted("integer")), ("minimum", minimum.map(String.init)),
      ("maximum", maximum.map(String.init)), ("description", description.map(quoted)),
    ])
  }

  public static func boolean(description: String? = nil) -> JSONSchema {
    JSONSchema([("type", quoted("boolean")), ("description", description.map(quoted))])
  }

  public static func array(
    of items: JSONSchema, minItems: Int? = nil, maxItems: Int? = nil, description: String? = nil
  ) -> JSONSchema {
    JSONSchema([
      ("type", quoted("array")), ("items", items.json), ("minItems", minItems.map(String.init)),
      ("maxItems", maxItems.map(String.init)), ("description", description.map(quoted)),
    ])
  }

  /// With `additionalProperties`, it can have others than `properties`. Say so for an object
  /// whose properties aren't known: some services only let a model write the ones that are named.
  public static func object(
    _ properties: [Property] = [], additionalProperties: Bool = false, description: String? = nil
  ) -> JSONSchema {
    let required = properties.filter(\.isRequired).map { quoted($0.name) }
    return JSONSchema([
      ("type", quoted("object")),
      ("required", required.isEmpty ? nil : "[" + required.joined(separator: ",") + "]"),
      ("properties", JSONSchema(properties.map { ($0.name, $0.schema.json) }).json),
      ("additionalProperties", additionalProperties ? "true" : nil),
      ("description", description.map(quoted)),
    ])
  }

  /// One property of an object, such as `.required("url", .string())`.
  public struct Property: Sendable {
    let name: String
    let schema: JSONSchema
    let isRequired: Bool

    public static func required(_ name: String, _ schema: JSONSchema) -> Property {
      Property(name: name, schema: schema, isRequired: true)
    }

    public static func optional(_ name: String, _ schema: JSONSchema) -> Property {
      Property(name: name, schema: schema, isRequired: false)
    }
  }

  private static func quoted(_ text: String) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    // A string always encodes.
    return String(decoding: try! encoder.encode(text), as: UTF8.self)
  }
}
