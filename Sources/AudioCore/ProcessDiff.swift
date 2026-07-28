import Foundation

/// Work out what changed between two process lists.
///
/// The engine only wants to touch the aggregate device's tap list when the *set* of
/// tapped processes actually changes — Core Audio fires process-list notifications far
/// more often than that, and rebuilding taps needlessly causes audible gaps.
public struct ProcessDiff: Equatable, Sendable {
    public var added: [AudioProcessSnapshot]
    public var removed: [AudioProcessSnapshot]

    public var isEmpty: Bool { added.isEmpty && removed.isEmpty }

    public static func between(
        old: [AudioProcessSnapshot],
        new: [AudioProcessSnapshot]
    ) -> ProcessDiff {
        // Identity for tap purposes is the audio object ID: a relaunched app gets a new
        // one and needs a fresh tap even though its bundle ID is unchanged.
        let oldByID = Dictionary(old.map { ($0.audioObjectID, $0) }, uniquingKeysWith: { a, _ in a })
        let newByID = Dictionary(new.map { ($0.audioObjectID, $0) }, uniquingKeysWith: { a, _ in a })
        let added = new.filter { oldByID[$0.audioObjectID] == nil }
        let removed = old.filter { newByID[$0.audioObjectID] == nil }
        return ProcessDiff(added: added, removed: removed)
    }
}
