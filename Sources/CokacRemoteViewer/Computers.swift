import Foundation

struct Computer: Codable, Identifiable, Equatable {
    var id: String { address }
    let address: String
    let name: String

    init?(_ url: URL, name: String) {
        guard let address = RecentHosts.origin(url) else { return nil }
        self.address = address
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = label.isEmpty ? (url.host ?? address) : label
    }
}

final class Library {
    private let defaults: UserDefaults
    private(set) var computers: [Computer]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        computers = defaults.data(forKey: "computers").flatMap {
            try? JSONDecoder().decode([Computer].self, from: $0)
        } ?? []
    }

    func save(_ computer: Computer) {
        computers = [computer] + computers.filter { $0.id != computer.id }
        persist()
    }

    func remove(_ computer: Computer) {
        computers.removeAll { $0.id == computer.id }
        persist()
    }

    private func persist() {
        defaults.set(try? JSONEncoder().encode(computers), forKey: "computers")
    }
}
