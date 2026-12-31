import CoreGraphics
import Foundation
import PhotoClient
@testable import PhotosApp
import Testing

@Suite struct FaceTests {
    /// Faces of the same person point into nearly the same direction, `mix` turns one towards somebody else.
    private func numbers(_ faces: [(person: Int, mix: Float)]) -> FaceNumbers {
        var numbers = FaceNumbers(width: 16)
        for (index, face) in faces.enumerated() {
            var values = [Float](repeating: 0, count: 16)
            values[face.person] = 1
            values[(face.person + 1) % 8] = face.mix
            values[8 + index % 8] = 0.3
            let length = values.reduce(0) { $0 + $1 * $1 }.squareRoot()
            numbers.append(values.map { $0 / length })
        }
        return numbers
    }

    private func face(_ id: Int, file: String? = nil, _ person: String? = nil, byUser: Bool = false, rejected: [String] = [], isBad: Bool = false, score: Double = 0.8) -> Face {
        Face(id: "f\(id)", fileId: file ?? "file\(id)", area: FaceBox(x: 0.2, y: 0.2, width: 0.2, height: 0.3), score: score, personId: person, byUser: byUser, rejectedPersonIds: rejected, isBad: isBad)
    }

    private func person(_ id: String, _ name: String? = nil, isIgnored: Bool = false, files: UInt32 = 1, rejected: [String] = []) -> Person {
        Person(id: id, name: name, isIgnored: isIgnored, cover: nil, fileCount: files, faceCount: files, rejectedPersonIds: rejected)
    }

    // MARK: Putting together

    @Test func makesOneGroupForEachPerson() throws {
        let faces = (0..<12).map { FaceSorter.Face(photo: $0) }
        let outcome = try #require(FaceSorter().run(faces, numbers((0..<12).map { ($0 % 3, 0) }), people: []))
        #expect(Set(outcome.groups.map(Set.init)) == Set((0..<3).map { start in Set(stride(from: start, to: 12, by: 3)) }))
        #expect(outcome.joined.isEmpty && outcome.merged.isEmpty)
    }

    @Test func neverPutsTwoFacesOfAPhotoTogether() throws {
        let faces = [0, 0, 1, 2].map { FaceSorter.Face(photo: $0) }
        let outcome = try #require(FaceSorter().run(faces, numbers(Array(repeating: (0, 0), count: 4)), people: []))
        #expect(outcome.groups.allSatisfy { !$0.contains(0) || !$0.contains(1) })
    }

    @Test func leavesPoorAndSingleFacesAlone() throws {
        let faces = [FaceSorter.Face(photo: 0), .init(photo: 1, quality: 0.05), .init(photo: 2, isBad: true), .init(photo: 3)]
        let outcome = try #require(FaceSorter().run(faces, numbers([(0, 0), (0, 0), (0, 0), (5, 0)]), people: []))
        #expect(outcome == FaceSorter.Outcome())
    }

    @Test func doesNotGuessBetweenTwo() throws {
        // As close to the one as to the other.
        let faces = [FaceSorter.Face(photo: 0, person: 0), .init(photo: 1, person: 0), .init(photo: 2, person: 1), .init(photo: 3, person: 1), .init(photo: 4)]
        let outcome = try #require(FaceSorter().run(faces, numbers([(0, 0), (0, 0), (1, 0), (1, 0), (0, 1)]), people: [.init(isKnown: true), .init(isKnown: true)]))
        #expect(outcome.joined.isEmpty)
    }

    // MARK: Decisions come first

    @Test func neverMovesWhatWasDecided() async throws {
        let table = FaceTable(
            faces: [face(0, "anna", byUser: true), face(1, "anna"), face(2, "anna"), face(3), face(4, rejected: ["anna"]), face(5, "hidden"), face(6)],
            people: [person("anna", "Anna"), person("hidden", isIgnored: true)],
            numbers: numbers([(0, 0), (0, 0), (0, 0), (0, 0), (0, 0), (2, 0), (2, 0)]))
        let found = try #require(await table.sorted())
        #expect(found.first { $0.personId == "anna" }?.faces.map(\.faceId) == ["f3"])
        // Turned down once, so it is not put there again, however similar it is.
        #expect(!found.flatMap(\.faces).contains { $0.faceId == "f4" })
        #expect(!found.contains { $0.faces.contains { ["f0", "f1", "f2", "f5"].contains($0.faceId) } })
        #expect(found.first { $0.personId == "hidden" }?.faces.map(\.faceId) == ["f6"])
    }

    @Test func mergesOnlyGroupsNobodyHasLookedAt() async throws {
        let same = numbers(Array(repeating: (0, 0), count: 6))
        func sorted(_ people: [Person], byUser: Bool = false) async throws -> [FaceGrouping] {
            let table = FaceTable(faces: [face(0, "a", byUser: byUser), face(1, "a"), face(2, "b"), face(3, "b"), face(4), face(5)], people: people, numbers: same)
            return try #require(await table.sorted())
        }
        let unnamed = try await sorted([person("a"), person("b")])
        #expect(unnamed.count == 1 && Set(unnamed.first?.faces.map(\.faceId) ?? []).isSuperset(of: ["f2", "f3"]) && unnamed.first?.personId == "a")
        #expect(try await sorted([person("a", "Anna"), person("b", "Ben")]).flatMap(\.faces).allSatisfy { ["f4", "f5"].contains($0.faceId) })
        #expect(try await sorted([person("a"), person("b")], byUser: true).flatMap(\.faces).allSatisfy { !["f2", "f3"].contains($0.faceId) })
        #expect(try await sorted([person("a", rejected: ["b"]), person("b")]).flatMap(\.faces).allSatisfy { !["f2", "f3"].contains($0.faceId) })
    }

    @Test func sortsWhoeverWasLeftOut() async throws {
        let numbers = numbers([(0, 0), (0, 0), (0, 0), (2, 0), (2, 0), (2, 0), (4, 0), (4, 0), (6, 0)])
        // Two of the known group, one more of it, one of another group, two of somebody new and one alone, all in one mixed group.
        func faces(_ groups: [String]) -> [Face] {
            [face(0, "anna"), face(1, "anna")] + zip(2..<9, groups).map { face($0, $1, rejected: $0 == 3 || $0 == 4 ? [] : ["anna"]) }
        }
        let people = [person("anna", "Anna")] + ["mixed", "other", "x1", "x2"].map { person($0) }
        let table = FaceTable(faces: faces(["mixed", "other", "other", "mixed", "mixed", "mixed", "mixed"]), people: people, numbers: numbers)
        let found = try #require(await table.sorted())
        #expect(!found.contains { $0.personId == "anna" })
        #expect(found.first { $0.personId == "other" }?.faces.map(\.faceId) == ["f5"])
        // The pair goes on as the group, the others leave it one by one.
        #expect(!found.contains { $0.personId == "mixed" || $0.faces.contains { ["f6", "f7"].contains($0.faceId) } })
        #expect(found.filter { $0.personId == nil }.map { $0.faces.map(\.faceId) } == [["f2"], ["f8"]])

        // Everything is in its place, so nothing changes anymore.
        let after = FaceTable(faces: faces(["x1", "other", "other", "other", "mixed", "mixed", "x2"]), people: people, numbers: numbers)
        #expect(try #require(await after.sorted()).isEmpty)
    }

    @Test func leavesTheAskedGroupAlone() async throws {
        let table = FaceTable(faces: [face(0, "asked"), face(1, "asked"), face(2), face(3, "other"), face(4, "other"), face(5)], people: [person("asked"), person("other")], numbers: numbers([(0, 0), (0, 0), (0, 0), (3, 0), (3, 0), (3, 0)]))
        let found = try #require(await table.sorted())
        #expect(table.without(nil, in: found).isComplete && found.count == 2)
        let part = table.without("asked", in: found)
        #expect(part.groupings.map(\.personId) == ["other"] && !part.isComplete)
    }

    // MARK: Suggestions and doubts

    @Test func suggestsTheMostSimilarFirst() throws {
        let faces = [face(0, "group"), face(1, "group"), face(2, "anna"), face(3, "anna"), face(4, "ben"), face(5, "cleo"), face(6, "cleo", isBad: true)]
        let table = FaceTable(faces: faces, people: [person("group"), person("anna", "Anna"), person("ben", "Ben"), person("cleo", "Cleo")], numbers: numbers([(0, 0), (0, 0), (0, 0.2), (0, 0.4), (0, 1), (5, 0), (0, 0)]))
        let found = table.suggestions(for: "group")
        #expect(found.map(\.person) == ["anna", "ben"])
        #expect(found.first?.face.id == "f2" && found.first?.certainty == .veryLikely)
        let turnedDown = FaceTable(faces: faces, people: [person("group", rejected: ["anna"]), person("anna", "Anna"), person("ben", "Ben")], numbers: table.numbers)
        #expect(turnedDown.suggestions(for: "group").map(\.person) == ["ben"])
        #expect(table.similar(to: "anna").first == "ben")
    }

    @Test func suggestsAtMostFive() {
        let faces = [face(0, "group"), face(1, "group")] + (2..<12).map { face($0, "p\($0)") }
        let table = FaceTable(faces: faces, people: [person("group")] + (2..<12).map { person("p\($0)", "\($0)") }, numbers: numbers(Array(repeating: (0, 0), count: 12)))
        #expect(table.suggestions(for: "group").count == 5)
    }

    // MARK: What is shown

    @Test func mentionsNothingFromLockedAlbums() async {
        let faces = [face(0, file: "open", "anna", score: 0.3), face(1, file: "locked", "anna", score: 0.9), face(2, file: "locked", "ben"), face(3, file: "here", "cleo")]
        let people = [person("anna", "Anna", files: 2), person("ben", "Ben"), person("cleo", "Cleo"), person("dora", "Dora", files: 0)]
        let map = await FaceMap.make(people, faces, locked: ["backup:locked", "local"], names: ["here": "local"])
        #expect(map.named.map(\.name) == ["Anna", "Dora"])
        #expect(map.named.first?.photoCount == 1 && map.named.first?.cover?.file == "open")
        #expect(await FaceMap.pairs(["anna", "ben"], map.files).isEmpty)
    }

    @Test func countsSharedPhotosOnce() async {
        let files: [String: Set<String>] = ["b": ["1", "2", "3"], "a": ["2", "3"], "c": ["3"]]
        #expect(await FaceMap.pairs(["b", "a", "c"], files) == [FacePair(one: "a", other: "b", photoCount: 2), FacePair(one: "a", other: "c", photoCount: 1), FacePair(one: "b", other: "c", photoCount: 1)])
    }

    @Test(arguments: [CGRect(x: 0, y: 0, width: 0.1, height: 0.1), CGRect(x: 0.9, y: 0.8, width: 0.1, height: 0.2), CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)])
    func cutsStayInThePicture(_ area: CGRect) {
        let size = CGSize(width: 400, height: 300)
        let square = FacePicture.square(around: area, in: size)
        #expect(abs(square.width - square.height) < 0.001)
        #expect(CGRect(origin: .zero, size: size).insetBy(dx: -0.001, dy: -0.001).contains(square))
    }

    // MARK: Finding

    @Test func turnsAFaceUpright() throws {
        // The places themselves, turned by 90 degrees and twice as large.
        let upright = [CGPoint(x: 38.3, y: 60.3), CGPoint(x: 73.5, y: 60.5), CGPoint(x: 41.5, y: 19.6), CGPoint(x: 70.7, y: 19.8)]
        let transform = try #require(FaceFinder.alignment(upright.map { CGPoint(x: -2 * $0.y, y: 2 * $0.x) }))
        for point in upright {
            let back = CGPoint(x: -2 * point.y, y: 2 * point.x).applying(transform)
            #expect(hypot(back.x - point.x, back.y - point.y) < 0.01)
        }
    }

    @Test func readsNumbersOfTheClient() {
        var numbers = FaceNumbers(width: 2)
        numbers.append([Float(1), 0])
        numbers.append([Float(0.25), 0.5, 0.75, 1].withUnsafeBytes { Data($0) }, count: 2)
        #expect(numbers.count == 3 && numbers.values == [1, 0, 0.25, 0.5, 0.75, 1])
    }
}
