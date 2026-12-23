import Testing
import Foundation
@testable import RadioformAppCore

@Suite("Version comparator")
struct VersionComparatorTests {
    @Test func prereleaseIsOlderThanRelease() throws {
        let pre = try #require(SemanticVersion("2.0.0-beta"))
        let release = try #require(SemanticVersion("2.0.0"))
        #expect(pre < release)
        #expect(!(release < pre))
        #expect(pre != release)
        #expect(VersionManager.isVersionOlder("2.0.0-beta", than: "2.0.0"))
        #expect(!VersionManager.isVersionOlder("2.0.0", than: "2.0.0-beta"))
    }

    @Test func missingComponentsAreZeroAndBuildMetadataIgnored() throws {
        let short = try #require(SemanticVersion("2.0"))
        let full = try #require(SemanticVersion("2.0.0"))
        let withBuild = try #require(SemanticVersion("v2.1.0+build.42"))
        #expect(short == full)
        #expect(!VersionManager.isVersionOlder("2.0", than: "2.0.0"))
        #expect(VersionManager.versionsAreEqual("2.1", "2.1.0"))
        #expect(withBuild != full)
        #expect(VersionManager.versionsAreEqual("2.0.0+abc", "2.0.0"))
    }

    @Test func numericNotLexicographic() throws {
        let older = try #require(SemanticVersion("1.9.0"))
        let newer = try #require(SemanticVersion("1.10.0"))
        #expect(older < newer)
        #expect(VersionManager.isVersionOlder("1.9.0", than: "1.10.0"))
        #expect(!VersionManager.isVersionOlder("1.10.0", than: "1.9.0"))
    }

    @Test func prereleaseIdentifierOrdering() throws {
        let alpha = try #require(SemanticVersion("1.0.0-alpha"))
        let alpha1 = try #require(SemanticVersion("1.0.0-alpha.1"))
        let alphaBeta = try #require(SemanticVersion("1.0.0-alpha.beta"))
        let beta = try #require(SemanticVersion("1.0.0-beta"))
        let release = try #require(SemanticVersion("1.0.0"))
        #expect(alpha < alpha1)
        #expect(alpha1 < alphaBeta)
        #expect(alphaBeta < beta)
        #expect(beta < release)
    }

    @Test func unreadableVersionsAreNotComparable() {
        #expect(SemanticVersion("not-a-version") == nil)
        #expect(SemanticVersion("") == nil)
        #expect(SemanticVersion("1..2") == nil)
        #expect(!VersionManager.isVersionOlder("not-a-version", than: "1.0.0"))
        #expect(!VersionManager.versionsAreEqual("not-a-version", "1.0.0"))
    }
}
