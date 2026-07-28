//
//  VolMixerDriver.cpp
//  VolMixer's Core Audio HAL plugin — the virtual-driver backend.
//
//  Why a HAL plugin can do per-app volume at all: coreaudiod calls
//  kAudioServerPlugInIOOperationProcessOutput once per client, *before* mixing, and
//  AddDeviceClient hands us that client's pid and bundle ID. So we can scale one app's
//  samples without touching another's. The mixed result is then written into a loopback
//  ring buffer, which the VolMixer app pumps out to real hardware.
//
//  Everything in the IO path is allocation-free and lock-free. The client table is a fixed
//  array; the control thread writes gains, the IO thread reads them, and a stale value for
//  one buffer is inaudible.
//

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>
#include <stdlib.h>
#include <math.h>
#include <os/log.h>

#include "VolMixerProtocol.h"

#pragma mark - Object IDs

// The plugin object ID is fixed by the API; everything else we number ourselves.
enum {
    kObjectID_PlugIn        = kAudioObjectPlugInObject,
    kObjectID_Device        = 2,
    kObjectID_Stream_Input  = 3,
    kObjectID_Stream_Output = 4
};

#pragma mark - State

static os_log_t gLog = NULL;

static AudioServerPlugInHostRef gPlugIn_Host = NULL;
static pthread_mutex_t gStateMutex = PTHREAD_MUTEX_INITIALIZER;

static UInt32   gDevice_IORunningCount = 0;
static Float64  gDevice_SampleRate = kVolMixer_SampleRate;
static Float64  gDevice_HostTicksPerFrame = 0.0;
static UInt64   gDevice_AnchorHostTime = 0;
static UInt64   gDevice_NumberTimeStamps = 0;

// The loopback. Written by WriteMix, read by ReadInput, sized so a whole
// ZeroTimeStampPeriod fits.
static Float32  gRingBuffer[kVolMixer_RingBufferFrames * kVolMixer_ChannelsPerFrame];

/// One tracked client of the device.
///
/// `gain` is written by the control thread and read by the IO thread; `peak` the other way
/// around. Both are atomics rather than mutex-protected because the IO thread must never
/// block, and neither value needs to be consistent with anything else.
struct ClientSlot {
    _Atomic bool    inUse;
    UInt32          clientID;
    pid_t           pid;
    char            bundleID[kVolMixer_MaxBundleIDLength];
    _Atomic float   gain;
    _Atomic float   peak;
    _Atomic bool    sawAudio;
};

static struct ClientSlot gClients[kVolMixer_MaxClients];

/// Gains remembered by bundle ID, so a level survives an app disconnecting and coming
/// back — otherwise every track change in a player would reset its volume.
struct RememberedGain {
    _Atomic bool    inUse;
    char            bundleID[kVolMixer_MaxBundleIDLength];
    _Atomic float   gain;
};

static struct RememberedGain gRemembered[kVolMixer_MaxClients];

#pragma mark - Helpers

static void VolMixer_CopyCFStringToBuffer(CFStringRef inString, char* outBuffer, size_t inSize)
{
    outBuffer[0] = 0;
    if (inString == NULL) { return; }
    CFStringGetCString(inString, outBuffer, (CFIndex)inSize, kCFStringEncodingUTF8);
}

static float VolMixer_RememberedGainFor(const char* inBundleID)
{
    for (int i = 0; i < kVolMixer_MaxClients; ++i) {
        if (atomic_load(&gRemembered[i].inUse) && strcmp(gRemembered[i].bundleID, inBundleID) == 0) {
            return atomic_load(&gRemembered[i].gain);
        }
    }
    return 1.0f;
}

static void VolMixer_RememberGain(const char* inBundleID, float inGain)
{
    for (int i = 0; i < kVolMixer_MaxClients; ++i) {
        if (atomic_load(&gRemembered[i].inUse) && strcmp(gRemembered[i].bundleID, inBundleID) == 0) {
            atomic_store(&gRemembered[i].gain, inGain);
            return;
        }
    }
    for (int i = 0; i < kVolMixer_MaxClients; ++i) {
        bool expected = false;
        if (atomic_compare_exchange_strong(&gRemembered[i].inUse, &expected, true)) {
            strlcpy(gRemembered[i].bundleID, inBundleID, kVolMixer_MaxBundleIDLength);
            atomic_store(&gRemembered[i].gain, inGain);
            return;
        }
    }
    // Table full: the level is simply not remembered. Dropping it is better than evicting
    // an entry the user is actively using.
}

/// Apply a gain to every live client with this bundle ID.
///
/// By bundle ID rather than client ID because that is what the app knows: a browser can
/// have several helper processes on the same bundle ID, and the user set one fader.
static void VolMixer_SetGainForBundleID(const char* inBundleID, float inGain)
{
    VolMixer_RememberGain(inBundleID, inGain);
    for (int i = 0; i < kVolMixer_MaxClients; ++i) {
        if (atomic_load(&gClients[i].inUse) && strcmp(gClients[i].bundleID, inBundleID) == 0) {
            atomic_store(&gClients[i].gain, inGain);
        }
    }
}

static struct ClientSlot* VolMixer_FindClient(UInt32 inClientID)
{
    for (int i = 0; i < kVolMixer_MaxClients; ++i) {
        if (atomic_load(&gClients[i].inUse) && gClients[i].clientID == inClientID) {
            return &gClients[i];
        }
    }
    return NULL;
}

static void VolMixer_FillASBD(AudioStreamBasicDescription* outFormat)
{
    memset(outFormat, 0, sizeof(AudioStreamBasicDescription));
    outFormat->mSampleRate = gDevice_SampleRate;
    outFormat->mFormatID = kAudioFormatLinearPCM;
    outFormat->mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    outFormat->mBytesPerPacket = kVolMixer_ChannelsPerFrame * sizeof(Float32);
    outFormat->mFramesPerPacket = 1;
    outFormat->mBytesPerFrame = kVolMixer_ChannelsPerFrame * sizeof(Float32);
    outFormat->mChannelsPerFrame = kVolMixer_ChannelsPerFrame;
    outFormat->mBitsPerChannel = 32;
}

#pragma mark - Property list construction

static CFDataRef VolMixer_CreateClientListData(void)
{
    CFMutableArrayRef theArray = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    for (int i = 0; i < kVolMixer_MaxClients; ++i) {
        if (!atomic_load(&gClients[i].inUse)) { continue; }

        CFMutableDictionaryRef theDict = CFDictionaryCreateMutable(
            NULL, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

        CFStringRef theBundleID = CFStringCreateWithCString(
            NULL, gClients[i].bundleID, kCFStringEncodingUTF8);
        if (theBundleID != NULL) {
            CFDictionarySetValue(theDict, CFSTR(kVolMixerKey_BundleID), theBundleID);
            CFRelease(theBundleID);
        }

        SInt32 thePID = (SInt32)gClients[i].pid;
        CFNumberRef thePIDNumber = CFNumberCreate(NULL, kCFNumberSInt32Type, &thePID);
        CFDictionarySetValue(theDict, CFSTR(kVolMixerKey_PID), thePIDNumber);
        CFRelease(thePIDNumber);

        // "Active" means audio was seen since the last poll — the same meaning the tap
        // backend's IsRunningOutput has, so the UI behaves identically on both.
        bool theActive = atomic_exchange(&gClients[i].sawAudio, false);
        CFDictionarySetValue(theDict, CFSTR(kVolMixerKey_IsActive),
                             theActive ? kCFBooleanTrue : kCFBooleanFalse);

        CFArrayAppendValue(theArray, theDict);
        CFRelease(theDict);
    }

    CFDataRef theData = CFPropertyListCreateData(
        NULL, theArray, kCFPropertyListBinaryFormat_v1_0, 0, NULL);
    CFRelease(theArray);
    return theData;
}

static CFDataRef VolMixer_CreateClientPeaksData(void)
{
    CFMutableArrayRef theArray = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    for (int i = 0; i < kVolMixer_MaxClients; ++i) {
        if (!atomic_load(&gClients[i].inUse)) { continue; }

        CFMutableDictionaryRef theDict = CFDictionaryCreateMutable(
            NULL, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

        CFStringRef theBundleID = CFStringCreateWithCString(
            NULL, gClients[i].bundleID, kCFStringEncodingUTF8);
        if (theBundleID != NULL) {
            CFDictionarySetValue(theDict, CFSTR(kVolMixerKey_BundleID), theBundleID);
            CFRelease(theBundleID);
        }

        // Read and clear, so a peak between polls registers instead of being lost.
        float thePeak = atomic_exchange(&gClients[i].peak, 0.0f);
        Float64 thePeakValue = (Float64)thePeak;
        CFNumberRef thePeakNumber = CFNumberCreate(NULL, kCFNumberFloat64Type, &thePeakValue);
        CFDictionarySetValue(theDict, CFSTR(kVolMixerKey_Peak), thePeakNumber);
        CFRelease(thePeakNumber);

        CFArrayAppendValue(theArray, theDict);
        CFRelease(theDict);
    }

    CFDataRef theData = CFPropertyListCreateData(
        NULL, theArray, kCFPropertyListBinaryFormat_v1_0, 0, NULL);
    CFRelease(theArray);
    return theData;
}

static void VolMixer_ApplyGainCommand(CFPropertyListRef inPlist)
{
    if (inPlist == NULL || CFGetTypeID(inPlist) != CFDictionaryGetTypeID()) { return; }
    CFDictionaryRef theDict = (CFDictionaryRef)inPlist;

    CFStringRef theBundleID = (CFStringRef)CFDictionaryGetValue(theDict, CFSTR(kVolMixerKey_BundleID));
    CFNumberRef theGain = (CFNumberRef)CFDictionaryGetValue(theDict, CFSTR(kVolMixerKey_Gain));
    if (theBundleID == NULL || CFGetTypeID(theBundleID) != CFStringGetTypeID()) { return; }
    if (theGain == NULL || CFGetTypeID(theGain) != CFNumberGetTypeID()) { return; }

    char theBundleIDBuffer[kVolMixer_MaxBundleIDLength];
    VolMixer_CopyCFStringToBuffer(theBundleID, theBundleIDBuffer, sizeof(theBundleIDBuffer));

    Float64 theGainValue = 1.0;
    CFNumberGetValue(theGain, kCFNumberFloat64Type, &theGainValue);
    if (!isfinite(theGainValue)) { theGainValue = 0.0; }
    if (theGainValue < 0.0) { theGainValue = 0.0; }
    if (theGainValue > 4.0) { theGainValue = 4.0; }

    VolMixer_SetGainForBundleID(theBundleIDBuffer, (float)theGainValue);
}

#pragma mark - Plugin lifecycle

static OSStatus VolMixer_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost)
{
    (void)inDriver;
    gLog = os_log_create("com.volmixer.driver", "driver");
    gPlugIn_Host = inHost;

    struct mach_timebase_info theTimeBase;
    mach_timebase_info(&theTimeBase);
    Float64 theHostClockFrequency = (Float64)theTimeBase.denom / (Float64)theTimeBase.numer;
    theHostClockFrequency *= 1000000000.0;
    gDevice_HostTicksPerFrame = theHostClockFrequency / gDevice_SampleRate;

    memset(gClients, 0, sizeof(gClients));
    memset(gRemembered, 0, sizeof(gRemembered));
    memset(gRingBuffer, 0, sizeof(gRingBuffer));

    os_log(gLog, "VolMixer driver initialized");
    return kAudioHardwareNoError;
}

static OSStatus VolMixer_CreateDevice(AudioServerPlugInDriverRef inDriver,
                                      CFDictionaryRef inDescription,
                                      const AudioServerPlugInClientInfo* inClientInfo,
                                      AudioObjectID* outDeviceObjectID)
{
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    // The device is static — there is exactly one, published at initialization.
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus VolMixer_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID)
{
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus VolMixer_AddDeviceClient(AudioServerPlugInDriverRef inDriver,
                                         AudioObjectID inDeviceObjectID,
                                         const AudioServerPlugInClientInfo* inClientInfo)
{
    (void)inDriver;
    if (inDeviceObjectID != kObjectID_Device) { return kAudioHardwareBadObjectError; }
    if (inClientInfo == NULL) { return kAudioHardwareIllegalOperationError; }

    char theBundleID[kVolMixer_MaxBundleIDLength];
    VolMixer_CopyCFStringToBuffer(inClientInfo->mBundleID, theBundleID, sizeof(theBundleID));
    if (theBundleID[0] == 0) {
        // Unbundled clients (CLI tools, helpers) still need an identity the app can show
        // and remember a level for.
        snprintf(theBundleID, sizeof(theBundleID), "pid:%d", (int)inClientInfo->mProcessID);
    }

    for (int i = 0; i < kVolMixer_MaxClients; ++i) {
        bool expected = false;
        if (atomic_compare_exchange_strong(&gClients[i].inUse, &expected, true)) {
            gClients[i].clientID = inClientInfo->mClientID;
            gClients[i].pid = inClientInfo->mProcessID;
            strlcpy(gClients[i].bundleID, theBundleID, kVolMixer_MaxBundleIDLength);
            atomic_store(&gClients[i].gain, VolMixer_RememberedGainFor(theBundleID));
            atomic_store(&gClients[i].peak, 0.0f);
            atomic_store(&gClients[i].sawAudio, false);
            os_log(gLog, "client added: %{public}s (pid %d)", theBundleID, (int)inClientInfo->mProcessID);
            return kAudioHardwareNoError;
        }
    }

    // Out of slots: let the client play at unity rather than refusing it audio.
    os_log_error(gLog, "client table full, %{public}s will play unmixed", theBundleID);
    return kAudioHardwareNoError;
}

static OSStatus VolMixer_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver,
                                            AudioObjectID inDeviceObjectID,
                                            const AudioServerPlugInClientInfo* inClientInfo)
{
    (void)inDriver;
    if (inDeviceObjectID != kObjectID_Device) { return kAudioHardwareBadObjectError; }
    if (inClientInfo == NULL) { return kAudioHardwareIllegalOperationError; }

    struct ClientSlot* theSlot = VolMixer_FindClient(inClientInfo->mClientID);
    if (theSlot != NULL) {
        atomic_store(&theSlot->inUse, false);
    }
    return kAudioHardwareNoError;
}

static OSStatus VolMixer_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver,
                                                          AudioObjectID inDeviceObjectID,
                                                          UInt64 inChangeAction,
                                                          void* inChangeInfo)
{
    (void)inDriver; (void)inChangeInfo;
    if (inDeviceObjectID != kObjectID_Device) { return kAudioHardwareBadObjectError; }

    // The only configuration change we request is a sample-rate switch, carried in the
    // action.
    Float64 theNewRate = (Float64)inChangeAction;
    if (theNewRate != 44100.0 && theNewRate != 48000.0) {
        return kAudioHardwareIllegalOperationError;
    }

    pthread_mutex_lock(&gStateMutex);
    gDevice_SampleRate = theNewRate;
    struct mach_timebase_info theTimeBase;
    mach_timebase_info(&theTimeBase);
    Float64 theHostClockFrequency = ((Float64)theTimeBase.denom / (Float64)theTimeBase.numer) * 1000000000.0;
    gDevice_HostTicksPerFrame = theHostClockFrequency / gDevice_SampleRate;
    pthread_mutex_unlock(&gStateMutex);

    return kAudioHardwareNoError;
}

static OSStatus VolMixer_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver,
                                                         AudioObjectID inDeviceObjectID,
                                                         UInt64 inChangeAction,
                                                         void* inChangeInfo)
{
    (void)inDriver; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    return kAudioHardwareNoError;
}

#pragma mark - Properties

static Boolean VolMixer_HasProperty(AudioServerPlugInDriverRef inDriver,
                                    AudioObjectID inObjectID,
                                    pid_t inClientProcessID,
                                    const AudioObjectPropertyAddress* inAddress)
{
    (void)inDriver; (void)inClientProcessID;
    if (inAddress == NULL) { return false; }

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                case kAudioPlugInPropertyTranslateUIDToDevice:
                case kAudioPlugInPropertyResourceBundle:
                    return true;
            }
            break;

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioObjectPropertyCustomPropertyInfoList:
                case kAudioDevicePropertyDeviceUID:
                case kAudioDevicePropertyModelUID:
                case kAudioDevicePropertyTransportType:
                case kAudioDevicePropertyRelatedDevices:
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyDeviceIsRunning:
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertyStreams:
                case kAudioObjectPropertyControlList:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyNominalSampleRate:
                case kAudioDevicePropertyAvailableNominalSampleRates:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyZeroTimeStampPeriod:
                case kAudioDevicePropertyPreferredChannelsForStereo:
                case kVolMixerProperty_Version:
                case kVolMixerProperty_ClientGain:
                case kVolMixerProperty_ClientList:
                case kVolMixerProperty_ClientPeaks:
                    return true;
            }
            break;

        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioStreamPropertyIsActive:
                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyTerminalType:
                case kAudioStreamPropertyStartingChannel:
                case kAudioStreamPropertyLatency:
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats:
                    return true;
            }
            break;
    }
    return false;
}

static OSStatus VolMixer_IsPropertySettable(AudioServerPlugInDriverRef inDriver,
                                            AudioObjectID inObjectID,
                                            pid_t inClientProcessID,
                                            const AudioObjectPropertyAddress* inAddress,
                                            Boolean* outIsSettable)
{
    (void)inDriver; (void)inClientProcessID;
    if (inAddress == NULL || outIsSettable == NULL) { return kAudioHardwareIllegalOperationError; }

    *outIsSettable = false;
    if (inObjectID == kObjectID_Device) {
        switch (inAddress->mSelector) {
            case kAudioDevicePropertyNominalSampleRate:
            case kVolMixerProperty_ClientGain:
                *outIsSettable = true;
                break;
        }
    }
    return kAudioHardwareNoError;
}

static OSStatus VolMixer_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver,
                                             AudioObjectID inObjectID,
                                             pid_t inClientProcessID,
                                             const AudioObjectPropertyAddress* inAddress,
                                             UInt32 inQualifierDataSize,
                                             const void* inQualifierData,
                                             UInt32* outDataSize)
{
    (void)inDriver; (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inAddress == NULL || outDataSize == NULL) { return kAudioHardwareIllegalOperationError; }

    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioPlugInPropertyResourceBundle:
        case kVolMixerProperty_Version:
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
            if (inObjectID == kObjectID_PlugIn) {
                *outDataSize = sizeof(AudioObjectID);
            } else if (inObjectID == kObjectID_Device) {
                *outDataSize = 2 * sizeof(AudioObjectID);
            } else {
                *outDataSize = 0;
            }
            return kAudioHardwareNoError;
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioDevicePropertyRelatedDevices:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyStreams:
            if (inAddress->mScope == kAudioObjectPropertyScopeGlobal) {
                *outDataSize = 2 * sizeof(AudioObjectID);
            } else {
                *outDataSize = sizeof(AudioObjectID);
            }
            return kAudioHardwareNoError;
        case kAudioObjectPropertyControlList:
            *outDataSize = 0;
            return kAudioHardwareNoError;
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
            // Note: kAudioStreamPropertyLatency is the same four-char code as
            // kAudioDevicePropertyLatency, handled above.
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyNominalSampleRate:
            *outDataSize = sizeof(Float64);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyAvailableNominalSampleRates:
            *outDataSize = 2 * sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyPreferredChannelsForStereo:
            *outDataSize = 2 * sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyCustomPropertyInfoList:
            *outDataSize = 4 * sizeof(AudioServerPlugInCustomPropertyInfo);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            *outDataSize = sizeof(AudioStreamBasicDescription);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            *outDataSize = 2 * sizeof(AudioStreamRangedDescription);
            return kAudioHardwareNoError;
        case kVolMixerProperty_ClientGain:
        case kVolMixerProperty_ClientList:
        case kVolMixerProperty_ClientPeaks:
            *outDataSize = sizeof(CFPropertyListRef);
            return kAudioHardwareNoError;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus VolMixer_GetPropertyData(AudioServerPlugInDriverRef inDriver,
                                         AudioObjectID inObjectID,
                                         pid_t inClientProcessID,
                                         const AudioObjectPropertyAddress* inAddress,
                                         UInt32 inQualifierDataSize,
                                         const void* inQualifierData,
                                         UInt32 inDataSize,
                                         UInt32* outDataSize,
                                         void* outData)
{
    (void)inDriver; (void)inClientProcessID;
    if (inAddress == NULL || outDataSize == NULL || outData == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass: {
            if (inDataSize < sizeof(AudioClassID)) { return kAudioHardwareBadPropertySizeError; }
            AudioClassID theValue = kAudioObjectClassID;
            if (inObjectID == kObjectID_Device) { theValue = kAudioObjectClassID; }
            *((AudioClassID*)outData) = theValue;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        }
        case kAudioObjectPropertyClass: {
            if (inDataSize < sizeof(AudioClassID)) { return kAudioHardwareBadPropertySizeError; }
            AudioClassID theValue = kAudioPlugInClassID;
            if (inObjectID == kObjectID_Device) {
                theValue = kAudioDeviceClassID;
            } else if (inObjectID == kObjectID_Stream_Input || inObjectID == kObjectID_Stream_Output) {
                theValue = kAudioStreamClassID;
            }
            *((AudioClassID*)outData) = theValue;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        }
        case kAudioObjectPropertyOwner: {
            if (inDataSize < sizeof(AudioObjectID)) { return kAudioHardwareBadPropertySizeError; }
            AudioObjectID theValue = kAudioObjectUnknown;
            if (inObjectID == kObjectID_Device) {
                theValue = kObjectID_PlugIn;
            } else if (inObjectID == kObjectID_Stream_Input || inObjectID == kObjectID_Stream_Output) {
                theValue = kObjectID_Device;
            }
            *((AudioObjectID*)outData) = theValue;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        case kAudioObjectPropertyName: {
            if (inDataSize < sizeof(CFStringRef)) { return kAudioHardwareBadPropertySizeError; }
            *((CFStringRef*)outData) = CFStringCreateWithCString(NULL, kVolMixer_DeviceName, kCFStringEncodingUTF8);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        }
        case kAudioObjectPropertyManufacturer: {
            if (inDataSize < sizeof(CFStringRef)) { return kAudioHardwareBadPropertySizeError; }
            *((CFStringRef*)outData) = CFStringCreateWithCString(NULL, kVolMixer_Manufacturer, kCFStringEncodingUTF8);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        }
        case kAudioObjectPropertyOwnedObjects: {
            if (inObjectID == kObjectID_PlugIn) {
                if (inDataSize < sizeof(AudioObjectID)) { *outDataSize = 0; return kAudioHardwareNoError; }
                ((AudioObjectID*)outData)[0] = kObjectID_Device;
                *outDataSize = sizeof(AudioObjectID);
            } else if (inObjectID == kObjectID_Device) {
                UInt32 theCount = inDataSize / sizeof(AudioObjectID);
                if (theCount > 2) { theCount = 2; }
                AudioObjectID theObjects[2] = { kObjectID_Stream_Input, kObjectID_Stream_Output };
                memcpy(outData, theObjects, theCount * sizeof(AudioObjectID));
                *outDataSize = theCount * sizeof(AudioObjectID);
            } else {
                *outDataSize = 0;
            }
            return kAudioHardwareNoError;
        }
        case kAudioPlugInPropertyDeviceList: {
            if (inDataSize < sizeof(AudioObjectID)) { *outDataSize = 0; return kAudioHardwareNoError; }
            ((AudioObjectID*)outData)[0] = kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            if (inQualifierDataSize < sizeof(CFStringRef) || inQualifierData == NULL) {
                return kAudioHardwareBadPropertySizeError;
            }
            if (inDataSize < sizeof(AudioObjectID)) { return kAudioHardwareBadPropertySizeError; }
            CFStringRef theUID = *((const CFStringRef*)inQualifierData);
            CFStringRef theOurUID = CFStringCreateWithCString(NULL, kVolMixer_DeviceUID, kCFStringEncodingUTF8);
            Boolean theMatches = (theUID != NULL) && CFEqual(theUID, theOurUID);
            CFRelease(theOurUID);
            *((AudioObjectID*)outData) = theMatches ? kObjectID_Device : kAudioObjectUnknown;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        case kAudioPlugInPropertyResourceBundle: {
            if (inDataSize < sizeof(CFStringRef)) { return kAudioHardwareBadPropertySizeError; }
            *((CFStringRef*)outData) = CFStringCreateWithCString(NULL, "", kCFStringEncodingUTF8);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyDeviceUID: {
            if (inDataSize < sizeof(CFStringRef)) { return kAudioHardwareBadPropertySizeError; }
            *((CFStringRef*)outData) = CFStringCreateWithCString(NULL, kVolMixer_DeviceUID, kCFStringEncodingUTF8);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyModelUID: {
            if (inDataSize < sizeof(CFStringRef)) { return kAudioHardwareBadPropertySizeError; }
            *((CFStringRef*)outData) = CFStringCreateWithCString(NULL, kVolMixer_ModelUID, kCFStringEncodingUTF8);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyTransportType: {
            if (inDataSize < sizeof(UInt32)) { return kAudioHardwareBadPropertySizeError; }
            *((UInt32*)outData) = kAudioDeviceTransportTypeVirtual;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyRelatedDevices: {
            if (inDataSize < sizeof(AudioObjectID)) { *outDataSize = 0; return kAudioHardwareNoError; }
            ((AudioObjectID*)outData)[0] = kObjectID_Device;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyIsHidden: {
            if (inDataSize < sizeof(UInt32)) { return kAudioHardwareBadPropertySizeError; }
            *((UInt32*)outData) = 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: {
            if (inDataSize < sizeof(UInt32)) { return kAudioHardwareBadPropertySizeError; }
            *((UInt32*)outData) = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyDeviceIsRunning: {
            if (inDataSize < sizeof(UInt32)) { return kAudioHardwareBadPropertySizeError; }
            pthread_mutex_lock(&gStateMutex);
            UInt32 theValue = (gDevice_IORunningCount > 0) ? 1 : 0;
            pthread_mutex_unlock(&gStateMutex);
            *((UInt32*)outData) = theValue;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyStreams: {
            UInt32 theCount = inDataSize / sizeof(AudioObjectID);
            UInt32 theWritten = 0;
            if (inAddress->mScope == kAudioObjectPropertyScopeGlobal) {
                if (theCount > 0) { ((AudioObjectID*)outData)[0] = kObjectID_Stream_Input; theWritten = 1; }
                if (theCount > 1) { ((AudioObjectID*)outData)[1] = kObjectID_Stream_Output; theWritten = 2; }
            } else if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                if (theCount > 0) { ((AudioObjectID*)outData)[0] = kObjectID_Stream_Input; theWritten = 1; }
            } else if (inAddress->mScope == kAudioObjectPropertyScopeOutput) {
                if (theCount > 0) { ((AudioObjectID*)outData)[0] = kObjectID_Stream_Output; theWritten = 1; }
            }
            *outDataSize = theWritten * sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        case kAudioObjectPropertyControlList: {
            // No volume or mute controls: per-app gain is VolMixer's job, and the master
            // level belongs to the real output device the pump feeds.
            *outDataSize = 0;
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyNominalSampleRate: {
            if (inDataSize < sizeof(Float64)) { return kAudioHardwareBadPropertySizeError; }
            pthread_mutex_lock(&gStateMutex);
            Float64 theValue = gDevice_SampleRate;
            pthread_mutex_unlock(&gStateMutex);
            *((Float64*)outData) = theValue;
            *outDataSize = sizeof(Float64);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            UInt32 theCount = inDataSize / sizeof(AudioValueRange);
            AudioValueRange theRates[2] = { { 44100.0, 44100.0 }, { 48000.0, 48000.0 } };
            if (theCount > 2) { theCount = 2; }
            memcpy(outData, theRates, theCount * sizeof(AudioValueRange));
            *outDataSize = theCount * sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyZeroTimeStampPeriod: {
            if (inDataSize < sizeof(UInt32)) { return kAudioHardwareBadPropertySizeError; }
            *((UInt32*)outData) = kVolMixer_RingBufferFrames;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            if (inDataSize < 2 * sizeof(UInt32)) { return kAudioHardwareBadPropertySizeError; }
            ((UInt32*)outData)[0] = 1;
            ((UInt32*)outData)[1] = 2;
            *outDataSize = 2 * sizeof(UInt32);
            return kAudioHardwareNoError;
        }
        case kAudioObjectPropertyCustomPropertyInfoList: {
            // Without this the HAL will not forward our custom selectors at all — the app
            // would see a device that ignores every control message.
            AudioServerPlugInCustomPropertyInfo theInfo[4];
            theInfo[0].mSelector = kVolMixerProperty_Version;
            theInfo[0].mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFString;
            theInfo[0].mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;
            theInfo[1].mSelector = kVolMixerProperty_ClientGain;
            theInfo[1].mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList;
            theInfo[1].mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;
            theInfo[2].mSelector = kVolMixerProperty_ClientList;
            theInfo[2].mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList;
            theInfo[2].mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;
            theInfo[3].mSelector = kVolMixerProperty_ClientPeaks;
            theInfo[3].mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList;
            theInfo[3].mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;

            UInt32 theCount = inDataSize / sizeof(AudioServerPlugInCustomPropertyInfo);
            if (theCount > 4) { theCount = 4; }
            memcpy(outData, theInfo, theCount * sizeof(AudioServerPlugInCustomPropertyInfo));
            *outDataSize = theCount * sizeof(AudioServerPlugInCustomPropertyInfo);
            return kAudioHardwareNoError;
        }
        case kAudioStreamPropertyIsActive: {
            if (inDataSize < sizeof(UInt32)) { return kAudioHardwareBadPropertySizeError; }
            *((UInt32*)outData) = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        }
        case kAudioStreamPropertyDirection: {
            if (inDataSize < sizeof(UInt32)) { return kAudioHardwareBadPropertySizeError; }
            *((UInt32*)outData) = (inObjectID == kObjectID_Stream_Input) ? 1 : 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        }
        case kAudioStreamPropertyTerminalType: {
            if (inDataSize < sizeof(UInt32)) { return kAudioHardwareBadPropertySizeError; }
            *((UInt32*)outData) = (inObjectID == kObjectID_Stream_Input)
                ? kAudioStreamTerminalTypeMicrophone
                : kAudioStreamTerminalTypeSpeaker;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        }
        case kAudioStreamPropertyStartingChannel: {
            if (inDataSize < sizeof(UInt32)) { return kAudioHardwareBadPropertySizeError; }
            *((UInt32*)outData) = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        }
        // kAudioStreamPropertyLatency shares its four-char code with
        // kAudioDevicePropertyLatency, handled above — both report zero.
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: {
            if (inDataSize < sizeof(AudioStreamBasicDescription)) { return kAudioHardwareBadPropertySizeError; }
            pthread_mutex_lock(&gStateMutex);
            VolMixer_FillASBD((AudioStreamBasicDescription*)outData);
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(AudioStreamBasicDescription);
            return kAudioHardwareNoError;
        }
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            UInt32 theCount = inDataSize / sizeof(AudioStreamRangedDescription);
            if (theCount > 2) { theCount = 2; }
            AudioStreamRangedDescription theFormats[2];
            memset(theFormats, 0, sizeof(theFormats));
            Float64 theRates[2] = { 44100.0, 48000.0 };
            for (UInt32 i = 0; i < 2; ++i) {
                theFormats[i].mFormat.mSampleRate = theRates[i];
                theFormats[i].mFormat.mFormatID = kAudioFormatLinearPCM;
                theFormats[i].mFormat.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
                theFormats[i].mFormat.mBytesPerPacket = kVolMixer_ChannelsPerFrame * sizeof(Float32);
                theFormats[i].mFormat.mFramesPerPacket = 1;
                theFormats[i].mFormat.mBytesPerFrame = kVolMixer_ChannelsPerFrame * sizeof(Float32);
                theFormats[i].mFormat.mChannelsPerFrame = kVolMixer_ChannelsPerFrame;
                theFormats[i].mFormat.mBitsPerChannel = 32;
                theFormats[i].mSampleRateRange.mMinimum = theRates[i];
                theFormats[i].mSampleRateRange.mMaximum = theRates[i];
            }
            memcpy(outData, theFormats, theCount * sizeof(AudioStreamRangedDescription));
            *outDataSize = theCount * sizeof(AudioStreamRangedDescription);
            return kAudioHardwareNoError;
        }
        case kVolMixerProperty_Version: {
            if (inDataSize < sizeof(CFStringRef)) { return kAudioHardwareBadPropertySizeError; }
            *((CFStringRef*)outData) = CFStringCreateWithCString(NULL, kVolMixer_DriverVersion, kCFStringEncodingUTF8);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        }
        case kVolMixerProperty_ClientList:
        case kVolMixerProperty_ClientPeaks: {
            if (inDataSize < sizeof(CFPropertyListRef)) { return kAudioHardwareBadPropertySizeError; }
            CFDataRef theData = (inAddress->mSelector == kVolMixerProperty_ClientList)
                ? VolMixer_CreateClientListData()
                : VolMixer_CreateClientPeaksData();
            // The app decodes a binary plist, so hand back the data itself rather than a
            // live CF collection — one representation, no ambiguity about ownership.
            *((CFPropertyListRef*)outData) = theData;
            *outDataSize = sizeof(CFPropertyListRef);
            return kAudioHardwareNoError;
        }
        case kVolMixerProperty_ClientGain: {
            // Write-only: reading it back would mean choosing one client arbitrarily.
            if (inDataSize < sizeof(CFPropertyListRef)) { return kAudioHardwareBadPropertySizeError; }
            *((CFPropertyListRef*)outData) = NULL;
            *outDataSize = sizeof(CFPropertyListRef);
            return kAudioHardwareNoError;
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus VolMixer_SetPropertyData(AudioServerPlugInDriverRef inDriver,
                                         AudioObjectID inObjectID,
                                         pid_t inClientProcessID,
                                         const AudioObjectPropertyAddress* inAddress,
                                         UInt32 inQualifierDataSize,
                                         const void* inQualifierData,
                                         UInt32 inDataSize,
                                         const void* inData)
{
    (void)inDriver; (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inAddress == NULL || inData == NULL) { return kAudioHardwareIllegalOperationError; }
    if (inObjectID != kObjectID_Device) { return kAudioHardwareBadObjectError; }

    switch (inAddress->mSelector) {
        case kAudioDevicePropertyNominalSampleRate: {
            if (inDataSize < sizeof(Float64)) { return kAudioHardwareBadPropertySizeError; }
            Float64 theNewRate = *((const Float64*)inData);
            if (theNewRate != 44100.0 && theNewRate != 48000.0) {
                return kAudioHardwareIllegalOperationError;
            }
            pthread_mutex_lock(&gStateMutex);
            Float64 theCurrent = gDevice_SampleRate;
            pthread_mutex_unlock(&gStateMutex);
            if (theNewRate != theCurrent && gPlugIn_Host != NULL) {
                // A rate change has to go through the host so it can stop IO first.
                gPlugIn_Host->RequestDeviceConfigurationChange(
                    gPlugIn_Host, kObjectID_Device, (UInt64)theNewRate, NULL);
            }
            return kAudioHardwareNoError;
        }
        case kVolMixerProperty_ClientGain: {
            if (inDataSize < sizeof(CFPropertyListRef)) { return kAudioHardwareBadPropertySizeError; }
            CFPropertyListRef theIncoming = *((const CFPropertyListRef*)inData);
            if (theIncoming == NULL) { return kAudioHardwareIllegalOperationError; }

            // Accept either a dictionary or the binary plist data holding one, so the app
            // side can send whichever is convenient.
            if (CFGetTypeID(theIncoming) == CFDataGetTypeID()) {
                CFPropertyListRef theParsed = CFPropertyListCreateWithData(
                    NULL, (CFDataRef)theIncoming, kCFPropertyListImmutable, NULL, NULL);
                if (theParsed != NULL) {
                    VolMixer_ApplyGainCommand(theParsed);
                    CFRelease(theParsed);
                }
            } else {
                VolMixer_ApplyGainCommand(theIncoming);
            }
            return kAudioHardwareNoError;
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

#pragma mark - IO

static OSStatus VolMixer_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID)
{
    (void)inDriver; (void)inClientID;
    if (inDeviceObjectID != kObjectID_Device) { return kAudioHardwareBadObjectError; }

    pthread_mutex_lock(&gStateMutex);
    if (gDevice_IORunningCount == 0) {
        // First client starts the clock. Anchoring here rather than at load time keeps the
        // timeline from being wildly in the past.
        gDevice_NumberTimeStamps = 0;
        gDevice_AnchorHostTime = mach_absolute_time();
        memset(gRingBuffer, 0, sizeof(gRingBuffer));
    }
    ++gDevice_IORunningCount;
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus VolMixer_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID)
{
    (void)inDriver; (void)inClientID;
    if (inDeviceObjectID != kObjectID_Device) { return kAudioHardwareBadObjectError; }

    pthread_mutex_lock(&gStateMutex);
    if (gDevice_IORunningCount > 0) { --gDevice_IORunningCount; }
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus VolMixer_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver,
                                          AudioObjectID inDeviceObjectID,
                                          UInt32 inClientID,
                                          Float64* outSampleTime,
                                          UInt64* outHostTime,
                                          UInt64* outSeed)
{
    (void)inDriver; (void)inClientID;
    if (inDeviceObjectID != kObjectID_Device) { return kAudioHardwareBadObjectError; }

    pthread_mutex_lock(&gStateMutex);
    UInt64 theCurrentHostTime = mach_absolute_time();
    Float64 theHostTicksPerRingBuffer = gDevice_HostTicksPerFrame * (Float64)kVolMixer_RingBufferFrames;
    Float64 theHostTickOffset = ((Float64)(gDevice_NumberTimeStamps + 1)) * theHostTicksPerRingBuffer;
    UInt64 theNextHostTime = gDevice_AnchorHostTime + (UInt64)theHostTickOffset;
    if (theNextHostTime <= theCurrentHostTime) {
        ++gDevice_NumberTimeStamps;
    }
    *outSampleTime = (Float64)(gDevice_NumberTimeStamps * kVolMixer_RingBufferFrames);
    *outHostTime = gDevice_AnchorHostTime +
        (UInt64)(((Float64)gDevice_NumberTimeStamps) * theHostTicksPerRingBuffer);
    *outSeed = 1;
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus VolMixer_WillDoIOOperation(AudioServerPlugInDriverRef inDriver,
                                           AudioObjectID inDeviceObjectID,
                                           UInt32 inClientID,
                                           UInt32 inOperationID,
                                           Boolean* outWillDo,
                                           Boolean* outWillDoInPlace)
{
    (void)inDriver; (void)inClientID;
    if (inDeviceObjectID != kObjectID_Device) { return kAudioHardwareBadObjectError; }
    if (outWillDo == NULL || outWillDoInPlace == NULL) { return kAudioHardwareIllegalOperationError; }

    switch (inOperationID) {
        case kAudioServerPlugInIOOperationReadInput:
        case kAudioServerPlugInIOOperationWriteMix:
            *outWillDo = true;
            *outWillDoInPlace = true;
            break;
        case kAudioServerPlugInIOOperationProcessOutput:
            // This is the whole point of the driver backend: per-client, pre-mix, in place.
            *outWillDo = true;
            *outWillDoInPlace = true;
            break;
        default:
            *outWillDo = false;
            *outWillDoInPlace = true;
            break;
    }
    return kAudioHardwareNoError;
}

static OSStatus VolMixer_BeginIOOperation(AudioServerPlugInDriverRef inDriver,
                                          AudioObjectID inDeviceObjectID,
                                          UInt32 inClientID,
                                          UInt32 inOperationID,
                                          UInt32 inIOBufferFrameSize,
                                          const AudioServerPlugInIOCycleInfo* inIOCycleInfo)
{
    (void)inDriver; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDeviceObjectID != kObjectID_Device) { return kAudioHardwareBadObjectError; }
    return kAudioHardwareNoError;
}

static OSStatus VolMixer_DoIOOperation(AudioServerPlugInDriverRef inDriver,
                                       AudioObjectID inDeviceObjectID,
                                       AudioObjectID inStreamObjectID,
                                       UInt32 inClientID,
                                       UInt32 inOperationID,
                                       UInt32 inIOBufferFrameSize,
                                       const AudioServerPlugInIOCycleInfo* inIOCycleInfo,
                                       void* ioMainBuffer,
                                       void* ioSecondaryBuffer)
{
    (void)inDriver; (void)inStreamObjectID; (void)ioSecondaryBuffer;
    if (inDeviceObjectID != kObjectID_Device) { return kAudioHardwareBadObjectError; }
    if (ioMainBuffer == NULL || inIOCycleInfo == NULL) { return kAudioHardwareNoError; }

    const UInt32 theSampleCount = inIOBufferFrameSize * kVolMixer_ChannelsPerFrame;
    Float32* theBuffer = (Float32*)ioMainBuffer;

    switch (inOperationID) {
        case kAudioServerPlugInIOOperationProcessOutput: {
            // Per client, before mixing: scale their samples and note how loud they were.
            struct ClientSlot* theSlot = VolMixer_FindClient(inClientID);
            float theGain = (theSlot != NULL) ? atomic_load(&theSlot->gain) : 1.0f;
            float thePeak = 0.0f;

            for (UInt32 i = 0; i < theSampleCount; ++i) {
                float theSample = theBuffer[i];
                float theMagnitude = fabsf(theSample);
                if (theMagnitude > thePeak) { thePeak = theMagnitude; }
                theBuffer[i] = theSample * theGain;
            }

            if (theSlot != NULL) {
                // Pre-fader peak, matching the tap backend: a muted app still meters.
                float thePrevious = atomic_load(&theSlot->peak);
                if (thePeak > thePrevious) { atomic_store(&theSlot->peak, thePeak); }
                if (thePeak > 0.0f) { atomic_store(&theSlot->sawAudio, true); }
            }
            break;
        }

        case kAudioServerPlugInIOOperationWriteMix: {
            // The finished mix goes into the loopback for the app's pump to collect.
            UInt64 theStartFrame = (UInt64)inIOCycleInfo->mOutputTime.mSampleTime;
            for (UInt32 frame = 0; frame < inIOBufferFrameSize; ++frame) {
                UInt64 theRingFrame = (theStartFrame + frame) % kVolMixer_RingBufferFrames;
                for (UInt32 channel = 0; channel < kVolMixer_ChannelsPerFrame; ++channel) {
                    gRingBuffer[theRingFrame * kVolMixer_ChannelsPerFrame + channel] =
                        theBuffer[frame * kVolMixer_ChannelsPerFrame + channel];
                }
            }
            break;
        }

        case kAudioServerPlugInIOOperationReadInput: {
            UInt64 theStartFrame = (UInt64)inIOCycleInfo->mInputTime.mSampleTime;
            for (UInt32 frame = 0; frame < inIOBufferFrameSize; ++frame) {
                UInt64 theRingFrame = (theStartFrame + frame) % kVolMixer_RingBufferFrames;
                for (UInt32 channel = 0; channel < kVolMixer_ChannelsPerFrame; ++channel) {
                    theBuffer[frame * kVolMixer_ChannelsPerFrame + channel] =
                        gRingBuffer[theRingFrame * kVolMixer_ChannelsPerFrame + channel];
                }
            }
            break;
        }
    }

    return kAudioHardwareNoError;
}

static OSStatus VolMixer_EndIOOperation(AudioServerPlugInDriverRef inDriver,
                                        AudioObjectID inDeviceObjectID,
                                        UInt32 inClientID,
                                        UInt32 inOperationID,
                                        UInt32 inIOBufferFrameSize,
                                        const AudioServerPlugInIOCycleInfo* inIOCycleInfo)
{
    (void)inDriver; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDeviceObjectID != kObjectID_Device) { return kAudioHardwareBadObjectError; }
    return kAudioHardwareNoError;
}

#pragma mark - COM plumbing

static AudioServerPlugInDriverInterface gAudioServerPlugInDriverInterface;
static AudioServerPlugInDriverInterface* gAudioServerPlugInDriverInterfacePtr = &gAudioServerPlugInDriverInterface;
static AudioServerPlugInDriverRef gAudioServerPlugInDriverRef = &gAudioServerPlugInDriverInterfacePtr;
static UInt32 gAudioServerPlugInDriverRefCount = 1;

static HRESULT VolMixer_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface)
{
    if (inDriver != gAudioServerPlugInDriverRef) { return kAudioHardwareBadObjectError; }
    if (outInterface == NULL) { return kAudioHardwareIllegalOperationError; }

    CFUUIDRef theRequestedUUID = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (theRequestedUUID == NULL) { return kAudioHardwareIllegalOperationError; }

    Boolean theMatches = CFEqual(theRequestedUUID, IUnknownUUID) ||
                         CFEqual(theRequestedUUID, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(theRequestedUUID);
    if (!theMatches) { return E_NOINTERFACE; }

    ++gAudioServerPlugInDriverRefCount;
    *outInterface = gAudioServerPlugInDriverRef;
    return S_OK;
}

static ULONG VolMixer_AddRef(void* inDriver)
{
    if (inDriver != gAudioServerPlugInDriverRef) { return 0; }
    if (gAudioServerPlugInDriverRefCount < UINT32_MAX) { ++gAudioServerPlugInDriverRefCount; }
    return gAudioServerPlugInDriverRefCount;
}

static ULONG VolMixer_Release(void* inDriver)
{
    if (inDriver != gAudioServerPlugInDriverRef) { return 0; }
    if (gAudioServerPlugInDriverRefCount > 0) { --gAudioServerPlugInDriverRefCount; }
    return gAudioServerPlugInDriverRefCount;
}

extern "C" void* VolMixerDriverFactory(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID)
{
    (void)inAllocator;
    if (!CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) { return NULL; }

    gAudioServerPlugInDriverInterface._reserved = NULL;
    gAudioServerPlugInDriverInterface.QueryInterface = VolMixer_QueryInterface;
    gAudioServerPlugInDriverInterface.AddRef = VolMixer_AddRef;
    gAudioServerPlugInDriverInterface.Release = VolMixer_Release;
    gAudioServerPlugInDriverInterface.Initialize = VolMixer_Initialize;
    gAudioServerPlugInDriverInterface.CreateDevice = VolMixer_CreateDevice;
    gAudioServerPlugInDriverInterface.DestroyDevice = VolMixer_DestroyDevice;
    gAudioServerPlugInDriverInterface.AddDeviceClient = VolMixer_AddDeviceClient;
    gAudioServerPlugInDriverInterface.RemoveDeviceClient = VolMixer_RemoveDeviceClient;
    gAudioServerPlugInDriverInterface.PerformDeviceConfigurationChange = VolMixer_PerformDeviceConfigurationChange;
    gAudioServerPlugInDriverInterface.AbortDeviceConfigurationChange = VolMixer_AbortDeviceConfigurationChange;
    gAudioServerPlugInDriverInterface.HasProperty = VolMixer_HasProperty;
    gAudioServerPlugInDriverInterface.IsPropertySettable = VolMixer_IsPropertySettable;
    gAudioServerPlugInDriverInterface.GetPropertyDataSize = VolMixer_GetPropertyDataSize;
    gAudioServerPlugInDriverInterface.GetPropertyData = VolMixer_GetPropertyData;
    gAudioServerPlugInDriverInterface.SetPropertyData = VolMixer_SetPropertyData;
    gAudioServerPlugInDriverInterface.StartIO = VolMixer_StartIO;
    gAudioServerPlugInDriverInterface.StopIO = VolMixer_StopIO;
    gAudioServerPlugInDriverInterface.GetZeroTimeStamp = VolMixer_GetZeroTimeStamp;
    gAudioServerPlugInDriverInterface.WillDoIOOperation = VolMixer_WillDoIOOperation;
    gAudioServerPlugInDriverInterface.BeginIOOperation = VolMixer_BeginIOOperation;
    gAudioServerPlugInDriverInterface.DoIOOperation = VolMixer_DoIOOperation;
    gAudioServerPlugInDriverInterface.EndIOOperation = VolMixer_EndIOOperation;

    return gAudioServerPlugInDriverRef;
}
