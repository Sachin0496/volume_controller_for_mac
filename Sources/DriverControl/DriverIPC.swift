import CoreAudio
import Foundation

/// Talks to the HAL plugin through custom device properties carrying binary property lists.
///
/// A HAL plugin has no XPC connection to us — the only channel is the property mechanism
/// coreaudiod already forwards. Property lists rather than JSON because the driver is C++
/// inside coreaudiod: CoreFoundation parses plists natively, whereas JSON would mean
/// hand-rolling a parser in the audio server. Both sides also stay free to add fields
/// without breaking a fixed struct layout.
enum DriverIPC {

    static func write<T: Encodable>(
        _ value: T,
        selector: AudioObjectPropertySelector,
        device: AudioObjectID
    ) {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let plist = try? encoder.encode(value) else { return }
        var addr = address(selector)
        var data = plist as CFData
        _ = withUnsafeMutablePointer(to: &data) { pointer in
            AudioObjectSetPropertyData(
                device,
                &addr,
                0,
                nil,
                UInt32(MemoryLayout<CFData>.size),
                pointer
            )
        }
    }

    static func read<T: Decodable>(
        selector: AudioObjectPropertySelector,
        device: AudioObjectID
    ) -> T? {
        var addr = address(selector)
        guard AudioObjectHasProperty(device, &addr) else { return nil }
        var size = UInt32(MemoryLayout<CFData?>.size)
        var value: CFData? = nil
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(device, &addr, 0, nil, &size, pointer)
        }
        guard status == noErr, let value else { return nil }
        return try? PropertyListDecoder().decode(T.self, from: value as Data)
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }
}
