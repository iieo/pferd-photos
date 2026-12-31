import Accelerate
import Foundation

/// The numbers of many faces in one piece of memory, each of length 1.
nonisolated struct FaceNumbers: Sendable {
    let width: Int
    private(set) var count = 0
    private(set) var values: [Float] = []

    init(width: Int) { self.width = width }

    mutating func append(_ numbers: some Collection<Float>) {
        precondition(numbers.count == width)
        values.append(contentsOf: numbers)
        count += 1
    }

    /// Faces as the client stores them, one after the other.
    mutating func append(_ data: Data, count new: Int) {
        precondition(data.count == new * width * MemoryLayout<Float>.stride)
        let start = values.count
        values.append(contentsOf: repeatElement(0, count: new * width))
        values.withUnsafeMutableBytes { _ = data.copyBytes(to: UnsafeMutableRawBufferPointer(rebasing: $0[(start * MemoryLayout<Float>.stride)...])) }
        count += new
    }

    mutating func reserve(_ count: Int) { values.reserveCapacity(count * width) }

    func numbers(_ index: Int) -> ArraySlice<Float> { values[index * width..<(index + 1) * width] }

    func picked(_ indices: some Collection<Int>) -> FaceNumbers {
        var picked = FaceNumbers(width: width)
        picked.reserve(indices.count)
        for index in indices { picked.append(numbers(index)) }
        return picked
    }

    /// Row by row, how similar each face here is to each one of `others`.
    func similarities(to others: FaceNumbers) -> [Float] {
        guard count > 0, others.count > 0 else { return [] }
        var result = [Float](repeating: 0, count: count * others.count)
        values.withUnsafeBufferPointer { a in others.values.withUnsafeBufferPointer { b in result.withUnsafeMutableBufferPointer { c in
            Self.multiply(a.baseAddress!, count, b.baseAddress!, others.count, width, into: c.baseAddress!)
        } } }
        return result
    }

    private static func multiply(_ a: UnsafePointer<Float>, _ rows: Int, _ b: UnsafePointer<Float>, _ columns: Int, _ width: Int, into c: UnsafeMutablePointer<Float>) {
        let turned = UnsafeMutablePointer<Float>.allocate(capacity: columns * width)
        defer { turned.deallocate() }
        vDSP_mtrans(b, 1, turned, 1, vDSP_Length(width), vDSP_Length(columns))
        vDSP_mmul(a, 1, turned, 1, c, 1, vDSP_Length(rows), vDSP_Length(columns), vDSP_Length(width))
    }

    struct Neighbour: Sendable {
        let index: Int32
        let similarity: Float
    }

    /// For each of the faces in `queries` the most similar others, best first. Works in small blocks, so 80,000 faces need little memory.
    /// Returns `nil` when the task was cancelled.
    func neighbours(of queries: [Int], atLeast limit: Float, most: Int) -> [[Neighbour]]? {
        var result = [[Neighbour]](repeating: [], count: queries.count)
        guard count > 0 else { return result }
        let (rows, columns) = (256, 2048)
        var product = [Float](repeating: 0, count: rows * columns)
        var turned = [Float](repeating: 0, count: columns * width)
        // The worst kept one, once a list is full.
        var bars = [Float](repeating: limit, count: queries.count)
        for start in stride(from: 0, to: count, by: columns) {
            if Task.isCancelled { return nil }
            let columns = min(columns, count - start)
            values.withUnsafeBufferPointer { vDSP_mtrans($0.baseAddress! + start * width, 1, &turned, 1, vDSP_Length(width), vDSP_Length(columns)) }
            for first in stride(from: 0, to: queries.count, by: rows) {
                let rows = min(rows, queries.count - first)
                let part = picked(queries[first..<first + rows])
                vDSP_mmul(part.values, 1, turned, 1, &product, 1, vDSP_Length(rows), vDSP_Length(columns), vDSP_Length(width))
                product.withUnsafeBufferPointer { product in
                    for row in 0..<rows {
                        let line = product.baseAddress! + row * columns
                        var highest: Float = 0
                        vDSP_maxv(line, 1, &highest, vDSP_Length(columns))
                        let query = first + row
                        guard highest >= bars[query] else { continue }
                        for column in 0..<columns where line[column] >= bars[query] && start + column != queries[query] {
                            let new = Neighbour(index: Int32(start + column), similarity: line[column])
                            let position = result[query].firstIndex { $0.similarity < new.similarity } ?? result[query].count
                            result[query].insert(new, at: position)
                            if result[query].count > most { result[query].removeLast() }
                            if result[query].count == most { bars[query] = max(limit, result[query][most - 1].similarity) }
                        }
                    }
                }
            }
        }
        return result
    }
}
