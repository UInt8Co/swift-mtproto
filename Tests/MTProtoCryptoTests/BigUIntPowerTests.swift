import CryptoExtras
import Foundation
import Testing

@testable import MTProtoCrypto

@Suite struct BigUIntPowerTests {
  /// Odd moduli take the Montgomery path; it must agree with plain square-and-divide.
  @Test func montgomeryAgreesWithDivision() {
    for _ in 0..<2_000 {
      var modulus = random(limbs: Int.random(in: 1...9))
      modulus.words[0] |= 1
      modulus.normalize()
      if modulus == BigUInt(1) { continue }
      let base = random(limbs: Int.random(in: 1...11))
      let exponent = random(limbs: Int.random(in: 1...4))
      #expect(
        base.power(exponent, modulus: modulus)
          == base.powerByDivision(exponent, modulus: modulus))
    }
  }

  @Test func edges() {
    let modulus = BigUInt(words: [.max, .max, .max])
    let one = BigUInt(1)
    #expect(BigUInt(5).power(BigUInt(), modulus: modulus) == one)
    #expect(BigUInt().power(BigUInt(3), modulus: modulus).isZero)
    #expect(modulus.power(BigUInt(3), modulus: modulus).isZero)
    #expect((modulus - one).power(BigUInt(2), modulus: modulus) == one)
    #expect(BigUInt(3).power(BigUInt(5), modulus: BigUInt(100)) == BigUInt(43))
    #expect(BigUInt(3).power(BigUInt(5), modulus: one).isZero)
  }

  /// Limbs of all zeros and all ones are common, so carries reach every limb.
  private func random(limbs: Int) -> BigUInt {
    var value = BigUInt()
    value.words = (0..<limbs).map { _ in
      switch Int.random(in: 0..<6) {
      case 0: 0
      case 1: .max
      default: .random(in: 0...(.max))
      }
    }
    return value
  }
}

@Suite struct RSAPrivateOperationTests {
  /// Independent of the vectors in ``MTProtoCryptoTests``: a fresh key every time.
  @Test func boringSSLAgreesWithTheRawOperation() throws {
    let generated = try _RSA.Signing.PrivateKey(keySize: .bits2048)
    let numbers = try generated.publicKey.getKeyPrimitives()
    let n = BigUInt(bigEndianBytes: numbers.modulus)
    let e = BigUInt(bigEndianBytes: numbers.publicExponent)
    let d = try #require(Self.privateExponent(pkcs1: generated.derRepresentation))
    let key = RSAPrivateKey(modulus: n, publicExponent: e, privateExponent: d)
    // A nil here would silently fall back to the slower path.
    #expect(key.boringSSL != nil)
    #expect(key.isConsistent())
    for value in [BigUInt(), BigUInt(1), BigUInt(2), n - BigUInt(1), n - BigUInt(12345)] {
      let block = value.bigEndianBytes(byteCount: 256)
      let expected = value.power(d, modulus: n).bigEndianBytes(byteCount: 256)
      #expect(key.rawDecrypt(block) == expected)
      #expect(value.power(e, modulus: n).power(d, modulus: n) == value)
    }
    // A block that is not below n is reduced, and a short one is padded.
    #expect(key.rawDecrypt((n + BigUInt(2)).bigEndianBytes(byteCount: 256)) == key.rawDecrypt(Data([2])))
  }

  @Test func unusableKeysFallBack() throws {
    let generated = try _RSA.Signing.PrivateKey(keySize: .bits2048)
    let numbers = try generated.publicKey.getKeyPrimitives()
    let mismatched = RSAPrivateKey(
      modulusBytes: numbers.modulus, publicExponentBytes: numbers.publicExponent,
      privateExponentBytes: [0x12, 0x34, 0x57])
    #expect(mismatched.boringSSL == nil)
    #expect(!mismatched.isConsistent())
    // 61 · 53, the textbook key; and the d = 0 a key parser probes with.
    let tiny = RSAPrivateKey(
      modulus: BigUInt(3233), publicExponent: BigUInt(17), privateExponent: BigUInt(2753))
    #expect(tiny.boringSSL == nil)
    #expect(tiny.rawDecrypt(Data([0x0A, 0xE6])) == Data([0, 65]))
    #expect(
      RSAPrivateKey(modulus: BigUInt(3233), publicExponent: BigUInt(17), privateExponent: BigUInt())
        .boringSSL == nil)
  }

  /// The fourth INTEGER of a PKCS #1 `RSAPrivateKey`.
  private static func privateExponent(pkcs1 der: Data) -> BigUInt? {
    let bytes = [UInt8](der)
    var offset = 0
    func header() -> Int {
      offset += 1
      var length = Int(bytes[offset])
      offset += 1
      if length >= 0x80 {
        let count = length & 0x7f
        length = bytes[offset..<offset + count].reduce(0) { $0 << 8 | Int($1) }
        offset += count
      }
      return length
    }
    _ = header()
    for index in 0..<4 {
      let length = header()
      if index == 3 { return BigUInt(bigEndianBytes: bytes[offset..<offset + length]) }
      offset += length
    }
    return nil
  }
}
