import Compression
import Foundation

/// Minimal, zero-dependency, bomb-safe ZIP archive reader for `.docx`, `.xlsx`, `.pptx`, and `.epub` files.
/// Parses the End of Central Directory + Central Directory directly and decompresses only requested entries
/// using Apple's native `Compression` framework (raw DEFLATE / stored), enforcing strict per-entry and total limits.
public enum SafeZipArchive {
    public struct EntryInfo: Sendable {
        public let name: String
        public let compressionMethod: UInt16
        public let compressedSize: Int
        public let uncompressedSize: Int
        public let localHeaderOffset: Int
    }

    public static let maxEntryUncompressedBytes = 12 * 1024 * 1024 // 12 MB per XML/HTML entry
    public static let maxTotalExtractedBytes = 25 * 1024 * 1024    // 25 MB total per archive

    public static func listEntries(in data: Data) -> [EntryInfo]? {
        let bytes = Array(data)
        guard bytes.count >= 22, bytes[0] == 0x50, bytes[1] == 0x4B else { return nil }

        func u16(_ off: Int) -> UInt16 {
            UInt16(bytes[off]) | (UInt16(bytes[off + 1]) << 8)
        }
        func u32(_ off: Int) -> UInt32 {
            UInt32(bytes[off])
                | (UInt32(bytes[off + 1]) << 8)
                | (UInt32(bytes[off + 2]) << 16)
                | (UInt32(bytes[off + 3]) << 24)
        }

        let searchStart = max(0, bytes.count - 65_557)
        var eocdOffset: Int?
        var pos = bytes.count - 22
        while pos >= searchStart {
            if bytes[pos] == 0x50 && bytes[pos + 1] == 0x4B && bytes[pos + 2] == 0x05 && bytes[pos + 3] == 0x06 {
                eocdOffset = pos
                break
            }
            pos -= 1
        }
        guard let eocd = eocdOffset else { return nil }

        let cdSize = Int(u32(eocd + 12))
        let cdOffset = Int(u32(eocd + 16))
        guard cdOffset >= 0, cdSize > 0, cdOffset + cdSize <= bytes.count else { return nil }

        var entries: [EntryInfo] = []
        var cursor = cdOffset
        let cdEnd = cdOffset + cdSize
        var totalUncomp: Int64 = 0

        while cursor + 46 <= cdEnd {
            guard bytes[cursor] == 0x50, bytes[cursor + 1] == 0x4B,
                  bytes[cursor + 2] == 0x01, bytes[cursor + 3] == 0x02 else { return nil }
            let method = u16(cursor + 10)
            let compSize = Int(u32(cursor + 20))
            let uncompSize = Int(u32(cursor + 24))
            let nameLen = Int(u16(cursor + 28))
            let extraLen = Int(u16(cursor + 30))
            let commentLen = Int(u16(cursor + 32))
            let localOffset = Int(u32(cursor + 42))

            let nameStart = cursor + 46
            let nextCursor = nameStart + nameLen + extraLen + commentLen
            guard nextCursor <= cdEnd else { return nil }

            let nameData = Data(bytes[nameStart..<(nameStart + nameLen)])
            let name = String(data: nameData, encoding: .utf8) ?? String(data: nameData, encoding: .isoLatin1) ?? ""
            totalUncomp += Int64(uncompSize)
            if totalUncomp > Int64(maxTotalExtractedBytes) || entries.count > 2_000 {
                return nil
            }
            entries.append(EntryInfo(
                name: name,
                compressionMethod: method,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                localHeaderOffset: localOffset
            ))
            cursor = nextCursor
        }
        return entries
    }

    public static func extractEntry(_ entry: EntryInfo, from data: Data) -> Data? {
        guard entry.uncompressedSize >= 0, entry.uncompressedSize <= maxEntryUncompressedBytes else { return nil }
        guard entry.compressedSize >= 0, entry.localHeaderOffset >= 0, entry.localHeaderOffset + 30 <= data.count else { return nil }

        let base = entry.localHeaderOffset
        let sig0 = data[base]
        let sig1 = data[base + 1]
        let sig2 = data[base + 2]
        let sig3 = data[base + 3]
        guard sig0 == 0x50, sig1 == 0x4B, sig2 == 0x03, sig3 == 0x04 else { return nil }

        let nameLen = Int(data[base + 26]) | (Int(data[base + 27]) << 8)
        let extraLen = Int(data[base + 28]) | (Int(data[base + 29]) << 8)
        let payloadStart = base + 30 + nameLen + extraLen
        let payloadEnd = payloadStart + entry.compressedSize
        guard payloadStart >= 0, payloadEnd <= data.count else { return nil }

        let slice = data.subdata(in: payloadStart..<payloadEnd)
        if entry.compressionMethod == 0 {
            return slice.count <= maxEntryUncompressedBytes ? slice : nil
        }
        guard entry.compressionMethod == 8 else { return nil } // Standard DEFLATE
        return inflateRawDeflate(slice, maxOutputBytes: min(maxEntryUncompressedBytes, max(entry.uncompressedSize + 4096, 65_536)))
    }

    public static func extractFile(named path: String, from data: Data, entries: [EntryInfo]? = nil) -> Data? {
        guard let all = entries ?? listEntries(in: data) else { return nil }
        let normalizedTarget = path.hasPrefix("/") ? String(path.dropFirst()) : path
        guard let entry = all.first(where: { $0.name == normalizedTarget || $0.name.caseInsensitiveCompare(normalizedTarget) == .orderedSame }) else {
            return nil
        }
        return extractEntry(entry, from: data)
    }

    private static func inflateRawDeflate(_ compressed: Data, maxOutputBytes: Int) -> Data? {
        guard !compressed.isEmpty else { return Data() }
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>.allocate(capacity: 1),
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        stream.dst_ptr.deallocate()

        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 32_768
        let dstBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuf.deallocate() }

        var output = Data()
        output.reserveCapacity(min(maxOutputBytes, max(1024, compressed.count * 4)))

        return compressed.withUnsafeBytes { srcRaw -> Data? in
            guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            stream.src_ptr = srcBase
            stream.src_size = compressed.count

            while true {
                stream.dst_ptr = dstBuf
                stream.dst_size = chunkSize
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    if output.count + produced > maxOutputBytes { return nil }
                    output.append(dstBuf, count: produced)
                }
                if status == COMPRESSION_STATUS_END {
                    return output
                }
                if status == COMPRESSION_STATUS_ERROR {
                    return nil
                }
                if produced == 0 && stream.src_size == 0 {
                    return output
                }
            }
        }
    }
}
