import Combine
import Foundation

/// The title and the address of each open page, for its tab.
///
/// Apart from the pages: one of those also says how much of it has loaded, many
/// times a second, and the strip would follow all of that for every page.
@MainActor
final class WorkspacePageNames: ObservableObject {
    struct Name: Equatable {
        var title = ""
        var address = ""
    }

    @Published private(set) var names: [UUID: Name] = [:]
    private var following: [UUID: AnyCancellable] = [:]
    /// What a new page loads, until it has an address of its own.
    private var expected: [UUID: String] = [:]

    subscript(id: UUID) -> Name {
        var name = names[id] ?? Name()
        if name.address.isEmpty { name.address = expected[id] ?? "" }
        return name
    }

    func follow(_ page: ShelfBrowserSession) {
        let id = page.bridgeSessionID
        following[id] = page.$pageTitle.combineLatest(page.$currentURL)
            .map { Name(title: $0, address: $1) }
            .removeDuplicates()
            .sink { [weak self] name in
                guard let self, self.names[id] != name else { return }
                self.names[id] = name
                if !name.address.isEmpty { self.expected[id] = nil }
            }
    }

    func expect(_ address: String, in id: UUID) { expected[id] = address }

    func forget(_ id: UUID) {
        following[id] = nil
        expected[id] = nil
        names[id] = nil
    }
}
