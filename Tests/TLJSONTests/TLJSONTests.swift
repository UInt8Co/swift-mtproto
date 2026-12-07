import Foundation
import TLCoding
import TLJSON
import Testing

@Suite struct TLJSONTests {
  static let sampleSchema = TLJSONSchema(declarations: [
    .init(
      id: 0x0102_0304, name: "peerChannel", result: "Peer",
      fields: [.init(name: "channel_id", type: "long")]),
    .init(
      id: 0x0506_0708, name: "entityBold", result: "MessageEntity",
      fields: [
        .init(name: "offset", type: "int"),
        .init(name: "length", type: "int"),
      ]),
    .init(
      id: 0x090a_0b0c, name: "sampleMessage", result: "Message",
      fields: [
        .init(name: "flags", type: "#"),
        .init(name: "out", type: "flags.1?true"),
        .init(name: "flags2", type: "#"),
        .init(name: "silent", type: "flags2.0?true"),
        .init(name: "id", type: "int"),
        .init(name: "peer_id", type: "Peer"),
        .init(name: "date", type: "int"),
        .init(name: "message", type: "string"),
        .init(name: "entities", type: "flags.3?Vector<MessageEntity>"),
        .init(name: "grouped_id", type: "flags.17?long"),
        .init(name: "score", type: "flags.20?double"),
        .init(name: "payload", type: "flags.21?bytes"),
        .init(name: "nonce128", type: "flags.22?int128"),
        .init(name: "hash256", type: "flags.23?int256"),
        .init(name: "verified", type: "flags.24?Bool"),
        .init(name: "extra_note", type: "flags2.2?string"),
      ]),
  ])

  @Test func roundTripFullMessage() throws {
    let payload = Data([0x01, 0x02, 0x03, 0xff])
    let nonce128 = Data(0..<16)
    let hash256 = Data(0..<32)

    var writer = TLWriter()
    writer.writeUInt32(0x090a_0b0c)
    let flags: UInt32 = (1 << 1) | (1 << 3) | (1 << 17) | (1 << 20) | (1 << 21) | (1 << 22) | (1 << 23) | (1 << 24)
    writer.writeUInt32(flags)
    let flags2: UInt32 = (1 << 0) | (1 << 2)
    writer.writeUInt32(flags2)
    writer.writeInt32(42)
    writer.writeUInt32(0x0102_0304)
    writer.writeInt64(9_007_199_254_740_993) // > 2^53
    writer.writeInt32(1_700_000_000)
    writer.writeString("hello world")
    writer.writeUInt32(0x1cb5_c415)
    writer.writeInt32(1)
    writer.writeUInt32(0x0506_0708)
    writer.writeInt32(0)
    writer.writeInt32(5)
    writer.writeInt64(-8_123_456_789_012_345_678)
    writer.writeDouble(3.5)
    writer.writeBytes(payload)
    writer.writeRawData(nonce128)
    writer.writeRawData(hash256)
    writer.writeUInt32(0x9972_75b5) // boolTrue
    writer.writeString("second flags word")

    let original = writer.data
    let json = try TLJSONCodec.decodeToJSON(original, type: "Message", schema: Self.sampleSchema)

    let expected: TLJSONValue = .object([
      "_": .string("sampleMessage"),
      "out": .bool(true),
      "silent": .bool(true),
      "id": .int(42),
      "peer_id": .object([
        "_": .string("peerChannel"),
        "channel_id": .string("9007199254740993"),
      ]),
      "date": .int(1_700_000_000),
      "message": .string("hello world"),
      "entities": .array([
        .object([
          "_": .string("entityBold"),
          "offset": .int(0),
          "length": .int(5),
        ])
      ]),
      "grouped_id": .string("-8123456789012345678"),
      "score": .double(3.5),
      "payload": .string(payload.base64EncodedString()),
      "nonce128": .string(nonce128.base64EncodedString()),
      "hash256": .string(hash256.base64EncodedString()),
      "verified": .bool(true),
      "extra_note": .string("second flags word"),
    ])
    #expect(json == expected)

    let data = try json.encodedData()
    let decodedJSON = try TLJSONValue(jsonData: data)
    #expect(decodedJSON == expected)

    let reencoded = try TLJSONCodec.encodeToBinary(decodedJSON, type: "Message", schema: Self.sampleSchema)
    #expect(reencoded == original)
  }

  @Test func roundTripMinimalMessageAndBoolFalse() throws {
    var writer = TLWriter()
    writer.writeUInt32(0x090a_0b0c)
    writer.writeUInt32(1 << 24) // only verified=Bool
    writer.writeUInt32(0)
    writer.writeInt32(1)
    writer.writeUInt32(0x0102_0304)
    writer.writeInt64(7)
    writer.writeInt32(200)
    writer.writeString("")
    writer.writeUInt32(0xbc79_9737) // boolFalse

    let json = try TLJSONCodec.decodeToJSON(writer.data, type: "Message", schema: Self.sampleSchema)
    #expect(json == .object([
      "_": .string("sampleMessage"),
      "id": .int(1),
      "peer_id": .object(["_": .string("peerChannel"), "channel_id": .string("7")]),
      "date": .int(200),
      "message": .string(""),
      "verified": .bool(false),
    ]))
    let reencoded = try TLJSONCodec.encodeToBinary(json, type: "Message", schema: Self.sampleSchema)
    #expect(reencoded == writer.data)
  }

  @Test func roundTripTopLevelVectorsAndScalars() throws {
    let vec: TLJSONValue = .array([.string("1"), .string("-2"), .string("9223372036854775807")])
    let encoded = try TLJSONCodec.encodeToBinary(vec, type: "Vector<long>", schema: Self.sampleSchema)
    let decoded = try TLJSONCodec.decodeToJSON(encoded, type: "Vector<long>", schema: Self.sampleSchema)
    #expect(decoded == vec)

    let boolEncoded = try TLJSONCodec.encodeToBinary(.bool(false), type: "Bool", schema: Self.sampleSchema)
    let boolDecoded = try TLJSONCodec.decodeToJSON(boolEncoded, type: "Bool", schema: Self.sampleSchema)
    #expect(boolDecoded == .bool(false))
  }

  @Test func rejectsUnknownFlagBitsAndTrailingBytes() throws {
    var writer = TLWriter()
    writer.writeUInt32(0x090a_0b0c)
    writer.writeUInt32(1 << 30) // unused flag bit
    writer.writeUInt32(0)
    writer.writeInt32(1)
    writer.writeUInt32(0x0102_0304)
    writer.writeInt64(10)
    writer.writeInt32(100)
    writer.writeString("x")
    #expect(throws: TLJSONError.self) {
      _ = try TLJSONCodec.decodeToJSON(writer.data, type: "Message", schema: Self.sampleSchema)
    }

    var trailing = TLWriter()
    trailing.writeUInt32(0x0102_0304)
    trailing.writeInt64(10)
    trailing.writeInt32(99)
    #expect(throws: TLJSONError.self) {
      _ = try TLJSONCodec.decodeToJSON(trailing.data, type: "Peer", schema: Self.sampleSchema)
    }
  }

  @Test func rejectsUnknownFieldsAndMismatchedTypeOnEncode() throws {
    let unknownField: TLJSONValue = .object([
      "_": .string("peerChannel"),
      "channel_id": .string("1"),
      "extra": .int(2),
    ])
    #expect(throws: TLJSONError.unknownField(constructor: "peerChannel", field: "extra")) {
      _ = try TLJSONCodec.encodeToBinary(unknownField, type: "Peer", schema: Self.sampleSchema)
    }

    let wrongType: TLJSONValue = .object([
      "_": .string("entityBold"),
      "offset": .int(0),
      "length": .int(1),
    ])
    #expect(throws: TLJSONError.unexpectedResultType(found: "MessageEntity", expected: "Peer")) {
      _ = try TLJSONCodec.encodeToBinary(wrongType, type: "Peer", schema: Self.sampleSchema)
    }
  }

  @Test func rejectsInvalidLongAndFixedBytes() throws {
    let badLong: TLJSONValue = .object([
      "_": .string("peerChannel"),
      "channel_id": .int(123),
    ])
    #expect(throws: TLJSONError.self) {
      _ = try TLJSONCodec.encodeToBinary(badLong, type: "Peer", schema: Self.sampleSchema)
    }

    let badInt128: TLJSONValue = .object([
      "_": .string("sampleMessage"),
      "id": .int(1),
      "peer_id": .object(["_": .string("peerChannel"), "channel_id": .string("1")]),
      "date": .int(1),
      "message": .string(""),
      "nonce128": .string(Data([1, 2, 3]).base64EncodedString()),
    ])
    #expect(throws: TLJSONError.self) {
      _ = try TLJSONCodec.encodeToBinary(badInt128, type: "Message", schema: Self.sampleSchema)
    }
  }

  @Test func respectsLimits() throws {
    var writer = TLWriter()
    writer.writeUInt32(0x0102_0304)
    writer.writeInt64(10)
    #expect(throws: TLJSONError.self) {
      _ = try TLJSONCodec.decodeToJSON(
        writer.data, type: "Peer", schema: Self.sampleSchema,
        limits: .init(maximumBytes: 4))
    }
    #expect(throws: TLJSONError.self) {
      _ = try TLJSONCodec.decodeToJSON(
        writer.data, type: "Peer", schema: Self.sampleSchema,
        limits: .init(maximumDepth: 0))
    }
  }
}
