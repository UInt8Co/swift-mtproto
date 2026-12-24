/// Modular exponentiation for one odd modulus above 1, by Montgomery multiplication on
/// 64-bit limbs.
///
/// Written for secret exponents and bases: every loop runs a count fixed by the
/// operands' limb counts, and no branch or subscript depends on a limb's value. Carries
/// are taken from 128-bit arithmetic and choices are made with masks. The compiler does
/// not promise to keep it so, which is why a long-lived key whose input an attacker
/// chooses goes to BoringSSL instead (``RSAPrivateKey/rawDecrypt(_:)``).
struct Montgomery {
  private let modulus: BigUInt
  private let n: [UInt64]
  /// `-n⁻¹ mod 2⁶⁴`.
  private let negatedInverse: UInt64

  private static let windowBits = 4
  private static let tableSize = 1 << windowBits

  init(modulus: BigUInt) {
    precondition(modulus > BigUInt(1) && modulus.words[0] & 1 == 1, "the modulus must be odd and above 1")
    self.modulus = modulus
    n = Self.limbs(modulus, count: (modulus.words.count + 1) / 2)
    // An odd n is its own inverse modulo 8, and each step doubles the correct bits.
    var inverse = n[0]
    for _ in 0..<5 { inverse = inverse &* (2 &- n[0] &* inverse) }
    negatedInverse = 0 &- inverse
  }

  /// `base^exponent mod n`, for `base < n`.
  func power(_ base: BigUInt, _ exponent: BigUInt) -> BigUInt {
    precondition(base < modulus)
    let count = n.count
    // R = 2^(64·count), modulo n, is 1 in Montgomery form; multiplying by R² enters it.
    let r = BigUInt(words: [UInt32](repeating: 0, count: 2 * count) + [1]) % modulus
    let rSquared = Self.limbs((r * r) % modulus, count: count)

    var scratch = [UInt64](repeating: 0, count: count + 2)
    var factor = [UInt64](repeating: 0, count: count)
    multiply(Self.limbs(base, count: count), rSquared, into: &factor, scratch: &scratch)

    // base⁰ … base¹⁵, one after the other.
    var table = Self.limbs(r, count: count)
    table.reserveCapacity(Self.tableSize * count)
    var power = table
    var product = power
    for _ in 1..<Self.tableSize {
      multiply(power, factor, into: &product, scratch: &scratch)
      swap(&power, &product)
      table += power
    }

    var result = Self.limbs(r, count: count)
    for word in exponent.words.reversed() {
      for shift in stride(from: UInt32.bitWidth - Self.windowBits, through: 0, by: -Self.windowBits) {
        for _ in 0..<Self.windowBits {
          multiply(result, result, into: &product, scratch: &scratch)
          swap(&result, &product)
        }
        let window = UInt64(truncatingIfNeeded: word &>> UInt32(shift)) & UInt64(Self.tableSize - 1)
        select(window, from: table, into: &factor)
        multiply(result, factor, into: &product, scratch: &scratch)
        swap(&result, &product)
      }
    }

    // A product with 1 leaves Montgomery form.
    for i in 0..<count { factor[i] = i == 0 ? 1 : 0 }
    multiply(result, factor, into: &product, scratch: &scratch)
    return BigUInt(
      words: product.flatMap { [UInt32(truncatingIfNeeded: $0), UInt32(truncatingIfNeeded: $0 &>> 32)] })
  }

  /// Copies the table's entry `index`, reading every entry alike.
  private func select(_ index: UInt64, from table: [UInt64], into entry: inout [UInt64]) {
    let count = n.count
    let table = table.span
    var entry = entry.mutableSpan
    for i in 0..<count { entry[i] = 0 }
    for candidate in 0..<Self.tableSize {
      let difference = UInt64(candidate) ^ index
      // All ones when equal: only then does neither x nor -x have its top bit set.
      let mask = ((difference | (0 &- difference)) &>> 63) &- 1
      for i in 0..<count { entry[i] |= table[candidate * count + i] & mask }
    }
  }

  /// `a·b·R⁻¹ mod n`, for `a, b < n` (coarsely integrated operand scanning).
  private func multiply(
    _ a: [UInt64], _ b: [UInt64], into result: inout [UInt64], scratch: inout [UInt64]
  ) {
    let count = n.count
    let (a, b, n) = (a.span, b.span, n.span)
    var t = scratch.mutableSpan
    for i in 0..<count + 2 { t[i] = 0 }
    for i in 0..<count {
      // t += a · b[i]. No step overflows 128 bits: (2⁶⁴-1)² + 2·(2⁶⁴-1) = 2¹²⁸-1.
      let factor = UInt128(b[i])
      var carry: UInt128 = 0
      for j in 0..<count {
        let sum = UInt128(a[j]) &* factor &+ UInt128(t[j]) &+ carry
        t[j] = UInt64(truncatingIfNeeded: sum)
        carry = sum &>> 64
      }
      var sum = UInt128(t[count]) &+ carry
      t[count] = UInt64(truncatingIfNeeded: sum)
      t[count + 1] = UInt64(truncatingIfNeeded: sum &>> 64)

      // t = (t + m · n) / 2⁶⁴, with m such that the lowest limb becomes 0.
      let m = UInt128(t[0] &* negatedInverse)
      carry = (m &* UInt128(n[0]) &+ UInt128(t[0])) &>> 64
      for j in 1..<count {
        let sum = m &* UInt128(n[j]) &+ UInt128(t[j]) &+ carry
        t[j - 1] = UInt64(truncatingIfNeeded: sum)
        carry = sum &>> 64
      }
      sum = UInt128(t[count]) &+ carry
      t[count - 1] = UInt64(truncatingIfNeeded: sum)
      t[count] = t[count + 1] &+ UInt64(truncatingIfNeeded: sum &>> 64)
    }

    // t < 2n. Always subtract n, then keep whichever of the two is in range.
    var result = result.mutableSpan
    var borrow: UInt128 = 0
    for i in 0..<count {
      let difference = UInt128(t[i]) &- UInt128(n[i]) &- borrow
      result[i] = UInt64(truncatingIfNeeded: difference)
      borrow = (difference &>> 64) & 1
    }
    // All ones when t < n, so when the subtraction borrowed more than t's top limb.
    let keep = UInt64(truncatingIfNeeded: (UInt128(t[count]) &- borrow) &>> 64)
    for i in 0..<count { result[i] = (result[i] & ~keep) | (t[i] & keep) }
  }

  private static func limbs(_ value: BigUInt, count: Int) -> [UInt64] {
    (0..<count).map { i in
      let low = 2 * i < value.words.count ? value.words[2 * i] : 0
      let high = 2 * i + 1 < value.words.count ? value.words[2 * i + 1] : 0
      return UInt64(high) &<< 32 | UInt64(low)
    }
  }
}
