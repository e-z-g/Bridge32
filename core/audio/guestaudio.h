// The guest's audio structures, read and written field by field, so a big-endian (PowerPC) guest's values reach the
// host in its byte order and come back in the guest's. For a little-endian guest every function here copies
// bytes as they are: the layouts match.
//
// Sample data is never converted: a PowerPC program names its own byte order in its stream format
// (kAudioFormatFlagsNativeEndian is kAudioFormatFlagIsBigEndian there), and the host's converters read it so.
#pragma once

#include "core/GuestClock.h"
#include "core/mem/GuestMemory.h"

#include <AudioToolbox/AudioToolbox.h>

#include <cstdint>
#include <cstring>
#include <vector>

namespace b32::audio {

#if defined(B32_GUEST_BIG_ENDIAN)
constexpr bool kGuestSwaps = true;
#else
constexpr bool kGuestSwaps = false;
#endif

// How a block of property data is laid out, for reversing its values' bytes.
enum class Layout {
    Words,            // 32-bit values (UInt32, Float32, flags, channel layouts, callback structs)
    Float64s,         // 64-bit floats (a sample rate, a latency, a tail time)
    StreamFormats,    // AudioStreamBasicDescriptions: a Float64 and eight 32-bit values, 40 bytes each
    FormatListItems,  // AudioFormatListItems: an AudioStreamBasicDescription and a 32-bit tag, 44 bytes each
    Int64ThenWords,   // a 64-bit value, then 32-bit ones (AudioFilePacketTableInfo)
    Bytes,            // nothing to reverse
};

inline void reverse(uint8_t *p, size_t n) {
    for (size_t i = 0; i < n / 2; i++) std::swap(p[i], p[n - 1 - i]);
}

// Reverses the bytes of each value in place, by layout; the same call goes either way.
inline void toggleOrder(uint8_t *data, size_t size, Layout layout) {
    if (!kGuestSwaps || !data) return;
    switch (layout) {
    case Layout::Bytes:
        return;
    case Layout::Words:
        for (size_t at = 0; at + 4 <= size; at += 4) reverse(data + at, 4);
        return;
    case Layout::Float64s:
        for (size_t at = 0; at + 8 <= size; at += 8) reverse(data + at, 8);
        return;
    case Layout::Int64ThenWords:
        if (size >= 8) reverse(data, 8);
        for (size_t at = 8; at + 4 <= size; at += 4) reverse(data + at, 4);
        return;
    case Layout::StreamFormats:
    case Layout::FormatListItems: {
        size_t stride = layout == Layout::StreamFormats ? 40 : 44;
        for (size_t at = 0; at + 40 <= size; at += stride) {
            reverse(data + at, 8);
            for (size_t word = at + 8; word < at + stride && word + 4 <= size; word += 4) reverse(data + word, 4);
        }
        return;
    }
    }
}

// The layout of an AudioUnit property's data.
inline Layout unitPropertyLayout(AudioUnitPropertyID property) {
    switch (property) {
    case kAudioUnitProperty_StreamFormat:
        return Layout::StreamFormats;
    case kAudioUnitProperty_SampleRate:
    case kAudioUnitProperty_Latency:
    case kAudioUnitProperty_TailTime:
    case kAudioUnitProperty_CPULoad:
    case kAudioUnitProperty_PresentationLatency:
        return Layout::Float64s;
    default:
        return Layout::Words;
    }
}

// The layout of an AudioFormat property's specifier and data.
inline Layout formatSpecifierLayout(AudioFormatPropertyID property, uint32_t size) {
    switch (property) {
    case kAudioFormatProperty_FormatInfo:
    case kAudioFormatProperty_FormatList:
    case kAudioFormatProperty_FirstPlayableFormatFromList:
        return Layout::Bytes;  // a magic cookie, or a list of items read below
    default:
        return size % 40 == 0 && size ? Layout::StreamFormats : Layout::Words;
    }
}
inline Layout formatDataLayout(AudioFormatPropertyID property) {
    switch (property) {
    case kAudioFormatProperty_FormatInfo:
        return Layout::StreamFormats;
    case kAudioFormatProperty_FormatList:
        return Layout::FormatListItems;
    default:
        return Layout::Words;
    }
}

// The layout of an AudioQueue property's data.
inline Layout queuePropertyLayout(AudioQueuePropertyID property) {
    switch (property) {
    case kAudioQueueProperty_StreamDescription:
        return Layout::StreamFormats;
    case kAudioQueueProperty_MagicCookie:
        return Layout::Bytes;
    default:
        return Layout::Words;  // UInt32s, Float32s, a channel layout
    }
}

// The layout of an AudioFile property's data.
inline Layout filePropertyLayout(AudioFilePropertyID property) {
    switch (property) {
    case kAudioFilePropertyDataFormat:
        return Layout::StreamFormats;
    case kAudioFilePropertyFormatList:
        return Layout::FormatListItems;
    case kAudioFilePropertyMagicCookieData:
    case kAudioFilePropertyID3Tag:
        return Layout::Bytes;
    case kAudioFilePropertyAudioDataByteCount:
    case kAudioFilePropertyAudioDataPacketCount:
    case kAudioFilePropertyDataOffset:
    case kAudioFilePropertyEstimatedDuration:
        return Layout::Float64s;  // SInt64s and Float64s alike: eight bytes reversed
    case kAudioFilePropertyPacketTableInfo:
        return Layout::Int64ThenWords;
    default:
        return Layout::Words;
    }
}

// The layout of an ExtAudioFile property's data.
inline Layout extFilePropertyLayout(ExtAudioFilePropertyID property) {
    switch (property) {
    case kExtAudioFileProperty_FileDataFormat:
    case kExtAudioFileProperty_ClientDataFormat:
        return Layout::StreamFormats;
    case kExtAudioFileProperty_FileLengthFrames:
        return Layout::Float64s;  // an SInt64
    default:
        return Layout::Words;
    }
}

// The layout of an AudioConverter property's data.
inline Layout converterPropertyLayout(AudioConverterPropertyID property) {
    switch (property) {
    case kAudioConverterCurrentInputStreamDescription:
    case kAudioConverterCurrentOutputStreamDescription:
        return Layout::StreamFormats;
    case kAudioConverterDecompressionMagicCookie:
    case kAudioConverterCompressionMagicCookie:
        return Layout::Bytes;
    default:
        return Layout::Words;
    }
}

// A copy of guest bytes in the host's order, and back.
inline std::vector<uint8_t> copyIn(GuestMemory &mem, GuestAddr addr, uint32_t size, Layout layout) {
    std::vector<uint8_t> bytes(size);
    if (addr && size) std::memcpy(bytes.data(), mem.ptr<uint8_t>(addr), size);
    toggleOrder(bytes.data(), size, layout);
    return bytes;
}
inline void copyOut(GuestMemory &mem, GuestAddr addr, std::vector<uint8_t> bytes, uint32_t size, Layout layout) {
    if (!addr || !size) return;
    toggleOrder(bytes.data(), size, layout);
    mem.copyIn(addr, bytes.data(), size);
}

// AudioStreamPacketDescriptions: { SInt64 mStartOffset, UInt32 mVariableFramesInPacket, UInt32 mDataByteSize },
// 16 bytes each.
inline std::vector<AudioStreamPacketDescription> readPacketDescriptions(GuestMemory &mem, GuestAddr addr, uint32_t count) {
    std::vector<AudioStreamPacketDescription> out(count);
    for (uint32_t i = 0; i < count; i++)
        out[i] = {mem.read<int64_t>(addr + i * 16), mem.read<uint32_t>(addr + i * 16 + 8), mem.read<uint32_t>(addr + i * 16 + 12)};
    return out;
}
inline void writePacketDescriptions(GuestMemory &mem, GuestAddr addr, const AudioStreamPacketDescription *d, uint32_t count) {
    for (uint32_t i = 0; i < count; i++) {
        mem.write<int64_t>(addr + i * 16, d[i].mStartOffset);
        mem.write<uint32_t>(addr + i * 16 + 8, d[i].mVariableFramesInPacket);
        mem.write<uint32_t>(addr + i * 16 + 12, d[i].mDataByteSize);
    }
}

// AudioComponentDescription (and the Component Manager's ComponentDescription): five 32-bit values.
inline AudioComponentDescription readDescription(GuestMemory &mem, GuestAddr addr) {
    return {mem.read<uint32_t>(addr), mem.read<uint32_t>(addr + 4), mem.read<uint32_t>(addr + 8),
            mem.read<uint32_t>(addr + 12), mem.read<uint32_t>(addr + 16)};
}
inline void writeDescription(GuestMemory &mem, GuestAddr addr, const AudioComponentDescription &d) {
    mem.write<uint32_t>(addr, d.componentType);
    mem.write<uint32_t>(addr + 4, d.componentSubType);
    mem.write<uint32_t>(addr + 8, d.componentManufacturer);
    mem.write<uint32_t>(addr + 12, d.componentFlags);
    mem.write<uint32_t>(addr + 16, d.componentFlagsMask);
}

// AudioStreamBasicDescription: 40 bytes.
inline AudioStreamBasicDescription readStreamFormat(GuestMemory &mem, GuestAddr addr) {
    AudioStreamBasicDescription f = {};
    f.mSampleRate = mem.read<double>(addr);
    f.mFormatID = mem.read<uint32_t>(addr + 8);
    f.mFormatFlags = mem.read<uint32_t>(addr + 12);
    f.mBytesPerPacket = mem.read<uint32_t>(addr + 16);
    f.mFramesPerPacket = mem.read<uint32_t>(addr + 20);
    f.mBytesPerFrame = mem.read<uint32_t>(addr + 24);
    f.mChannelsPerFrame = mem.read<uint32_t>(addr + 28);
    f.mBitsPerChannel = mem.read<uint32_t>(addr + 32);
    f.mReserved = mem.read<uint32_t>(addr + 36);
    return f;
}
inline void writeStreamFormat(GuestMemory &mem, GuestAddr addr, const AudioStreamBasicDescription &f) {
    mem.write<double>(addr, f.mSampleRate);
    mem.write<uint32_t>(addr + 8, f.mFormatID);
    mem.write<uint32_t>(addr + 12, f.mFormatFlags);
    mem.write<uint32_t>(addr + 16, f.mBytesPerPacket);
    mem.write<uint32_t>(addr + 20, f.mFramesPerPacket);
    mem.write<uint32_t>(addr + 24, f.mBytesPerFrame);
    mem.write<uint32_t>(addr + 28, f.mChannelsPerFrame);
    mem.write<uint32_t>(addr + 32, f.mBitsPerChannel);
    mem.write<uint32_t>(addr + 36, f.mReserved);
}

// AudioTimeStamp: 64 bytes, laid out alike in both ABIs.
inline void writeTimeStamp(GuestMemory &mem, GuestAddr addr, const AudioTimeStamp &t) {
    mem.write<double>(addr, t.mSampleTime);
    mem.write<uint64_t>(addr + 8, b32::guestTime(t.mHostTime));
    mem.write<double>(addr + 16, t.mRateScalar);
    mem.write<uint64_t>(addr + 24, t.mWordClockTime);
    mem.write<int16_t>(addr + 32, t.mSMPTETime.mSubframes);
    mem.write<int16_t>(addr + 34, t.mSMPTETime.mSubframeDivisor);
    mem.write<uint32_t>(addr + 36, t.mSMPTETime.mCounter);
    mem.write<uint32_t>(addr + 40, t.mSMPTETime.mType);
    mem.write<uint32_t>(addr + 44, t.mSMPTETime.mFlags);
    mem.write<int16_t>(addr + 48, t.mSMPTETime.mHours);
    mem.write<int16_t>(addr + 50, t.mSMPTETime.mMinutes);
    mem.write<int16_t>(addr + 52, t.mSMPTETime.mSeconds);
    mem.write<int16_t>(addr + 54, t.mSMPTETime.mFrames);
    mem.write<uint32_t>(addr + 56, t.mFlags);
    mem.write<uint32_t>(addr + 60, t.mReserved);
}
inline AudioTimeStamp readTimeStamp(GuestMemory &mem, GuestAddr addr) {
    AudioTimeStamp t = {};
    t.mSampleTime = mem.read<double>(addr);
    t.mHostTime = b32::hostTime(mem.read<uint64_t>(addr + 8));
    t.mRateScalar = mem.read<double>(addr + 16);
    t.mWordClockTime = mem.read<uint64_t>(addr + 24);
    t.mSMPTETime.mSubframes = mem.read<int16_t>(addr + 32);
    t.mSMPTETime.mSubframeDivisor = mem.read<int16_t>(addr + 34);
    t.mSMPTETime.mCounter = mem.read<uint32_t>(addr + 36);
    t.mSMPTETime.mType = SMPTETimeType(mem.read<uint32_t>(addr + 40));
    t.mSMPTETime.mFlags = SMPTETimeFlags(mem.read<uint32_t>(addr + 44));
    t.mSMPTETime.mHours = mem.read<int16_t>(addr + 48);
    t.mSMPTETime.mMinutes = mem.read<int16_t>(addr + 50);
    t.mSMPTETime.mSeconds = mem.read<int16_t>(addr + 52);
    t.mSMPTETime.mFrames = mem.read<int16_t>(addr + 54);
    t.mFlags = mem.read<uint32_t>(addr + 56);
    t.mReserved = mem.read<uint32_t>(addr + 60);
    return t;
}

}  // namespace b32::audio
