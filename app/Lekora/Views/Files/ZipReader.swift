import Compression
import Foundation

/// The files inside a zip (a 3MF is one), read from memory. The zip is somebody else's: every offset is checked
/// against the bytes there are, and what it says about unpacked sizes is never believed, only counted while unpacking.
struct ZipReader {
    /// The most that may come out of one zip in all, and so out of one file in it.
    static let mostUnpacked = 400_000_000
    static let damaged = ModelReadError.damaged("This file is damaged, or only part of it arrived. Ask your agent to send it again.")

    private struct Entry {
        var method: Int
        var locked: Bool
        var packedSize: Int
        var header: Int
    }

    /// In the zip's own order.
    private(set) var names: [String] = []
    private let data: Data
    /// By lowercased name: names in a 3MF don't tell capitals apart.
    private var entries: [String: Entry] = [:]
    private var left: Int

    init(_ data: Data, mostUnpacked: Int = ZipReader.mostUnpacked) throws {
        self.data = data
        left = mostUnpacked
        try data.withUnsafeBytes { try readList($0) }
    }

    func contains(_ name: String) -> Bool { entries[Self.key(name)] != nil }

    /// One file, unpacked; nil when it isn't there. `most`: more than this is too big.
    mutating func file(_ name: String, most: Int = .max) throws -> Data? {
        guard let entry = entries[Self.key(name)] else { return nil }
        guard !entry.locked else {
            throw ModelReadError.damaged("This file is locked with a password. Ask your agent for a copy without one.")
        }
        let most = min(most, left)
        let out = try data.withUnsafeBytes { raw -> Data in
            // The list at the end gives the sizes; the name in front of the file itself can be longer or shorter there.
            guard entry.header <= raw.count - 30, LittleEndian.u32(raw, entry.header) == 0x0403_4b50 else { throw Self.damaged }
            let start = entry.header + 30 + LittleEndian.u16(raw, entry.header + 26) + LittleEndian.u16(raw, entry.header + 28)
            guard start <= raw.count, entry.packedSize <= raw.count - start else { throw Self.damaged }
            let packed = UnsafeRawBufferPointer(rebasing: raw[start..<start + entry.packedSize])
            switch entry.method {
            case 0:
                guard packed.count <= most else { throw ModelReadError.tooBig }
                return Data(packed)
            case 8: return try Self.inflate(packed, most: most)
            default: throw ModelReadError.damaged("This file is packed in a way Lekora can't open.")
            }
        }
        left -= out.count
        return out
    }

    private static func key(_ name: String) -> String {
        (name.hasPrefix("/") ? String(name.dropFirst()) : name).lowercased()
    }

    /// The list of files at the end of the zip.
    private mutating func readList(_ raw: UnsafeRawBufferPointer) throws {
        var end = raw.count - 22
        let first = max(0, end - 0xFFFF)
        while end >= first, LittleEndian.u32(raw, end) != 0x0605_4b50 { end -= 1 }
        guard end >= first else { throw Self.damaged }
        var count = LittleEndian.u16(raw, end + 10)
        var at = LittleEndian.u32(raw, end + 16)
        // The 64-bit form: some 3MF programs write it for small files too.
        if count == 0xFFFF || at == 0xFFFF_FFFF, end >= 20, LittleEndian.u32(raw, end - 20) == 0x0706_4b50 {
            let wide = LittleEndian.u64(raw, end - 12)
            guard wide <= raw.count - 56, LittleEndian.u32(raw, wide) == 0x0606_4b50 else { throw Self.damaged }
            count = LittleEndian.u64(raw, wide + 32)
            at = LittleEndian.u64(raw, wide + 48)
        }
        while names.count < count {
            guard at <= raw.count - 46, LittleEndian.u32(raw, at) == 0x0201_4b50 else { throw Self.damaged }
            let nameSize = LittleEndian.u16(raw, at + 28), extraSize = LittleEndian.u16(raw, at + 30)
            let next = at + 46 + nameSize + extraSize + LittleEndian.u16(raw, at + 32)
            guard next <= raw.count else { throw Self.damaged }
            var entry = Entry(method: LittleEndian.u16(raw, at + 10), locked: LittleEndian.u16(raw, at + 8) & 1 == 1,
                              packedSize: LittleEndian.u32(raw, at + 20), header: LittleEndian.u32(raw, at + 42))
            if entry.packedSize == 0xFFFF_FFFF || entry.header == 0xFFFF_FFFF {
                Self.widen(&entry, unpackedSize: LittleEndian.u32(raw, at + 24), raw, from: at + 46 + nameSize, size: extraSize)
            }
            let name = String(decoding: raw[at + 46..<at + 46 + nameSize], as: UTF8.self)
            names.append(name)
            entries[Self.key(name)] = entry
            at = next
        }
    }

    /// The 64-bit numbers of an entry: only those that didn't fit, in a fixed order.
    private static func widen(_ entry: inout Entry, unpackedSize: Int, _ raw: UnsafeRawBufferPointer, from: Int, size: Int) {
        var at = from
        while at + 4 <= from + size {
            let kind = LittleEndian.u16(raw, at), end = at + 4 + LittleEndian.u16(raw, at + 2)
            guard end <= from + size else { return }
            if kind == 1 {
                var field = at + 4
                if unpackedSize == 0xFFFF_FFFF { field += 8 }
                if entry.packedSize == 0xFFFF_FFFF, field + 8 <= end { entry.packedSize = LittleEndian.u64(raw, field); field += 8 }
                if entry.header == 0xFFFF_FFFF, field + 8 <= end { entry.header = LittleEndian.u64(raw, field) }
                return
            }
            at = end
        }
    }

    private static func inflate(_ packed: UnsafeRawBufferPointer, most: Int) throws -> Data {
        guard let source = packed.bindMemory(to: UInt8.self).baseAddress, !packed.isEmpty else { throw damaged }
        let size = 1 << 20
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        var stream = compression_stream(dst_ptr: buffer, dst_size: size, src_ptr: source, src_size: packed.count, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { throw damaged }
        defer { compression_stream_destroy(&stream) }
        stream.src_ptr = source
        stream.src_size = packed.count
        var out = Data()
        while true {
            stream.dst_ptr = buffer
            stream.dst_size = size
            let before = stream.src_size
            let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            let made = size - stream.dst_size
            guard status != COMPRESSION_STATUS_ERROR else { throw damaged }
            guard made <= most - out.count else { throw ModelReadError.tooBig }
            out.append(buffer, count: made)
            if status == COMPRESSION_STATUS_END { return out }
            // Cut off in the middle: it wants more and there is no more.
            guard made > 0 || stream.src_size < before else { throw damaged }
        }
    }
}

/// Numbers as files keep them. The caller has checked that the bytes are there.
enum LittleEndian {
    static func u16(_ raw: UnsafeRawBufferPointer, _ at: Int) -> Int {
        Int(raw[at]) | Int(raw[at + 1]) << 8
    }

    static func u32(_ raw: UnsafeRawBufferPointer, _ at: Int) -> Int {
        u16(raw, at) | u16(raw, at + 2) << 16
    }

    /// Never negative: what doesn't fit is the largest number there is, and fails the check against the size.
    static func u64(_ raw: UnsafeRawBufferPointer, _ at: Int) -> Int {
        let high = u32(raw, at + 4)
        return high > 0x7FFF_FFFF ? .max : u32(raw, at) | high << 32
    }
}
