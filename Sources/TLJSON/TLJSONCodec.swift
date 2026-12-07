import TLCoding

#if canImport(FoundationEssentials)
  import FoundationEssentials
#else
  import Foundation
#endif

/// Converts between raw MTProto (TL) binary encoding and TLJSON using a
/// ``TLJSONSchema``.
///
/// TLJSON format:
/// - Boxed objects encode as JSON objects with `"_": "<tl_constructor_name>"`
///   and snake_case TL field names.
/// - `#` bitmask flag fields (`flags`, `flags2`, …) are omitted on output and
///   computed automatically from present optional fields on input.
/// - `flags.N?true` fields encode as `true` when set and are omitted when unset.
/// - Boxed `Bool` (`boolTrue` / `boolFalse`) encodes as JSON `true` / `false`.
/// - `int` encodes as a JSON integer; `double` as a finite JSON number;
///   `string` as a UTF-8 JSON string.
/// - `long` (64-bit signed integer) encodes as a decimal JSON string so 64-bit
///   identifiers and hashes never lose precision in IEEE-754 JSON parsers.
/// - `bytes`, `int128` (16 bytes), and `int256` (32 bytes) encode as standard
///   Base64 JSON strings.
/// - `Vector<T>` encodes as a JSON array.
public enum TLJSONCodec {
  /// Bounds applied while parsing binary TL or JSON inputs.
  public struct Limits: Sendable, Equatable {
    public var maximumBytes: Int
    public var maximumDepth: Int
    public var maximumNodes: Int
    public var maximumVectorCount: Int

    public init(
      maximumBytes: Int = 131_072,
      maximumDepth: Int = 32,
      maximumNodes: Int = 16_384,
      maximumVectorCount: Int = 2_048
    ) {
      self.maximumBytes = maximumBytes
      self.maximumDepth = maximumDepth
      self.maximumNodes = maximumNodes
      self.maximumVectorCount = maximumVectorCount
    }
  }

  private static let vectorConstructorID: UInt32 = 0x1cb5_c415
  private static let boolTrueID: UInt32 = 0x9972_75b5
  private static let boolFalseID: UInt32 = 0xbc79_9737

  /// Parses raw TL binary encoding of a value of `type` into a ``TLJSONValue``.
  public static func decodeToJSON(
    _ data: Data, type: String, schema: TLJSONSchema, limits: Limits = Limits()
  ) throws -> TLJSONValue {
    guard data.count <= limits.maximumBytes else {
      throw TLJSONError.limitExceeded("TL binary payload exceeds \(limits.maximumBytes) bytes")
    }
    var decoder = BinaryToJSON(data: data, schema: schema, limits: limits)
    let value = try decoder.decodeValue(type: type, depth: 0)
    guard decoder.reader.isAtEnd else {
      throw TLJSONError.malformed(
        "trailing \(decoder.reader.bytesRemaining) byte(s) after \(type)")
    }
    return value
  }

  /// Convenience overload accepting `[UInt8]`.
  public static func decodeToJSON(
    _ bytes: [UInt8], type: String, schema: TLJSONSchema, limits: Limits = Limits()
  ) throws -> TLJSONValue {
    try decodeToJSON(Data(bytes), type: type, schema: schema, limits: limits)
  }

  /// Encodes a ``TLJSONValue`` of `type` into raw TL binary encoding.
  public static func encodeToBinary(
    _ value: TLJSONValue, type: String, schema: TLJSONSchema, limits: Limits = Limits()
  ) throws -> Data {
    var encoder = JSONToBinary(schema: schema, limits: limits)
    try encoder.encodeValue(value, type: type, depth: 0)
    guard encoder.writer.data.count <= limits.maximumBytes else {
      throw TLJSONError.limitExceeded("TL binary output exceeds \(limits.maximumBytes) bytes")
    }
    return encoder.writer.data
  }

  // MARK: - Binary -> TLJSON

  private struct BinaryToJSON {
    var reader: TLReader
    let schema: TLJSONSchema
    let limits: Limits
    var nodes = 0

    init(data: Data, schema: TLJSONSchema, limits: Limits) {
      self.reader = TLReader(
        data,
        limits: TLReader.Limits(
          maximumNestingDepth: limits.maximumDepth,
          maximumVectorElements: limits.maximumVectorCount * 8))
      self.schema = schema
      self.limits = limits
    }

    mutating func chargeNode(depth: Int) throws {
      nodes += 1
      guard depth <= limits.maximumDepth else {
        throw TLJSONError.limitExceeded("TL nesting depth exceeds \(limits.maximumDepth)")
      }
      guard nodes <= limits.maximumNodes else {
        throw TLJSONError.limitExceeded("TL node count exceeds \(limits.maximumNodes)")
      }
    }

    mutating func decodeValue(type: String, depth: Int) throws -> TLJSONValue {
      try chargeNode(depth: depth)
      switch type {
      case "true":
        return .bool(true)
      case "int":
        return .int(Int64(try read { try $0.readInt32() }))
      case "long":
        return .string(String(try read { try $0.readInt64() }))
      case "double":
        let value = try read { try $0.readDouble() }
        guard value.isFinite else {
          throw TLJSONError.invalidValue("non-finite double cannot be represented in JSON")
        }
        return .double(value)
      case "int128":
        let raw = try read { try $0.readRawBytes(16) }
        return .string(raw.base64EncodedString())
      case "int256":
        let raw = try read { try $0.readRawBytes(32) }
        return .string(raw.base64EncodedString())
      case "string":
        let s = try read { try $0.readString() }
        return .string(s)
      case "bytes":
        let raw = try read { try $0.readBytes() }
        return .string(raw.base64EncodedString())
      case "Bool":
        let id = try read { try $0.readUInt32() }
        switch id {
        case TLJSONCodec.boolTrueID: return .bool(true)
        case TLJSONCodec.boolFalseID: return .bool(false)
        default: throw TLJSONError.unknownConstructor(id)
        }
      default:
        if type.hasPrefix("Vector<"), type.hasSuffix(">") {
          let ctor = try read { try $0.readUInt32() }
          guard ctor == TLJSONCodec.vectorConstructorID else {
            throw TLJSONError.malformed("expected Vector constructor, got 0x\(String(ctor, radix: 16))")
          }
          let rawCount = try read { try $0.readInt32() }
          guard rawCount >= 0 else {
            throw TLJSONError.malformed("negative vector count \(rawCount)")
          }
          let count = Int(rawCount)
          guard count <= limits.maximumVectorCount else {
            throw TLJSONError.limitExceeded("vector count \(count) exceeds \(limits.maximumVectorCount)")
          }
          let elementType = String(type.dropFirst(7).dropLast())
          var elements: [TLJSONValue] = []
          elements.reserveCapacity(min(count, 256))
          for _ in 0..<count {
            elements.append(try decodeValue(type: elementType, depth: depth + 1))
          }
          return .array(elements)
        }
        guard !type.isEmpty, !type.contains("<"), !type.contains("!"), !type.contains("%") else {
          throw TLJSONError.unsupportedType(type)
        }
        return try decodeObject(expectedType: type, depth: depth)
      }
    }

    mutating func decodeObject(expectedType: String, depth: Int) throws -> TLJSONValue {
      let id = try read { try $0.readUInt32() }
      guard let decl = schema.declaration(id: id) else {
        throw TLJSONError.unknownConstructor(id)
      }
      guard !decl.method else {
        throw TLJSONError.malformed("unexpected method constructor \(decl.name)")
      }
      guard decl.result == expectedType else {
        throw TLJSONError.unexpectedResultType(found: decl.result, expected: expectedType)
      }
      guard decl.result != "X", !decl.fields.contains(where: { $0.type.contains("!") }) else {
        throw TLJSONError.unsupportedType(decl.name)
      }
      if decl.result == "Bool" {
        if decl.id == TLJSONCodec.boolTrueID { return .bool(true) }
        if decl.id == TLJSONCodec.boolFalseID { return .bool(false) }
      }

      var flags: [String: UInt32] = [:]
      var usedFlags: [String: UInt32] = [:]
      var out: [String: TLJSONValue] = ["_": .string(decl.name)]
      out.reserveCapacity(decl.fields.count + 1)

      for field in decl.fields {
        var fieldType = field.type
        if let question = fieldType.firstIndex(of: "?") {
          let condition = fieldType[..<question].split(separator: ".")
          guard condition.count == 2, let bit = UInt32(condition[1]), bit < 32,
            let word = flags[String(condition[0])]
          else {
            throw TLJSONError.malformed("invalid flag condition in \(decl.name).\(field.name)")
          }
          let flagName = String(condition[0])
          let mask = UInt32(1) << bit
          usedFlags[flagName, default: 0] |= mask
          if word & mask == 0 { continue }
          fieldType = String(fieldType[fieldType.index(after: question)...])
        }
        if fieldType == "#" {
          let word = try read { try $0.readUInt32() }
          guard flags.updateValue(word, forKey: field.name) == nil else {
            throw TLJSONError.malformed("duplicate flags field \(decl.name).\(field.name)")
          }
        } else {
          out[field.name] = try decodeValue(type: fieldType, depth: depth + 1)
        }
      }

      for (name, word) in flags where word & ~usedFlags[name, default: 0] != 0 {
        throw TLJSONError.malformed(
          "unknown flag bits 0x\(String(word & ~usedFlags[name, default: 0], radix: 16)) in \(decl.name).\(name)"
        )
      }
      return .object(out)
    }

    private mutating func read<T>(_ body: (inout TLReader) throws -> T) throws -> T {
      do {
        return try body(&reader)
      } catch let error as TLError {
        throw TLJSONError.malformed(error.description)
      }
    }
  }

  // MARK: - TLJSON -> Binary

  private struct JSONToBinary {
    var writer = TLWriter()
    let schema: TLJSONSchema
    let limits: Limits
    var nodes = 0

    mutating func chargeNode(depth: Int) throws {
      nodes += 1
      guard depth <= limits.maximumDepth else {
        throw TLJSONError.limitExceeded("TLJSON nesting depth exceeds \(limits.maximumDepth)")
      }
      guard nodes <= limits.maximumNodes else {
        throw TLJSONError.limitExceeded("TLJSON node count exceeds \(limits.maximumNodes)")
      }
      guard writer.data.count <= limits.maximumBytes else {
        throw TLJSONError.limitExceeded("TL binary output exceeds \(limits.maximumBytes) bytes")
      }
    }

    mutating func encodeValue(_ value: TLJSONValue, type: String, depth: Int) throws {
      try chargeNode(depth: depth)
      switch type {
      case "true":
        guard case .bool(true) = value else {
          throw TLJSONError.invalidValue("expected boolean true for flag field")
        }
      case "int":
        guard case .int(let n) = value, let i32 = Int32(exactly: n) else {
          throw TLJSONError.invalidValue("expected 32-bit integer for TL int")
        }
        writer.writeInt32(i32)
      case "long":
        guard case .string(let s) = value, let i64 = Int64(s) else {
          throw TLJSONError.invalidValue("expected decimal string for TL long")
        }
        writer.writeInt64(i64)
      case "double":
        let d: Double
        switch value {
        case .double(let v): d = v
        case .int(let v): d = Double(v)
        default:
          throw TLJSONError.invalidValue("expected number for TL double")
        }
        guard d.isFinite else {
          throw TLJSONError.invalidValue("non-finite double")
        }
        writer.writeDouble(d)
      case "int128":
        guard case .string(let s) = value, let raw = Data(base64Encoded: s), raw.count == 16 else {
          throw TLJSONError.invalidValue("expected 16-byte base64 string for TL int128")
        }
        writer.writeRawData(raw)
      case "int256":
        guard case .string(let s) = value, let raw = Data(base64Encoded: s), raw.count == 32 else {
          throw TLJSONError.invalidValue("expected 32-byte base64 string for TL int256")
        }
        writer.writeRawData(raw)
      case "string":
        guard case .string(let s) = value else {
          throw TLJSONError.invalidValue("expected string for TL string")
        }
        let utf8Count = s.utf8.count
        guard utf8Count < (1 << 24), writer.data.count + utf8Count <= limits.maximumBytes else {
          throw TLJSONError.limitExceeded("TL string exceeds size limit")
        }
        writer.writeString(s)
      case "bytes":
        guard case .string(let s) = value, let raw = Data(base64Encoded: s) else {
          throw TLJSONError.invalidValue("expected base64 string for TL bytes")
        }
        guard raw.count < (1 << 24), writer.data.count + raw.count <= limits.maximumBytes else {
          throw TLJSONError.limitExceeded("TL bytes exceeds size limit")
        }
        writer.writeBytes(raw)
      case "Bool":
        guard case .bool(let flag) = value else {
          throw TLJSONError.invalidValue("expected boolean for TL Bool")
        }
        writer.writeUInt32(flag ? TLJSONCodec.boolTrueID : TLJSONCodec.boolFalseID)
      default:
        if type.hasPrefix("Vector<"), type.hasSuffix(">") {
          guard case .array(let items) = value else {
            throw TLJSONError.invalidValue("expected array for \(type)")
          }
          guard items.count <= limits.maximumVectorCount else {
            throw TLJSONError.limitExceeded("vector count \(items.count) exceeds \(limits.maximumVectorCount)")
          }
          let elementType = String(type.dropFirst(7).dropLast())
          writer.writeUInt32(TLJSONCodec.vectorConstructorID)
          writer.writeInt32(Int32(items.count))
          for item in items {
            try encodeValue(item, type: elementType, depth: depth + 1)
          }
          return
        }
        guard !type.isEmpty, !type.contains("<"), !type.contains("!"), !type.contains("%") else {
          throw TLJSONError.unsupportedType(type)
        }
        try encodeObject(value, expectedType: type, depth: depth)
      }
    }

    mutating func encodeObject(_ value: TLJSONValue, expectedType: String, depth: Int) throws {
      guard case .object(let dict) = value else {
        throw TLJSONError.invalidValue("expected object for TL type \(expectedType)")
      }
      guard case .string(let ctorName)? = dict["_"] else {
        throw TLJSONError.missingField(constructor: expectedType, field: "_")
      }
      guard let decl = schema.declaration(named: ctorName, method: false) else {
        throw TLJSONError.unknownConstructorName(ctorName)
      }
      guard decl.result == expectedType else {
        throw TLJSONError.unexpectedResultType(found: decl.result, expected: expectedType)
      }
      guard decl.result != "X", !decl.fields.contains(where: { $0.type.contains("!") }) else {
        throw TLJSONError.unsupportedType(decl.name)
      }

      // First pass: validate known fields and compute all `#` flag words.
      var allowedFields: Set<String> = ["_"]
      var computedFlags: [String: UInt32] = [:]
      for field in decl.fields {
        if field.type == "#" {
          computedFlags[field.name] = 0
          continue
        }
        allowedFields.insert(field.name)
        if let question = field.type.firstIndex(of: "?") {
          let condition = field.type[..<question].split(separator: ".")
          guard condition.count == 2, let bit = UInt32(condition[1]), bit < 32 else {
            throw TLJSONError.malformed("invalid flag condition in \(decl.name).\(field.name)")
          }
          let flagName = String(condition[0])
          let innerType = String(field.type[field.type.index(after: question)...])
          if let present = dict[field.name] {
            if innerType == "true" {
              switch present {
              case .bool(true):
                computedFlags[flagName, default: 0] |= (UInt32(1) << bit)
              case .bool(false):
                break
              default:
                throw TLJSONError.invalidValue(
                  "expected boolean for flag field \(decl.name).\(field.name)")
              }
            } else if present != .null {
              computedFlags[flagName, default: 0] |= (UInt32(1) << bit)
            }
          }
        }
      }

      for key in dict.keys where !allowedFields.contains(key) {
        throw TLJSONError.unknownField(constructor: decl.name, field: key)
      }

      // Second pass: write constructor id and each field in TL declaration order.
      writer.writeUInt32(decl.id)
      for field in decl.fields {
        if field.type == "#" {
          writer.writeUInt32(computedFlags[field.name] ?? 0)
          continue
        }
        if let question = field.type.firstIndex(of: "?") {
          let condition = field.type[..<question].split(separator: ".")
          let flagName = String(condition[0])
          let bit = UInt32(condition[1])!
          if ((computedFlags[flagName] ?? 0) & (UInt32(1) << bit)) == 0 { continue }
          let innerType = String(field.type[field.type.index(after: question)...])
          if innerType == "true" { continue }
          guard let fieldValue = dict[field.name] else {
            throw TLJSONError.missingField(constructor: decl.name, field: field.name)
          }
          try encodeValue(fieldValue, type: innerType, depth: depth + 1)
        } else {
          guard let fieldValue = dict[field.name], fieldValue != .null else {
            throw TLJSONError.missingField(constructor: decl.name, field: field.name)
          }
          try encodeValue(fieldValue, type: field.type, depth: depth + 1)
        }
      }
    }
  }
}
