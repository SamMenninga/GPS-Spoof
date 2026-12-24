import Foundation

/// Apple's developer disk image, which contains the location simulation service.
/// It is signed for this device by Apple before the phone accepts it.
enum DeveloperImage {
    private static let source = URL(
        string: "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/"
    )!

    private static func folder(_ kind: String) -> URL {
        Storage.folder.appending(path: "image-\(kind)", directoryHint: .isDirectory)
    }

    /// Returns the folder with the files, downloading what is missing (about 20 MB).
    static func prepare(
        kind: String, progress: @escaping @MainActor (Double) -> Void
    ) async throws -> URL {
        let cryptex = kind == "cryptex"
        let remote = source.appending(path: cryptex ? "Xcode_iOS_DDI_Cryptex" : "Xcode_iOS_DDI_Personalized")
        var names = ["BuildManifest.plist", "Image.dmg.trustcache", "Image.dmg"]
        if cryptex {
            names += ["Image.dmg.cryptex_info", "Image.dmg.root_hash"]
        }

        let folder = folder(kind)
        let files = FileManager.default
        // The defaults would let a stalled download wait for days.
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 20
        settings.timeoutIntervalForResource = 300
        let session = URLSession(configuration: settings)
        defer { session.finishTasksAndInvalidate() }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in names {
            let target = folder.appending(path: name)
            guard !files.fileExists(atPath: target.path) else { continue }
            // Only the image itself is big enough to be worth showing.
            let watcher = name == "Image.dmg" ? DownloadWatcher(progress) : nil
            defer { watcher?.stop() }
            let (file, response) = try await session.download(from: remote.appending(path: name), delegate: watcher)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw CoreError(code: "image", message: "The developer image could not be downloaded.")
            }
            try files.moveItem(at: file, to: target)
        }
        return folder
    }

    /// After a failed load the next attempt starts from a clean download.
    static func discard(kind: String) {
        try? FileManager.default.removeItem(at: folder(kind))
    }
}

/// Reports how much of one download has arrived.
private final class DownloadWatcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: @MainActor (Double) -> Void
    private var polling: Task<Void, Never>?

    init(_ report: @escaping @MainActor (Double) -> Void) {
        self.report = report
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        polling = Task { @MainActor [report] in
            while !Task.isCancelled, task.state != .completed {
                let expected = task.countOfBytesExpectedToReceive
                if expected > 0 { report(Double(task.countOfBytesReceived) / Double(expected)) }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    func stop() {
        polling?.cancel()
    }
}
