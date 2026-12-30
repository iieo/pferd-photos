import Compression
import Foundation
import zlib

/// Reads ZIP archives. They come from somebody else, so every number in them is checked before it is used
/// and no path in them ever decides where something is written.
nonisolated final class ZipFile: Sendable {
    struct Entry: Sendable, Equatable {
        let path: String
        let size: UInt64
        let packed: UInt64
        let crc: UInt32
        fileprivate let isPacked: Bool
        fileprivate let offset: UInt64
    }

    enum Failure: Error, Equatable {
        case notZip, damaged, tooLarge
        /// In several parts.
        case unsupported
    }

    static let maximumEntries = 300_000
    private static let maximumDirectory: UInt64 = 256 << 20
    private static let maximumPath = 1024
    private static let step = 1 << 18

    let entries: [Entry]
    /// Encrypted, or packed in a way that is not deflate. The rest of the archive can still be read.
    let unreadable: [String]
    /// Left out because of paths that lead out of the archive, or because they are links.
    let refused: Int
    private let file: Descriptor

    private final class Descriptor: Sendable {
        let number: Int32
        let size: UInt64

        init(_ url: URL) throws {
            number = open(url.path, O_RDONLY | O_CLOEXEC)
            guard number >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
            var info = stat()
            guard fstat(number, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
                close(number)
                throw CocoaError(.fileReadUnknown)
            }
            size = UInt64(info.st_size)
        }

        deinit { close(number) }

        func read(_ offset: UInt64, _ count: Int) throws -> Data {
            guard count >= 0, offset <= size, UInt64(count) <= size - offset else { throw Failure.damaged }
            var data = Data(count: count)
            var done = 0
            while done < count {
                let read = data.withUnsafeMutableBytes { pread(number, $0.baseAddress.map { $0 + done }, count - done, off_t(offset) + off_t(done)) }
                if read < 0, errno == EINTR { continue }
                guard read > 0 else { throw CocoaError(.fileReadUnknown) }
                done += read
            }
            return data
        }
    }

    init(_ url: URL) throws {
        file = try Descriptor(url)
        let directory = try Self.findDirectory(file)
        guard directory.count <= UInt64(Self.maximumEntries), directory.size <= Self.maximumDirectory else { throw Failure.tooLarge }
        guard directory.offset <= file.size, directory.size <= file.size - directory.offset, directory.count * 46 <= directory.size else { throw Failure.damaged }
        let data = try file.read(directory.offset, Int(directory.size))

        var found: [(entry: Entry, name: Int)] = []
        var unreadable: [String] = []
        var refused = 0
        var at = 0
        for _ in 0..<directory.count {
            guard try data.number(at, UInt32.self) == 0x0201_4B50 else { throw Failure.damaged }
            let flags = try data.number(at + 8, UInt16.self)
            let method = try data.number(at + 10, UInt16.self)
            let crc = try data.number(at + 16, UInt32.self)
            var packed = UInt64(try data.number(at + 20, UInt32.self))
            var size = UInt64(try data.number(at + 24, UInt32.self))
            let nameLength = Int(try data.number(at + 28, UInt16.self))
            let extraLength = Int(try data.number(at + 30, UInt16.self))
            let commentLength = Int(try data.number(at + 32, UInt16.self))
            let system = try data.number(at + 4, UInt16.self) >> 8
            let mode = try data.number(at + 38, UInt32.self) >> 16
            var offset = UInt64(try data.number(at + 42, UInt32.self))
            let name = try data.part(at + 46, nameLength)
            let extra = try data.part(at + 46 + nameLength, extraLength)
            at += 46 + nameLength + extraLength + commentLength
            guard at <= data.count else { throw Failure.damaged }

            let isLink = system == 3 && mode & UInt32(S_IFMT) == UInt32(S_IFLNK)
            guard let path = Self.path(name, isUnicode: flags & 0x800 != 0), !isLink else {
                refused += 1
                continue
            }
            if path.hasSuffix("/") { continue }
            // Nothing about these can be checked, so none of their numbers are used either.
            guard flags & 1 == 0, method == 0 || method == 8 else {
                unreadable.append(path)
                continue
            }
            try Self.readLargeNumbers(extra, &size, &packed, &offset)
            // Only what lies completely before the directory, and deflate never gets smaller than about 1 : 1032.
            guard offset < directory.offset, packed <= directory.offset - offset, size <= UInt64(Int64.max) else { throw Failure.damaged }
            if method == 0, size != packed { throw Failure.damaged }
            if method == 8, size / 1040 > packed + 1 { throw Failure.damaged }
            found.append((Entry(path: path, size: size, packed: packed, crc: crc, isPacked: method == 8, offset: offset), nameLength))
        }
        // Files that share their bytes are how a small archive pretends to be a huge one.
        var end: UInt64 = 0
        for (entry, name) in found.sorted(by: { $0.entry.offset < $1.entry.offset }) {
            guard entry.offset >= end else { throw Failure.damaged }
            end = entry.offset + 30 + UInt64(name) + entry.packed
        }
        entries = found.map(\.entry)
        self.unreadable = unreadable
        self.refused = refused
    }

    private static func findDirectory(_ file: Descriptor) throws -> (offset: UInt64, size: UInt64, count: UInt64) {
        guard file.size >= 22 else { throw Failure.notZip }
        let length = Int(min(file.size, 22 + 65535))
        let start = file.size - UInt64(length)
        let tail = try file.read(start, length)
        var at = length - 22
        while at >= 0 {
            if try tail.number(at, UInt32.self) == 0x0605_4B50, at + 22 + Int(try tail.number(at + 20, UInt16.self)) == length { break }
            at -= 1
        }
        guard at >= 0 else { throw Failure.notZip }
        guard try tail.number(at + 4, UInt16.self) == 0 || tail.number(at + 4, UInt16.self) == .max else { throw Failure.unsupported }
        let count = try tail.number(at + 10, UInt16.self)
        let size = try tail.number(at + 12, UInt32.self)
        let offset = try tail.number(at + 16, UInt32.self)
        let end = start + UInt64(at)
        if count == .max || size == .max || offset == .max, end >= 20 {
            let locator = try file.read(end - 20, 20)
            if try locator.number(0, UInt32.self) == 0x0706_4B50 {
                let large = try file.read(try locator.number(8, UInt64.self), 56)
                guard try large.number(0, UInt32.self) == 0x0606_4B50 else { throw Failure.damaged }
                return (try large.number(48, UInt64.self), try large.number(40, UInt64.self), try large.number(32, UInt64.self))
            }
        }
        return (UInt64(offset), UInt64(size), UInt64(count))
    }

    private static func readLargeNumbers(_ extra: Data, _ size: inout UInt64, _ packed: inout UInt64, _ offset: inout UInt64) throws {
        var at = 0
        while at + 4 <= extra.count {
            let id = try extra.number(at, UInt16.self)
            let length = Int(try extra.number(at + 2, UInt16.self))
            guard id == 1 else { at += 4 + length; continue }
            let field = try extra.part(at + 4, length)
            var position = 0
            func next(_ value: inout UInt64) throws {
                guard value == UInt64(UInt32.max) else { return }
                value = try field.number(position, UInt64.self)
                position += 8
            }
            try next(&size)
            try next(&packed)
            try next(&offset)
            return
        }
    }

    private static func path(_ bytes: Data, isUnicode: Bool) -> String? {
        guard !bytes.isEmpty, bytes.count <= maximumPath else { return nil }
        let old = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue)))
        guard let text = String(data: bytes, encoding: .utf8) ?? (isUnicode ? nil : String(data: bytes, encoding: old)) else { return nil }
        return isSafe(text) ? text.precomposedStringWithCanonicalMapping : nil
    }

    static func isSafe(_ path: String) -> Bool {
        guard !path.hasPrefix("/"), !path.contains("\\"), !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        return !parts.isEmpty && parts.count <= 32 && !parts.contains { $0 == ".." || $0 == "." }
    }

    // MARK: Contents

    func data(of entry: Entry, maximum: Int) throws -> Data {
        guard entry.size <= UInt64(maximum) else { throw Failure.tooLarge }
        var data = Data()
        try unpack(entry) { data.append(contentsOf: $0) }
        return data
    }

    /// `url` is chosen by the app, never by the archive.
    func extract(_ entry: Entry, to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw CocoaError(.fileWriteUnknown) }
        do {
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            try unpack(entry) { try output.write(contentsOf: Data($0)) }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private func unpack(_ entry: Entry, _ write: (UnsafeRawBufferPointer) throws -> Void) throws {
        let header = try file.read(entry.offset, 30)
        guard try header.number(0, UInt32.self) == 0x0403_4B50 else { throw Failure.damaged }
        let start = entry.offset + 30 + UInt64(try header.number(26, UInt16.self)) + UInt64(try header.number(28, UInt16.self))
        var written: UInt64 = 0
        var sum = crc32(0, nil, 0)
        func pass(_ bytes: UnsafeRawBufferPointer) throws {
            guard !bytes.isEmpty else { return }
            guard UInt64(bytes.count) <= entry.size - written else { throw Failure.damaged }
            written += UInt64(bytes.count)
            sum = crc32(sum, bytes.bindMemory(to: UInt8.self).baseAddress, uInt(bytes.count))
            try write(bytes)
        }
        if !entry.isPacked {
            try chunks(start, entry.packed) { chunk, _ in try chunk.withUnsafeBytes(pass) }
        } else {
            try inflate(start, entry.packed, pass)
        }
        guard written == entry.size, UInt32(sum) == entry.crc else { throw Failure.damaged }
    }

    private func chunks(_ start: UInt64, _ length: UInt64, _ use: (Data, _ isLast: Bool) throws -> Void) throws {
        var left = length
        while left > 0 {
            try Task.checkCancellation()
            let chunk = try file.read(start + length - left, Int(min(left, UInt64(Self.step))))
            left -= UInt64(chunk.count)
            try use(chunk, left == 0)
        }
    }

    private func inflate(_ start: UInt64, _ length: UInt64, _ pass: (UnsafeRawBufferPointer) throws -> Void) throws {
        let output = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.step)
        defer { output.deallocate() }
        var stream = compression_stream(dst_ptr: output, dst_size: 0, src_ptr: UnsafePointer(output), src_size: 0, state: nil)
        // This is raw deflate, despite its name.
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { throw Failure.damaged }
        defer { compression_stream_destroy(&stream) }
        var isFinished = false
        try chunks(start, length) { chunk, isLast in
            guard !isFinished else { throw Failure.damaged }
            try chunk.withUnsafeBytes { input in
                guard let base = input.bindMemory(to: UInt8.self).baseAddress else { return }
                stream.src_ptr = base
                stream.src_size = input.count
                while true {
                    stream.dst_ptr = output
                    stream.dst_size = Self.step
                    let status = compression_stream_process(&stream, isLast ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                    guard status != COMPRESSION_STATUS_ERROR else { throw Failure.damaged }
                    let count = Self.step - stream.dst_size
                    try pass(UnsafeRawBufferPointer(start: output, count: count))
                    if status == COMPRESSION_STATUS_END { isFinished = true; return }
                    guard stream.src_size == 0, count < Self.step else { continue }
                    // The end is only reported by one more call after the last byte.
                    if !isLast { return }
                    if count == 0 { throw Failure.damaged }
                }
            }
        }
        guard isFinished else { throw Failure.damaged }
    }
}

private nonisolated extension Data {
    func number<T: FixedWidthInteger>(_ offset: Int, _: T.Type) throws -> T {
        let size = MemoryLayout<T>.size
        guard offset >= 0, offset <= count - size else { throw ZipFile.Failure.damaged }
        return withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }

    func part(_ offset: Int, _ length: Int) throws -> Data {
        guard offset >= 0, length >= 0, offset <= count - length else { throw ZipFile.Failure.damaged }
        return Data(self[startIndex + offset..<startIndex + offset + length])
    }
}
