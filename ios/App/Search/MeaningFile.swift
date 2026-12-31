import Accelerate
import CryptoKit
import Foundation

/// What pictures mean as rows of small whole numbers. A picture has one row, a video some.
nonisolated struct MeaningRows: Sendable {
    /// Links the rows with the `PhotoNote`.
    private(set) var keys: [UInt32] = []
    /// Brings a row to length 1.
    private var scales: [Float] = []
    private var numbers: [Int8] = []

    var count: Int { keys.count }

    mutating func append(_ key: UInt32, _ meaning: [Float]) {
        precondition(meaning.count == Meaning.width)
        let largest = meaning.reduce(0) { max($0, abs($1)) }
        let small = meaning.map { largest > 0 ? Int8(($0 / largest * 127).rounded()) : 0 }
        let length = small.reduce(Float(0)) { $0 + Float($1) * Float($1) }.squareRoot()
        keys.append(key)
        scales.append(length > 0 ? 1 / length : 0)
        numbers += small
    }

    mutating func append(_ other: MeaningRows) {
        keys += other.keys
        scales += other.scales
        numbers += other.numbers
    }

    /// How similar the best row of each key is, only from `least` on. Accelerate is also quick in a debug build.
    func scores(for meaning: [Float], least: Float) -> [UInt32: Float] {
        let width = Meaning.width, step = 1024
        guard meaning.count == width, count > 0 else { return [:] }
        var result: [UInt32: Float] = [:]
        var plain = [Float](repeating: 0, count: step * width), scores = [Float](repeating: 0, count: step)
        for start in stride(from: 0, to: count, by: step) {
            let rows = min(step, count - start)
            numbers.withUnsafeBufferPointer { vDSP_vflt8($0.baseAddress! + start * width, 1, &plain, 1, vDSP_Length(rows * width)) }
            vDSP_mmul(plain, 1, meaning, 1, &scores, 1, vDSP_Length(rows), 1, vDSP_Length(width))
            for row in 0..<rows {
                let score = scores[row] * scales[start + row]
                if score >= least { result[keys[start + row]] = max(score, result[keys[start + row]] ?? -1) }
            }
        }
        return result
    }

    /// How similar each row is to each of `meanings`, which stand one after the other.
    func compare(with meanings: [[Float]], _ use: (UInt32, UnsafeBufferPointer<Float>) -> Void) {
        let width = Meaning.width, step = 1024, columns = meanings.count
        guard columns > 0, count > 0, meanings.allSatisfy({ $0.count == width }) else { return }
        var turned = [Float](repeating: 0, count: width * columns)
        vDSP_mtrans(meanings.flatMap(\.self), 1, &turned, 1, vDSP_Length(width), vDSP_Length(columns))
        var plain = [Float](repeating: 0, count: step * width), scores = [Float](repeating: 0, count: step * columns)
        for start in stride(from: 0, to: count, by: step) {
            let rows = min(step, count - start)
            numbers.withUnsafeBufferPointer { vDSP_vflt8($0.baseAddress! + start * width, 1, &plain, 1, vDSP_Length(rows * width)) }
            vDSP_mmul(plain, 1, turned, 1, &scores, 1, vDSP_Length(rows), vDSP_Length(columns), vDSP_Length(width))
            for row in 0..<rows {
                for column in row * columns..<(row + 1) * columns { scores[column] *= scales[start + row] }
                scores.withUnsafeBufferPointer { use(keys[start + row], UnsafeBufferPointer(rebasing: $0[row * columns..<(row + 1) * columns])) }
            }
        }
    }

    // MARK: On the disk

    private static let rowBytes = 8 + Meaning.width

    fileprivate func data(_ range: Range<Int>) -> Data {
        var data = Data(capacity: range.count * Self.rowBytes)
        for row in range {
            withUnsafeBytes(of: keys[row].littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: scales[row].bitPattern.littleEndian) { data.append(contentsOf: $0) }
            numbers[row * Meaning.width..<(row + 1) * Meaning.width].withUnsafeBytes { data.append(contentsOf: $0) }
        }
        return data
    }

    fileprivate mutating func append(_ data: Data) -> Bool {
        guard data.count.isMultiple(of: Self.rowBytes) else { return false }
        data.withUnsafeBytes { bytes in
            for start in stride(from: 0, to: bytes.count, by: Self.rowBytes) {
                keys.append(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: start, as: UInt32.self)))
                scales.append(Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: start + 4, as: UInt32.self))))
                numbers.append(contentsOf: bytes[(start + 8)..<(start + Self.rowBytes)].bindMemory(to: Int8.self))
            }
        }
        return true
    }

    func only(_ wanted: Set<UInt32>) -> MeaningRows {
        var rows = MeaningRows()
        for row in keys.indices where wanted.contains(keys[row]) {
            rows.keys.append(keys[row])
            rows.scales.append(scales[row])
            rows.numbers += numbers[row * Meaning.width..<(row + 1) * Meaning.width]
        }
        return rows
    }
}

/// The rows on the disk, encrypted with the key of the notes. They never leave this device and disappear together with the notes.
nonisolated struct MeaningFile {
    let url: URL
    private let key: SymmetricKey
    /// Another model has another meaning for every number, its file cannot be opened.
    private let associated: Data

    init(url: URL = NoteFile.folder.appending(path: "meanings.bin"), key: Data, model: String = Meaning.name) {
        self.url = url
        self.key = SymmetricKey(data: key)
        associated = Data("photo-meanings-1 \(model)".utf8)
    }

    /// Only the rows of `wanted`. Whatever cannot be read is looked at again.
    func load(_ wanted: Set<UInt32>) -> MeaningRows {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return MeaningRows() }
        var rows = MeaningRows()
        var position = 0
        var isWhole = true
        while position + 4 <= data.count {
            let length = data[position..<position + 4].reduce(0) { $0 << 8 | Int($1) }
            position += 4
            guard length > 0, position + length <= data.count,
                  let box = try? AES.GCM.SealedBox(combined: data[position..<position + length]),
                  let plain = try? AES.GCM.open(box, using: key, authenticating: associated), rows.append(plain) else {
                isWhole = false
                break
            }
            position += length
        }
        let left = Set(rows.keys).subtracting(wanted)
        guard !isWhole || position != data.count || !left.isEmpty else { return rows }
        let kept = rows.only(wanted)
        if !isWhole || position != data.count || rows.count > 2000 && rows.count > kept.count * 2 { try? write(kept) }
        return kept
    }

    func append(_ rows: MeaningRows) throws {
        guard rows.count > 0 else { return }
        guard FileManager.default.fileExists(atPath: url.path) else { return try write(rows) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: seal(rows, 0..<rows.count))
    }

    private func write(_ rows: MeaningRows) throws {
        try NoteFile.prepare(url.deletingLastPathComponent())
        var data = Data()
        for start in stride(from: 0, to: rows.count, by: 1000) { data += try seal(rows, start..<min(start + 1000, rows.count)) }
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func seal(_ rows: MeaningRows, _ range: Range<Int>) throws -> Data {
        guard let sealed = try AES.GCM.seal(rows.data(range), using: key, authenticating: associated).combined else { throw CocoaError(.fileWriteUnknown) }
        return withUnsafeBytes(of: UInt32(sealed.count).bigEndian) { Data($0) } + sealed
    }
}
