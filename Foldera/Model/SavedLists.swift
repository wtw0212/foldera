import Foundation

/// Lists kept in the preferences.
extension UserDefaults {
    /// Folders saved by path, each once. Nil when none were ever saved, which is not the same as an empty list.
    func folders(forKey key: String) -> [URL]? {
        stringArray(forKey: key).map { paths in paths.map { URL(fileURLWithPath: $0) }.uniqueFolders }
    }

    func setFolders(_ folders: [URL], forKey key: String) {
        set(folders.map(\.path), forKey: key)
    }

    /// Empty when there is none, or it can't be read.
    func list<Element: Decodable>(forKey key: String) -> [Element] {
        data(forKey: key).flatMap { try? JSONDecoder().decode([Element].self, from: $0) } ?? []
    }

    func setList(_ list: [some Encodable], forKey key: String) {
        set(try? JSONEncoder().encode(list), forKey: key)
    }
}

extension [URL] {
    /// The folders in the spelling Foldera compares them by, leaving out repeats.
    var uniqueFolders: [URL] {
        var seen = Set<URL>()
        return map(\.normalizedFileURL).filter { seen.insert($0).inserted }
    }
}
