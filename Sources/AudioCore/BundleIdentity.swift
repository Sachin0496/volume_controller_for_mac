import Foundation

/// Works out which app a Core Audio process belongs to.
///
/// Browsers and Electron apps play audio from helper processes, so Core Audio reports
/// `com.brave.Browser.helper` rather than `com.brave.Browser`. Showing that as its own
/// channel strip — next to an idle "Brave Browser" strip that controls nothing — is
/// exactly the kind of thing that makes a mixer feel broken. Collapsing helpers onto their
/// parent gives one strip that actually controls the audio.
public enum BundleIdentity {

    /// Suffix markers that indicate a helper process. Everything from the marker onwards is
    /// dropped, so `com.brave.Browser.helper.renderer` and `com.brave.Browser.helper` both
    /// resolve to the same parent.
    private static let helperMarkers = [".helper", ".Helper"]

    /// - Parameters:
    ///   - bundleID: what Core Audio reported.
    ///   - knownApps: bundle IDs of running applications. The collapse only happens when it
    ///     lands on an app that actually exists — guessing a parent that is not running
    ///     would invent a strip nobody can see the source of.
    public static func canonical(_ bundleID: String, knownApps: Set<String>) -> String {
        if knownApps.contains(bundleID) { return bundleID }

        for marker in helperMarkers {
            guard let range = bundleID.range(of: marker) else { continue }
            let parent = String(bundleID[bundleID.startIndex..<range.lowerBound])
            if !parent.isEmpty && knownApps.contains(parent) { return parent }
        }
        return bundleID
    }
}
