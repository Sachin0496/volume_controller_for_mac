import Testing
import AudioCore

@Suite("Helper process attribution")
struct BundleIdentityTests {
    let knownApps: Set<String> = [
        "com.brave.Browser",
        "com.apple.Music",
        "com.microsoft.VSCode",
    ]

    @Test("A browser helper is attributed to the browser")
    func helperCollapsesToParent() {
        // Otherwise the user sees an idle "Brave Browser" strip that controls nothing, next
        // to a "Brave Browser Helper" strip that holds the actual audio.
        #expect(BundleIdentity.canonical("com.brave.Browser.helper", knownApps: knownApps) == "com.brave.Browser")
    }

    @Test("Deeper helper suffixes collapse to the same parent")
    func nestedHelperSuffix() {
        #expect(BundleIdentity.canonical("com.brave.Browser.helper.renderer", knownApps: knownApps) == "com.brave.Browser")
        #expect(BundleIdentity.canonical("com.brave.Browser.Helper.GPU", knownApps: knownApps) == "com.brave.Browser")
    }

    @Test("An app that is itself known is left alone")
    func knownAppUnchanged() {
        #expect(BundleIdentity.canonical("com.apple.Music", knownApps: knownApps) == "com.apple.Music")
    }

    @Test("A helper whose parent is not running keeps its own identity")
    func unknownParentIsNotInvented() {
        // Collapsing onto an app that does not exist would create a strip with no visible
        // source, which is worse than showing the helper.
        #expect(
            BundleIdentity.canonical("com.example.Thing.helper", knownApps: knownApps)
                == "com.example.Thing.helper"
        )
    }

    @Test("Unrelated bundle IDs pass through untouched")
    func unrelatedUnchanged() {
        #expect(BundleIdentity.canonical("com.apple.WebKit.GPU", knownApps: knownApps) == "com.apple.WebKit.GPU")
        #expect(BundleIdentity.canonical("exec:afplay", knownApps: knownApps) == "exec:afplay")
    }

    @Test("An empty known-app set collapses nothing")
    func noKnownApps() {
        #expect(BundleIdentity.canonical("com.brave.Browser.helper", knownApps: []) == "com.brave.Browser.helper")
    }

    @Test("A bundle ID that is only a helper marker is not collapsed to nothing")
    func degenerateInput() {
        #expect(BundleIdentity.canonical(".helper", knownApps: knownApps) == ".helper")
    }
}
