import RoostDomain
import Testing

struct AppVersionTests {
  private func version(_ raw: String) throws -> AppVersion {
    try #require(AppVersion(raw))
  }

  @Test func leadingZeroPrereleasesHaveConsistentEqualityHashingAndOrdering() throws {
    let padded = try version("1.2.3-01")
    let plain = try version("1.2.3-1")
    #expect(padded == plain)
    #expect(!(padded < plain))
    #expect(!(plain < padded))
    #expect(padded.hashValue == plain.hashValue)
    #expect(Set([padded, plain]).count == 1)

    let zeroZero = try version("1.2.3-00")
    let zero = try version("1.2.3-0")
    #expect(zeroZero == zero)
    #expect(!(zeroZero < zero))
    #expect(!(zero < zeroZero))
    #expect(zeroZero.hashValue == zero.hashValue)
  }

  @Test func multiSegmentPrereleasesContinuePastNumericallyEqualLeadingZeroSegments() throws {
    let earlier = try version("1.0-01.2")
    let later = try version("1.0-1.3")
    #expect(earlier < later)
    #expect(!(later < earlier))
    #expect(earlier != later)

    let sameA = try version("1.0-01.02")
    let sameB = try version("1.0-1.2")
    #expect(sameA == sameB)
    #expect(sameA.hashValue == sameB.hashValue)

    let shorter = try version("1.0-01")
    let longer = try version("1.0-1.0")
    #expect(shorter < longer)
    #expect(!(longer < shorter))
  }

  @Test func negativeSignsAndOversizedNumbersOrderDeterministicallyWithoutOverflow() throws {
    let zero = try version("1.0-0")
    let one = try version("1.0-1")
    let paddedTen = try version("1.0-010")
    let huge30 = try version("1.0-999999999999999999999999999999")
    let huge31 = try version("1.0-1000000000000000000000000000000")
    let paddedOne = try version("1.0-0000000000000000000000000000001")
    let negative = try version("1.0--1")
    let alpha = try version("1.0-alpha")
    let stable = try version("1.0")
    let stableExpanded = try version("1.0.0")

    #expect(paddedOne == one)
    #expect(paddedOne.hashValue == one.hashValue)
    #expect(stable == stableExpanded)
    #expect(stable.hashValue == stableExpanded.hashValue)

    let ordered = [zero, one, paddedTen, huge30, huge31, negative, alpha, stable]
    for i in ordered.indices {
      #expect(!(ordered[i] < ordered[i]))
      for j in ordered.indices where i != j {
        if i < j {
          #expect(ordered[i] < ordered[j])
          #expect(!(ordered[j] < ordered[i]))
          #expect(ordered[i] != ordered[j])
        } else {
          #expect(ordered[j] < ordered[i])
          #expect(!(ordered[i] < ordered[j]))
          #expect(ordered[i] != ordered[j])
        }
      }
    }
  }

  @Test func strictWeakOrderingAndHashConsistencyHoldAcrossAllPairs() throws {
    let samples = try [
      "1.0-0", "1.0-00", "1.0-01", "1.0-1", "1.0-01.2", "1.0-1.2", "1.0-1.3",
      "1.0-09", "1.0-10", "1.0-999999999999999999999999999999",
      "1.0-1000000000000000000000000000000", "1.0--1", "1.0-01a", "1.0-alpha",
      "1.0-alpha.01", "1.0-alpha.1", "1.0-beta", "1.0", "1.0.0", "1.0.1",
    ].map(version)

    for a in samples {
      #expect(a == a)
      #expect(!(a < a))
      for b in samples {
        let lt = a < b
        let gt = b < a
        let eq = a == b
        // Exactly one of <, ==, > holds for every pair.
        #expect([lt, gt, eq].filter { $0 }.count == 1)
        if eq {
          #expect(a.hashValue == b.hashValue)
        }
        for c in samples {
          if a < b && b < c {
            #expect(a < c)
          }
          if a == b && b == c {
            #expect(a == c)
          }
        }
      }
    }
  }
}
