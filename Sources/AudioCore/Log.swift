import Foundation
import os

/// Unified-logging channels.
///
/// A menu-bar app has nowhere to print, and Core Audio failures are exactly the kind of
/// thing that needs to be diagnosable after the fact:
///
///     log stream --predicate 'subsystem == "com.volmixer"' --level debug
public enum Log {
    public static let engine = Logger(subsystem: "com.volmixer", category: "engine")
    public static let driver = Logger(subsystem: "com.volmixer", category: "driver")
    public static let ui = Logger(subsystem: "com.volmixer", category: "ui")
}
