import Foundation

actor PuzzleAPIService {
    static let shared = PuzzleAPIService()

    enum Selection { case found(FoundPuzzle), exhausted, offline }
    struct Receipt: Codable { let created: Bool; let solved: Bool }

    private let session: URLSession
    private let defaults: UserDefaults
    private var syncing = Set<ObjectIdentifier>()
    private var syncAgain = Set<ObjectIdentifier>()

    init(session: URLSession? = nil, defaults: UserDefaults = .standard) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 3
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        self.session = session ?? URLSession(configuration: config)
        self.defaults = defaults
    }

    private func url(_ path: String, items: [URLQueryItem] = []) -> URL? {
        let base = defaults.string(forKey: "api_base_url") ?? "https://ukodus.now"
        guard var url = URLComponents(string: base), ["http", "https"].contains(url.scheme),
              url.host?.isEmpty == false else { return nil }
        url.path = "/api/v1/catalog/" + path
        url.queryItems = items.isEmpty ? nil : items
        return url.url
    }

    private enum RequestError: Error { case status(Int), invalidURL }

    private func read<T: Decodable>(_ request: URLRequest, as: T.Type) async throws -> T {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else { throw RequestError.status(http.statusCode) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func lookup(_ key: String) async -> FoundPuzzle? {
        guard let endpoint = url(key),
              let board = try? await read(URLRequest(url: endpoint), as: FoundPuzzle.self),
              (board.hash == key || board.shortCode == key), board.hash == PuzzleRecord.generateHash(from: board.givens) else { return nil }
        return board
    }

    func next(_ request: PuzzleCache.Request, excluding seen: Set<String>) async -> Selection {
        let filter: URLQueryItem
        switch request {
        case .tier(let tier): filter = URLQueryItem(name: "difficulty", value: tier.rawValue)
        case .rating(let rating): filter = URLQueryItem(name: "rating", value: String(rating))
        }
        var after = ""
        while !Task.isCancelled {
            guard let endpoint = url("unsolved", items: [filter, URLQueryItem(name: "after", value: after)]),
                  let page = try? await read(URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData),
                                        as: [FoundPuzzle].self) else { return .offline }
            for board in page where !seen.contains(board.hash) && board.matches(request) {
                if board.makeGame() != nil { return .found(board) }
            }
            guard page.count >= 32, let last = page.last?.hash, last > after else { return .exhausted }
            after = last
        }
        return .offline
    }

    func register(_ board: FoundPuzzle) async -> Receipt? {
        try? await publish(board, won: false)
    }

    private func publish(_ board: FoundPuzzle, won: Bool) async throws -> Receipt {
        guard let endpoint = url(board.hash, items: won ? [URLQueryItem(name: "won", value: "true")] : []) else { throw RequestError.invalidURL }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(board)
        return try await read(request, as: Receipt.self)
    }

    func sync(_ index: FoundPuzzleIndex) async {
        let id = ObjectIdentifier(index)
        guard syncing.insert(id).inserted else {
            syncAgain.insert(id)
            return
        }
        defer { syncing.remove(id); syncAgain.remove(id) }
        repeat {
            syncAgain.remove(id)
            let entries = index.entries
            for entry in entries where !entry.published {
                do {
                    let receipt = try await publish(entry.board, won: entry.solved)
                    index.remember(entry.board, published: true, solved: receipt.solved)
                } catch RequestError.status(400) {
                    continue
                } catch {
                    return
                }
            }
            // Fill legacy board stubs ahead of the next library visit, including offline play.
            for entry in entries where entry.board.solution == nil && index.entry(entry.board.hash)?.published == true {
                guard let board = await lookup(entry.board.hash) else { break }
                if board.makeGame() != nil {
                    index.remember(board, published: true, solved: entry.solved)
                }
            }
        } while syncAgain.contains(id)
    }
}
