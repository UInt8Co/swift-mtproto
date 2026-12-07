#if canImport(FoundationEssentials)
  import FoundationEssentials
#else
  import Foundation
#endif

/// Wire layout table for schema-driven ``TLJSONCodec`` encoding and decoding.
///
/// A schema lists the TL declarations of one layer (constructors and optionally
/// methods). Each declaration records its 32-bit constructor id, TL name,
/// declared result type, and ordered field list.
public struct TLJSONSchema: Sendable {
  public struct Declaration: Sendable, Equatable, Decodable {
    public struct Field: Sendable, Equatable, Decodable {
      public let name: String
      public let type: String

      public init(name: String, type: String) {
        self.name = name
        self.type = type
      }
    }

    public let id: UInt32
    public let name: String
    public let result: String
    public let method: Bool
    public let fields: [Field]

    public init(
      id: UInt32, name: String, result: String, method: Bool = false, fields: [Field]
    ) {
      self.id = id
      self.name = name
      self.result = result
      self.method = method
      self.fields = fields
    }
  }

  private let byID: [UInt32: Declaration]
  private let constructorsByName: [String: Declaration]
  private let methodsByName: [String: Declaration]

  /// Standard TL `Bool` constructors (`boolTrue` and `boolFalse`), always
  /// included automatically if the supplied declaration list omits them.
  public static let standardBoolDeclarations: [Declaration] = [
    Declaration(id: 0x9972_75b5, name: "boolTrue", result: "Bool", method: false, fields: []),
    Declaration(id: 0xbc79_9737, name: "boolFalse", result: "Bool", method: false, fields: []),
  ]

  public init(declarations: [Declaration]) {
    var byID: [UInt32: Declaration] = [:]
    var constructorsByName: [String: Declaration] = [:]
    var methodsByName: [String: Declaration] = [:]
    byID.reserveCapacity(declarations.count + 2)
    for decl in Self.standardBoolDeclarations {
      byID[decl.id] = decl
      constructorsByName[decl.name] = decl
    }
    for decl in declarations {
      byID[decl.id] = decl
      if decl.method {
        methodsByName[decl.name] = decl
      } else {
        constructorsByName[decl.name] = decl
      }
    }
    self.byID = byID
    self.constructorsByName = constructorsByName
    self.methodsByName = methodsByName
  }

  public func declaration(id: UInt32) -> Declaration? {
    byID[id]
  }

  public func declaration(named name: String, method: Bool = false) -> Declaration? {
    method ? methodsByName[name] : constructorsByName[name]
  }
}

/// Errors thrown while converting between raw TL binary and TLJSON.
public enum TLJSONError: Error, Equatable, Sendable, CustomStringConvertible {
  case malformed(String)
  case limitExceeded(String)
  case unknownConstructor(UInt32)
  case unknownConstructorName(String)
  case unexpectedResultType(found: String, expected: String)
  case unsupportedType(String)
  case invalidValue(String)
  case unknownField(constructor: String, field: String)
  case missingField(constructor: String, field: String)

  public var description: String {
    switch self {
    case .malformed(let reason):
      return "TLJSONError.malformed: \(reason)"
    case .limitExceeded(let reason):
      return "TLJSONError.limitExceeded: \(reason)"
    case .unknownConstructor(let id):
      return "TLJSONError.unknownConstructor: 0x\(String(id, radix: 16))"
    case .unknownConstructorName(let name):
      return "TLJSONError.unknownConstructorName: \(name)"
    case .unexpectedResultType(let found, let expected):
      return "TLJSONError.unexpectedResultType: found \(found), expected \(expected)"
    case .unsupportedType(let type):
      return "TLJSONError.unsupportedType: \(type)"
    case .invalidValue(let reason):
      return "TLJSONError.invalidValue: \(reason)"
    case .unknownField(let constructor, let field):
      return "TLJSONError.unknownField: \(constructor).\(field)"
    case .missingField(let constructor, let field):
      return "TLJSONError.missingField: \(constructor).\(field)"
    }
  }
}

/// A typed, `Sendable` JSON value produced or consumed by ``TLJSONCodec``.
public enum TLJSONValue: Sendable, Equatable, Codable {
  case null
  case bool(Bool)
  case int(Int64)
  case double(Double)
  case string(String)
  case array([TLJSONValue])
  case object([String: TLJSONValue])

  public init(from decoder: any Decoder) throws {
    if let container = try? decoder.container(keyedBy: DynamicCodingKey.self) {
      var dict: [String: TLJSONValue] = [:]
      dict.reserveCapacity(container.allKeys.count)
      for key in container.allKeys {
        dict[key.stringValue] = try container.decode(TLJSONValue.self, forKey: key)
      }
      self = .object(dict)
      return
    }
    if var container = try? decoder.unkeyedContainer() {
      var items: [TLJSONValue] = []
      if let count = container.count { items.reserveCapacity(count) }
      while !container.isAtEnd {
        items.append(try container.decode(TLJSONValue.self))
      }
      self = .array(items)
      return
    }
    let single = try decoder.singleValueContainer()
    if single.decodeNil() {
      self = .null
    } else if let bool = try? single.decode(Bool.self) {
      self = .bool(bool)
    } else if let int = try? single.decode(Int64.self) {
      self = .int(int)
    } else if let double = try? single.decode(Double.self) {
      self = .double(double)
    } else if let string = try? single.decode(String.self) {
      self = .string(string)
    } else {
      throw DecodingError.dataCorruptedError(
        in: single, debugDescription: "Unsupported JSON value")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    switch self {
    case .null:
      var container = encoder.singleValueContainer()
      try container.encodeNil()
    case .bool(let value):
      var container = encoder.singleValueContainer()
      try container.encode(value)
    case .int(let value):
      var container = encoder.singleValueContainer()
      try container.encode(value)
    case .double(let value):
      var container = encoder.singleValueContainer()
      try container.encode(value)
    case .string(let value):
      var container = encoder.singleValueContainer()
      try container.encode(value)
    case .array(let items):
      var container = encoder.unkeyedContainer()
      for item in items {
        try container.encode(item)
      }
    case .object(let dict):
      var container = encoder.container(keyedBy: DynamicCodingKey.self)
      for (key, value) in dict {
        try container.encode(value, forKey: DynamicCodingKey(key))
      }
    }
  }

  /// Encodes this value to UTF-8 JSON bytes.
  public func encodedData(sortedKeys: Bool = true) throws -> Data {
    let encoder = JSONEncoder()
    if sortedKeys {
      encoder.outputFormatting = [.sortedKeys]
    }
    return try encoder.encode(self)
  }

  /// Decodes a ``TLJSONValue`` from UTF-8 JSON bytes.
  public init(jsonData: Data) throws {
    self = try JSONDecoder().decode(TLJSONValue.self, from: jsonData)
  }
}

private struct DynamicCodingKey: CodingKey, Hashable {
  let stringValue: String
  var intValue: Int? { nil }

  init(_ string: String) {
    self.stringValue = string
  }

  init?(stringValue: String) {
    self.stringValue = stringValue
  }

  init?(intValue: Int) {
    return nil
  }
}
