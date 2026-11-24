import Foundation

/// A FIFO queue that survives restarts: a JSON array in a file.
///
/// Not thread-safe: the client uses it only on its serial work queue. Writes are
/// coalesced, so many pushes in a row cause one file write.
final class PersistentQueue<T: Codable> {
    private var items: [T] = []
    private var loaded = false
    private var writeScheduled = false
    private let fileURL: URL?
    private let maxSize: Int
    private let workQueue: DispatchQueue
    private let onError: (Error) -> Void

    init(fileURL: URL?, maxSize: Int, workQueue: DispatchQueue, onError: @escaping (Error) -> Void = { _ in }) {
        self.fileURL = fileURL
        self.maxSize = max(1, maxSize)
        self.workQueue = workQueue
        self.onError = onError
    }

    var count: Int { items.count }

    /// Loads items saved by an earlier launch, ahead of anything queued since.
    func load() {
        guard !loaded else { return }
        loaded = true
        guard let fileURL = fileURL, FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let saved = try JSONDecoder().decode([T].self, from: Data(contentsOf: fileURL))
            items = Array((saved + items).suffix(maxSize))
        } catch {
            onError(error)
            // A corrupt file would otherwise fail every launch.
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    func push(_ item: T) {
        items.append(item)
        if items.count > maxSize { items.removeFirst(items.count - maxSize) }
        scheduleWrite()
    }

    func peek(_ count: Int) -> [T] {
        Array(items.prefix(count))
    }

    /// Removes the first `count` items (the ones a `peek` returned).
    func drop(_ count: Int) {
        guard count > 0 else { return }
        items.removeFirst(min(count, items.count))
        scheduleWrite()
    }

    /// Replaces the first item (used to retry an oversized one without bodies).
    func replaceFirst(_ item: T) {
        guard !items.isEmpty else { return }
        items[0] = item
        scheduleWrite()
    }

    func persistNow() {
        writeScheduled = false
        guard let fileURL = fileURL else { return }
        // Never overwrite what an earlier launch saved before it has been read.
        load()
        do {
            if items.isEmpty {
                if FileManager.default.fileExists(atPath: fileURL.path) { try FileManager.default.removeItem(at: fileURL) }
            } else {
                try JSONEncoder().encode(items).write(to: fileURL, options: .atomic)
            }
        } catch {
            onError(error)
        }
    }

    private func scheduleWrite() {
        guard fileURL != nil, !writeScheduled else { return }
        writeScheduled = true
        workQueue.async { [weak self] in
            guard let self = self, self.writeScheduled else { return }
            self.persistNow()
        }
    }
}
