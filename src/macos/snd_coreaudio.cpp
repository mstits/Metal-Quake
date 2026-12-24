extern "C" {
    #define __QBOOLEAN_DEFINED__
    typedef int qboolean;
    #define true 1
    #define false 0
    #include "quakedef.h"
    #include "sound.h"
    #undef true
    #undef false
}

#include <AudioUnit/AudioUnit.h>
#include <AudioToolbox/AudioToolbox.h>
#include <Accelerate/Accelerate.h>
#include <atomic>
#include <algorithm>
#include "snd_coreaudio.hpp"
#include "circlebuffer.hpp"

static AudioUnit outputUnit;
static bool outputStarted;
static int lastPainted;

// ---------------------------------------------------------------------------
// Thread-safe Circular Buffer Bridge
//
// CircleBuffer now lives in circlebuffer.hpp so tests/test_ringbuffer.cpp can
// exercise the lock-free hand-off without linking Core Audio.
// ---------------------------------------------------------------------------
static CircleBuffer g_audioBuffer;
static std::atomic<uint64_t> audibleFrames{0}, silentUnderruns{0};

extern "C" void MQ_AudioStats(void) {
    Sys_Printf("CoreAudio: %d Hz, %llu frames consumed, %llu nonzero, %llu missing\n",
               sn.speed, g_audioBuffer.GetFramesConsumed(), audibleFrames.load(), silentUnderruns.load());
}

// ---------------------------------------------------------------------------
// Core Audio Pull Callback
// ---------------------------------------------------------------------------
static OSStatus CoreAudio_Callback(void *inRefCon,
                                   AudioUnitRenderActionFlags *ioActionFlags,
                                   const AudioTimeStamp *inTimeStamp,
                                   uint32_t inBusNumber,
                                   uint32_t inNumberFrames,
                                   AudioBufferList *ioData) {
    if (!snd_initialized) return noErr;

    float *left  = (float *)ioData->mBuffers[0].mData;
    float *right = (float *)ioData->mBuffers[1].mData;

    uint32_t read = g_audioBuffer.Read(left, right, inNumberFrames);
    
    uint32_t audible = 0;
    for (uint32_t i = 0; i < read; ++i)
        audible += left[i] != 0 || right[i] != 0;
    audibleFrames.fetch_add(audible, std::memory_order_relaxed);
    if (read < inNumberFrames) {
        silentUnderruns.fetch_add(inNumberFrames - read, std::memory_order_relaxed);
        for (uint32_t i = read; i < inNumberFrames; i++) {
            left[i] = 0.0f;
            right[i] = 0.0f;
        }
    }

    return noErr;
}

// ---------------------------------------------------------------------------
// Quake Driver Implementation
// ---------------------------------------------------------------------------
extern "C" qboolean SNDDMA_Init(void) {
    Con_Printf("SNDDMA_Init: Initializing Core Audio (Fixed Frame Logic)...\n");

    shm = &sn;

    // Prefer the default output device's native sample rate so the
    // OS doesn't have to resample on every callback. Falls back to
    // 44100 if the query fails (unlikely on modern macOS but cheap).
    Float64 nativeRate = 44100.0;
    {
        AudioObjectPropertyAddress defOutAddr = {
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioDeviceID devId = 0;
        UInt32 size = sizeof(devId);
        if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &defOutAddr, 0, nullptr, &size, &devId) == noErr && devId != 0) {
            AudioObjectPropertyAddress rateAddr = {
                kAudioDevicePropertyNominalSampleRate,
                kAudioObjectPropertyScopeOutput,
                kAudioObjectPropertyElementMain
            };
            Float64 rate = 0.0;
            size = sizeof(rate);
            if (AudioObjectGetPropertyData(devId, &rateAddr, 0, nullptr, &size, &rate) == noErr && rate > 0.0) {
                nativeRate = rate;
            }
        }
    }
    // Let Core Audio convert high-rate interfaces instead of expanding
    // every cached Quake effect to 96/192 kHz.
    sn.speed      = (int)std::min(nativeRate, 48000.0);
    lastPainted = 0;
    outputStarted = false;
    audibleFrames.store(0);
    silentUnderruns.store(0);
    sn.channels   = 2;
    sn.samplebits = 16;
    
    // DMA buffer size (mono samples)
    sn.samples    = 16384; 
    sn.submission_chunk = 1;
    sn.buffer     = (unsigned char *)malloc(sn.samples * (sn.samplebits / 8));
    memset(sn.buffer, 0, sn.samples * (sn.samplebits / 8));
    
    // Internal buffer size (frames)
    g_audioBuffer.Init(16384);

    AudioComponentDescription desc;
    desc.componentType         = kAudioUnitType_Output;
    desc.componentSubType      = kAudioUnitSubType_DefaultOutput;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;
    desc.componentFlags        = 0;
    desc.componentFlagsMask    = 0;

    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp || AudioComponentInstanceNew(comp, &outputUnit) != noErr) {
        SNDDMA_Shutdown();
        Con_Printf("SNDDMA_Init: Failed to create AudioUnit.\n");
        return 0;
    }

    AudioStreamBasicDescription format;
    memset(&format, 0, sizeof(format));
    format.mSampleRate       = (Float64)sn.speed;
    format.mFormatID         = kAudioFormatLinearPCM;
    format.mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsPacked;
    format.mFramesPerPacket  = 1;
    format.mChannelsPerFrame = 2;
    format.mBitsPerChannel   = 32;
    format.mBytesPerPacket   = 4;
    format.mBytesPerFrame    = 4;

    OSStatus status = AudioUnitSetProperty(outputUnit, kAudioUnitProperty_StreamFormat,
                         kAudioUnitScope_Input, 0, &format, sizeof(format));

    AURenderCallbackStruct callback;
    callback.inputProc       = CoreAudio_Callback;
    callback.inputProcRefCon = NULL;
    if (!status) status = AudioUnitSetProperty(outputUnit, kAudioUnitProperty_SetRenderCallback,
                         kAudioUnitScope_Input, 0, &callback, sizeof(callback));

    if (!status) status = AudioUnitInitialize(outputUnit);
    if (status) {
        Con_Printf("Core Audio setup failed (%d)\n", (int)status);
        SNDDMA_Shutdown();
        return 0;
    }
    // Start only after the first mix, so loading does not drain an empty queue.
    return 1;
}

extern "C" int SNDDMA_GetDMAPos(void) {
    // Quake's mixer expects GetDMAPos() to return the play cursor inside
    // *its own* DMA buffer (sn.buffer, sn.samples mono samples). The proxy
    // ring buffer we own is a separate allocation of a different size, so
    // head/tail inside that ring are not a valid position in sn.buffer.
    //
    // Instead, track monotonic frames consumed by Core Audio and project
    // back into sn.samples as mono samples: played_frames * channels mod
    // sn.samples. That matches what the original DMA driver reported.
    uint64_t consumed = g_audioBuffer.GetFramesConsumed();
    return (int)((consumed * 2) % (uint64_t)sn.samples);
}

extern "C" void SNDDMA_Shutdown(void) {
    if (outputUnit) {
        AudioOutputUnitStop(outputUnit);
        AudioUnitUninitialize(outputUnit);
        AudioComponentInstanceDispose(outputUnit);
        outputUnit = NULL;
    }
    if (sn.buffer) {
        free(sn.buffer);
        sn.buffer = NULL;
    }
}

extern "C" void SNDDMA_Submit(void) {
    extern int paintedtime;
    if (paintedtime == lastPainted || !outputUnit) return;
    g_audioBuffer.SubmitDMA((const int16_t *)sn.buffer, sn.samples / 2, lastPainted, paintedtime);
    lastPainted = paintedtime;
    if (!outputStarted) {
        OSStatus status = AudioOutputUnitStart(outputUnit);
        if (status) {
            Con_Printf("Core Audio start failed (%d)\n", (int)status);
            S_Shutdown();
            return;
        }
        outputStarted = true;
    }
}
