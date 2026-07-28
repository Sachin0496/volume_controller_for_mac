//
//  VolMixerProtocol.h
//  Contract between the VolMixer app and its HAL plugin.
//
//  Mirrored in Sources/DriverControl/DriverProtocol.swift. Change one and you must change
//  the other — the app talks to the driver through exactly these selectors.
//

#ifndef VolMixerProtocol_h
#define VolMixerProtocol_h

#include <CoreAudio/AudioServerPlugIn.h>

// Identity. The UID is how the app finds this device among the system's devices; names
// are localizable and user-renamable, UIDs are not.
#define kVolMixer_DeviceUID          "VolMixerDevice_UID"
#define kVolMixer_ModelUID           "VolMixerDevice_ModelUID"
#define kVolMixer_DeviceName         "VolMixer"
#define kVolMixer_Manufacturer       "VolMixer"
#define kVolMixer_DriverVersion      "1.0"

// Custom device properties, in the `vmx` space so they cannot collide with Apple's.
enum {
    // Read (CFString): driver version. Also the liveness check — if this answers, the
    // driver is loaded and speaking our protocol.
    kVolMixerProperty_Version     = 'vmxv',
    // Write (CFPropertyList): { "bundleID": String, "gain": Number } for one app.
    kVolMixerProperty_ClientGain  = 'vmxg',
    // Read (CFPropertyList): [ { "bundleID", "pid", "isActive" } ] — clients we can see.
    kVolMixerProperty_ClientList  = 'vmxc',
    // Read (CFPropertyList): [ { "bundleID", "peak" } ] — peak since the last read.
    kVolMixerProperty_ClientPeaks = 'vmxp'
};

// Keys inside those property lists.
#define kVolMixerKey_BundleID   "bundleID"
#define kVolMixerKey_Gain       "gain"
#define kVolMixerKey_PID        "pid"
#define kVolMixerKey_IsActive   "isActive"
#define kVolMixerKey_Peak       "peak"

// Fixed device format. One rate and channel count keeps the driver simple; the pump
// resamples nothing because the aggregate device it builds handles rate conversion.
#define kVolMixer_SampleRate         48000.0
#define kVolMixer_ChannelsPerFrame   2
#define kVolMixer_RingBufferFrames   16384

// Upper bound on tracked clients. A machine playing audio from more than this many
// processes at once does not exist in practice, and a fixed table means the IO path never
// allocates.
#define kVolMixer_MaxClients         64
#define kVolMixer_MaxBundleIDLength  256

#endif /* VolMixerProtocol_h */
