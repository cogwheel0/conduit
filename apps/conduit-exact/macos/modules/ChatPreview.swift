import Darwin
import Foundation

struct ChatPreview {
    private let url: URL
    private let handle: FileHandle

    init(download: URL, target: URL) throws {
        handle = try FileHandle(forReadingFrom: download)
        // A second window can start while the first still displays a photo.
        guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        try FileManager.default.moveItem(at: download, to: target)
        url = target
    }

    func close() {
        unlink(url.path)
        try? handle.close()
    }

    static func removeAbandoned(in directory: URL) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
        ) else { return }
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            guard name.hasPrefix("view-"), UUID(uuidString: String(name.dropFirst(5))) != nil,
                  ["jpg", "png", "gif", "webp", "bmp"].contains(file.pathExtension),
                  let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  info.isRegularFile == true, info.isSymbolicLink == false else { continue }
            let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK)
            guard descriptor >= 0 else { continue }
            defer { Darwin.close(descriptor) }
            unlink(file.path)
        }
    }
}
