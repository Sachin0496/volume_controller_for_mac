import Foundation

/// Shared state between the UI thread and the render thread.
///
/// The render callback must not allocate, lock, or touch refcounted objects, so gains and
/// peaks live in preallocated raw buffers with a fixed capacity. Slot assignment is owned
/// by the engine on the main thread; the render thread only reads gains and writes peaks.
///
/// Gain writes from the UI are plain float stores. A torn read is not possible for a
/// 32-bit aligned float on arm64, and the render thread ramps toward the target anyway,
/// so a value observed one buffer late is inaudible.
public final class RTChannelTable: @unchecked Sendable {
    public static let capacity = 64

    private let targetGains: UnsafeMutablePointer<Float>
    private let currentGains: UnsafeMutablePointer<Float>
    private let peaks: UnsafeMutablePointer<Float>

    public init() {
        targetGains = .allocate(capacity: RTChannelTable.capacity)
        currentGains = .allocate(capacity: RTChannelTable.capacity)
        peaks = .allocate(capacity: RTChannelTable.capacity)
        targetGains.initialize(repeating: 1, count: RTChannelTable.capacity)
        currentGains.initialize(repeating: 1, count: RTChannelTable.capacity)
        peaks.initialize(repeating: 0, count: RTChannelTable.capacity)
    }

    deinit {
        targetGains.deallocate()
        currentGains.deallocate()
        peaks.deallocate()
    }

    // MARK: - Control thread

    public func setTargetGain(_ gain: Float, slot: Int) {
        guard slot >= 0 && slot < RTChannelTable.capacity else { return }
        targetGains[slot] = gain.isFinite ? min(max(gain, 0), 4) : 0
    }

    /// Snap both target and current, used when a slot is (re)assigned to a new process so
    /// it doesn't ramp up from whatever the previous occupant's gain was.
    public func resetGain(_ gain: Float, slot: Int) {
        guard slot >= 0 && slot < RTChannelTable.capacity else { return }
        let clean = gain.isFinite ? min(max(gain, 0), 4) : 0
        targetGains[slot] = clean
        currentGains[slot] = clean
        peaks[slot] = 0
    }

    /// Read-and-clear: the UI consumes each peak once, so a buffer that arrives between
    /// polls still registers instead of being overwritten and lost.
    public func takePeak(slot: Int) -> Float {
        guard slot >= 0 && slot < RTChannelTable.capacity else { return 0 }
        let value = peaks[slot]
        peaks[slot] = 0
        return value
    }

    /// Raw pointers for the render callback to capture.
    ///
    /// The callback must not perform ARC traffic, so it captures this trivially-copyable
    /// struct instead of the table object itself.
    /// `@unchecked`: raw pointers are not `Sendable`, but the buffers they address live for
    /// the table's lifetime and the access pattern is single-writer per field.
    public struct Handles: @unchecked Sendable {
        public let target: UnsafeMutablePointer<Float>
        public let current: UnsafeMutablePointer<Float>
        public let peaks: UnsafeMutablePointer<Float>
        public let capacity: Int
    }

    public var handles: Handles {
        Handles(target: targetGains, current: currentGains, peaks: peaks, capacity: RTChannelTable.capacity)
    }

    // MARK: - Render thread (no allocation, no locks)

    @inline(__always)
    public func targetGain(slot: Int) -> Float { targetGains[slot] }

    @inline(__always)
    public func currentGain(slot: Int) -> Float { currentGains[slot] }

    @inline(__always)
    public func setCurrentGain(_ gain: Float, slot: Int) { currentGains[slot] = gain }

    @inline(__always)
    public func reportPeak(_ peak: Float, slot: Int) {
        if peak > peaks[slot] { peaks[slot] = peak }
    }
}
