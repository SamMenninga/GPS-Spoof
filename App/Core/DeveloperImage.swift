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
    static func prepare(kind: String) async throws -> URL {
        let cryptex = kind == "cryptex"
        let remote = source.appending(path: cryptex ? "Xcode_iOS_DDI_Cryptex" : "Xcode_iOS_DDI_Personalized")
        var names = ["BuildManifest.plist", "Image.dmg.trustcache", "Image.dmg"]
        if cryptex {
            names += ["Image.dmg.cryptex_info", "Image.dmg.root_hash"]
        }

        let folder = folder(kind)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in names {
            let target = folder.appending(path: name)
            guard !files.fileExists(atPath: target.path) else { continue }
            let (file, response) = try await URLSession.shared.download(from: remote.appending(path: name))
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
