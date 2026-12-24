import Foundation

/// Any JSON value.
public enum JSONValue: Decodable, Encodable, Equatable, Sendable {
  case null
  case bool(Bool)
  case integer(Int64)
  case double(Double)
  case string(String)
  case array([JSONValue])
  case object([String: JSONValue])

  public init<Value: Encodable>(_ value: Value) {
    let data = try? JSONEncoder().encode(value)
    self = (data.flatMap { try? JSONDecoder().decode(Self.self, from: $0) }) ?? .null
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Int64.self) {
      self = .integer(value)
    } else if let value = try? container.decode(Double.self) {
      self = .double(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([JSONValue].self) {
      self = .array(value)
    } else {
      self = .object(try container.decode([String: JSONValue].self))
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null:
      try container.encodeNil()
    case .bool(let value):
      try container.encode(value)
    case .integer(let value):
      try container.encode(value)
    case .double(let value):
      try container.encode(value)
    case .string(let value):
      try container.encode(value)
    case .array(let values):
      try container.encode(values)
    case .object(let values):
      try container.encode(values)
    }
  }

  public var objectValue: [String: JSONValue]? {
    guard case .object(let value) = self else { return nil }
    return value
  }

  public var arrayValue: [JSONValue]? {
    guard case .array(let value) = self else { return nil }
    return value
  }

  public var argumentsString: String {
    if case .string(let value) = self {
      return value
    }
    return jsonString(outputFormatting: [.sortedKeys])
  }

  /// The value as JSON, so a string comes with its quotes and escapes.
  public var quotedString: String { jsonString(outputFormatting: [.sortedKeys]) }

  public var prettyPrintedString: String {
    jsonString(outputFormatting: [.prettyPrinted, .sortedKeys])
  }

  public var stringValue: String? {
    guard case .string(let value) = self else {
      return nil
    }
    return value
  }

  private func jsonString(outputFormatting: JSONEncoder.OutputFormatting) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = outputFormatting.union(.withoutEscapingSlashes)
    guard let data = try? encoder.encode(self) else {
      return "{}"
    }
    return String(decoding: data, as: UTF8.self)
  }

  public func decoded<Value: Decodable>(as type: Value.Type) -> Value? {
    guard let data = try? JSONEncoder().encode(self) else {
      return nil
    }
    return try? JSONDecoder().decode(type, from: data)
  }

  public var intValue: Int? {
    switch self {
    case .integer(let value):
      return Int(value)
    case .double(let value) where value.isFinite && value.rounded() == value
      && value >= Double(Int.min) && value < Double(Int.max):
      return Int(value)
    default:
      return nil
    }
  }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
  ExpressibleByFloatLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
  public init(stringLiteral value: String) { self = .string(value) }
  public init(booleanLiteral value: Bool) { self = .bool(value) }
  public init(integerLiteral value: Int64) { self = .integer(value) }
  public init(floatLiteral value: Double) { self = .double(value) }
  public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }

  public init(dictionaryLiteral elements: (String, JSONValue)...) {
    self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
  }
}
