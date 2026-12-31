import SwiftUI

extension PeopleMapView {
    /// With the people of this library.
    init() { self.init(source: .faces) }
}

extension PeopleMapSource {
    static let faces = PeopleMapSource(
        revision: { FacePeople.shared.revision },
        network: {
            await FacePeople.shared.ready()
            if !FacePeople.shared.isLoaded { throw PeopleMissing(errorDescription: FacePeople.shared.problem) }
            let people = FacePeople.shared.named.map { PeopleNetwork.Person(id: $0.id, name: $0.name ?? "", photos: $0.photoCount) }
            return PeopleNetwork(people: people, pairs: await FacePeople.shared.pairs().map { PeopleNetwork.Pair(one: $0.one, other: $0.other, photos: $0.photoCount) })
        },
        image: { id, pixels in
            guard let person = FacePeople.shared.named.first(where: { $0.id == id }) else { return nil }
            return await FacePeople.shared.image(of: person, pixels: pixels)
        },
        photos: { await FacePeople.shared.photos(with: $0) },
        personPage: { id in AnyView(MapPersonPage(person: FacePeople.shared.person(id))) })
}

private struct PeopleMissing: LocalizedError { let errorDescription: String? }

/// Keeps whom it was opened for. The page itself follows when that person is joined with another one.
private struct MapPersonPage: View {
    @State var person: FacePerson?

    var body: some View {
        if let person { FacePersonPage(person: person) } else {
            PanelPage(title: "Person") { EmptyMessage(icon: "person.slash", title: "Diese Person gibt es nicht mehr", message: "Vielleicht wurde sie auf einem anderen Gerät geändert.").padding(.top, 60) }
        }
    }
}
