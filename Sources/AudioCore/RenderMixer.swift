// The `UnsafeMutableAudioBufferListPointer` view comes from CoreAudio's Swift overlay.
// This is the one place in AudioCore that needs CoreAudio types; it stays testable
// because it only touches buffer lists, never devices.
import CoreAudio
import Foundation

/// The mix loop that runs on the audio render thread.
///
/// It lives here, apart from the Core Audio device plumbing, for one reason: this is the
/// code that decides what the user actually hears, and it can be driven with synthetic
/// buffer lists in a unit test. Verifying gain, ramping and clipping by ear is not
/// verification.
///
/// Real-time contract — every line must hold to it:
/// no allocation, no locks, no ARC traffic, no syscalls, no unbounded loops.
public enum RenderMixer {

    /// Mix `tapCount` tap input buffers into the first output buffer, applying each tap's
    /// gain from `handles` and recording its pre-fader peak.
    @inline(__always)
    public static func mix(
        input: UnsafePointer<AudioBufferList>,
        output: UnsafeMutablePointer<AudioBufferList>,
        tapCount: Int,
        handles: RTChannelTable.Handles
    ) {
        let outputList = UnsafeMutableAudioBufferListPointer(output)
        guard outputList.count > 0 else { return }

        let outBuffer = outputList[0]
        guard let outData = outBuffer.mData else { return }
        let outChannels = Int(outBuffer.mNumberChannels)
        guard outChannels > 0 else { return }
        let outFrames = Int(outBuffer.mDataByteSize) / (MemoryLayout<Float>.size * outChannels)
        guard outFrames > 0 else { return }
        let out = outData.assumingMemoryBound(to: Float.self)

        // The device hands us a dirty buffer; start from silence so channels we never
        // write stay quiet instead of replaying whatever was there.
        memset(outData, 0, Int(outBuffer.mDataByteSize))

        let inputList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let buffers = min(inputList.count, min(tapCount, handles.capacity))

        for index in 0..<buffers {
            let buffer = inputList[index]
            guard let rawIn = buffer.mData else { continue }
            let inChannels = Int(buffer.mNumberChannels)
            guard inChannels > 0 else { continue }
            let inFrames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * inChannels)
            let frames = min(inFrames, outFrames)
            guard frames > 0 else { continue }
            let samples = rawIn.assumingMemoryBound(to: Float.self)

            let target = handles.target[index]
            var gain = handles.current[index]
            // Ramp across the buffer rather than jumping: an instant gain change on a
            // non-zero sample is an audible click.
            let step = (target - gain) / Float(frames)
            var peak: Float = 0

            for frame in 0..<frames {
                for channel in 0..<outChannels {
                    // A mono tap feeds every output channel; stereo maps straight across.
                    let sourceChannel = inChannels == 1 ? 0 : min(channel, inChannels - 1)
                    let sample = samples[frame * inChannels + sourceChannel]
                    let magnitude = abs(sample)
                    if magnitude > peak { peak = magnitude }
                    out[frame * outChannels + channel] += sample * gain
                }
                gain += step
            }

            handles.current[index] = target
            // Pre-fader peak: the meter keeps moving while an app is muted, which is what
            // makes "why can't I hear this?" answerable at a glance.
            if peak > handles.peaks[index] { handles.peaks[index] = peak }
        }

        // Independent apps summed together can exceed full scale. Clamp rather than hand
        // the hardware samples it will wrap.
        let total = outFrames * outChannels
        for index in 0..<total {
            let value = out[index]
            if value > 1 {
                out[index] = 1
            } else if value < -1 {
                out[index] = -1
            }
        }
    }
}
