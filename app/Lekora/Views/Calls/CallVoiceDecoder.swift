import Foundation
import AVFoundation

/// Turns the compressed voice of a call (docs/voice.md §4) back into sound: Opus packets of 20 ms, mono, each after its
/// length in 2 bytes (big-endian). One for each part of a reply, as each packet builds on the one before.
/// Whatever is damaged is left out.
final class CallVoiceDecoder {
    let format: AVAudioFormat
    private let compressed: AVAudioFormat
    private let converter: AVAudioConverter
    private let framesPerPacket: AVAudioFrameCount
    /// Samples still to leave out: Opus starts with a moment that isn't part of the sound.
    private var toSkip: Int
    /// The largest an Opus packet with one frame can be, and its first byte.
    private static let largestPacket = 1276

    init?(rate: Int, skip: Int = 0) {
        guard [8_000, 12_000, 16_000, 24_000, 48_000].contains(rate) else { return nil }
        framesPerPacket = AVAudioFrameCount(rate / 50)
        var description = AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: framesPerPacket, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let compressed = AVAudioFormat(streamDescription: &description),
              let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let converter = AVAudioConverter(from: compressed, to: format) else { return nil }
        self.compressed = compressed
        self.format = format
        self.converter = converter
        toSkip = max(skip, 0)
    }

    /// The sound of these packets; nil if there's none in them.
    func decode(_ data: Data) -> AVAudioPCMBuffer? {
        let packets = Self.packets(in: data)
        guard !packets.isEmpty, let whole = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(packets.count) * framesPerPacket),
            let out = whole.floatChannelData?[0] else { return nil }
        var filled = 0
        for packet in packets {
            // One at a time, so a damaged one takes no others with it.
            guard let sound = decode(packet: packet), let samples = sound.floatChannelData?[0] else { continue }
            // Apple's decoder already leaves out the first few of them itself.
            toSkip = max(toSkip - Int(framesPerPacket - sound.frameLength), 0)
            let skipped = min(toSkip, Int(sound.frameLength))
            toSkip -= skipped
            let count = min(Int(sound.frameLength) - skipped, Int(whole.frameCapacity) - filled)
            guard count > 0 else { continue }
            (out + filled).update(from: samples + skipped, count: count)
            filled += count
        }
        whole.frameLength = AVAudioFrameCount(filled)
        return filled > 0 ? whole : nil
    }

    private func decode(packet: Data) -> AVAudioPCMBuffer? {
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesPerPacket) else { return nil }
        let input = AVAudioCompressedBuffer(format: compressed, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: packet.count)
        input.byteLength = UInt32(packet.count)
        input.packetCount = 1
        input.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
        var given = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, status in
            // "Nothing now" rather than "the end": the next packet goes on from this one.
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return input
        }
        if status == .error {
            converter.reset()
            return nil
        }
        return out.frameLength > 0 ? out : nil
    }

    /// The packets, as far as the data goes: one that's cut short, or isn't 20 ms of mono, is left out.
    static func packets(in data: Data) -> [Data] {
        var packets: [Data] = []
        var at = data.startIndex
        while data.endIndex - at >= 2 {
            let length = Int(data[at]) << 8 | Int(data[at + 1])
            at += 2
            guard data.endIndex - at >= length else { break }
            let packet = data[at..<(at + length)]
            at += length
            if length <= largestPacket, isTwentyMilliseconds(packet) { packets.append(packet) }
        }
        return packets
    }

    /// An Opus packet's first byte says how long it is, whether it's stereo and how many frames it has.
    private static func isTwentyMilliseconds(_ packet: Data) -> Bool {
        guard packet.count > 1, let first = packet.first, first & 0b0000_0111 == 0 else { return false }
        let kind = first >> 3
        return kind < 16 ? kind % (kind < 12 ? 4 : 2) == 1 : kind % 4 == 3
    }
}
