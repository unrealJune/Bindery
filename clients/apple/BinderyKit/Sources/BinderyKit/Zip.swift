import Compression
import Foundation

/// Just enough ZIP to read an EPUB: the central directory, stored and deflated entries.
/// Foundation has no ZIP reader, and one file is cheaper to own than a dependency is.
///
/// The archive is memory-mapped. Replacing a book is a rename, so a reader with the old
/// file open keeps reading the old file.
public struct ZipArchive: Sendable {
    public struct Entry: Sendable {
        public let name: String
        public let size: Int
        let compressedSize: Int
        let method: UInt16
        let headerOffset: Int
        public var isDirectory: Bool { name.hasSuffix("/") }
    }

    public enum ZipError: Error { case notAZip, unsupported, corrupt }

    private let data: Data
    public let entries: [Entry]
    private let byName: [String: Int]
    private let byFoldedName: [String: Int]

    public init(url: URL) throws {
        try self.init(data: try Data(contentsOf: url, options: .mappedIfSafe))
    }

    public init(data: Data) throws {
        self.data = data
        let count = data.count
        guard count >= 22 else { throw ZipError.notAZip }

        // The end-of-central-directory record is last, behind a comment of at most 64K.
        var eocd = -1
        var at = count - 22
        let floor = max(0, count - 22 - 0xFFFF)
        while at >= floor {
            if data.u32(at) == 0x0605_4b50 { eocd = at; break }
            at -= 1
        }
        guard eocd >= 0 else { throw ZipError.notAZip }

        let total = Int(data.u16(eocd + 10))
        let directory = Int(data.u32(eocd + 16))
        guard total != 0xFFFF, directory != 0xFFFF_FFFF else { throw ZipError.unsupported } // zip64

        var entries = [Entry]()
        entries.reserveCapacity(total)
        var offset = directory

        for _ in 0..<total {
            guard offset + 46 <= count, data.u32(offset) == 0x0201_4b50 else { throw ZipError.corrupt }
            let flags = data.u16(offset + 8)
            let method = data.u16(offset + 10)
            let compressed = Int(data.u32(offset + 20))
            let size = Int(data.u32(offset + 24))
            let nameLength = Int(data.u16(offset + 28))
            let extraLength = Int(data.u16(offset + 30))
            let commentLength = Int(data.u16(offset + 32))
            let header = Int(data.u32(offset + 42))
            guard offset + 46 + nameLength <= count else { throw ZipError.corrupt }

            let raw = data.subdata(in: (data.startIndex + offset + 46)..<(data.startIndex + offset + 46 + nameLength))
            let name = (flags & 0x800 != 0 ? String(data: raw, encoding: .utf8) : nil)
                ?? String(data: raw, encoding: .utf8)
                ?? String(decoding: raw, as: Unicode.ASCII.self)

            entries.append(Entry(name: name, size: size, compressedSize: compressed, method: method, headerOffset: header))
            offset += 46 + nameLength + extraLength + commentLength
        }

        self.entries = entries
        var byName = [String: Int]()
        var folded = [String: Int]()
        for (index, entry) in entries.enumerated() {
            byName[entry.name] = byName[entry.name] ?? index
            folded[entry.name.lowercased()] = folded[entry.name.lowercased()] ?? index
        }
        self.byName = byName
        self.byFoldedName = folded
    }

    /// Exact match first; then case-folded, because books are made on case-blind file systems.
    public func entry(_ name: String) -> Entry? {
        (byName[name] ?? byFoldedName[name.lowercased()]).map { entries[$0] }
    }

    public func contents(of entry: Entry) throws -> Data {
        let header = entry.headerOffset
        guard header + 30 <= data.count, data.u32(header) == 0x0403_4b50 else { throw ZipError.corrupt }
        let start = header + 30 + Int(data.u16(header + 26)) + Int(data.u16(header + 28))
        guard start + entry.compressedSize <= data.count else { throw ZipError.corrupt }
        let body = data.subdata(in: (data.startIndex + start)..<(data.startIndex + start + entry.compressedSize))

        switch entry.method {
        case 0:
            return body
        case 8:
            guard entry.size > 0 else { return Data() }
            var out = Data(count: entry.size)
            let written = out.withUnsafeMutableBytes { destination in
                body.withUnsafeBytes { source in
                    compression_decode_buffer(
                        destination.bindMemory(to: UInt8.self).baseAddress!, entry.size,
                        source.bindMemory(to: UInt8.self).baseAddress!, body.count,
                        nil, COMPRESSION_ZLIB
                    )
                }
            }
            guard written == entry.size else { throw ZipError.corrupt }
            return out
        default:
            throw ZipError.unsupported
        }
    }
}

private extension Data {
    func u16(_ offset: Int) -> UInt16 {
        let i = startIndex + offset
        return UInt16(self[i]) | UInt16(self[i + 1]) << 8
    }

    func u32(_ offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
}
