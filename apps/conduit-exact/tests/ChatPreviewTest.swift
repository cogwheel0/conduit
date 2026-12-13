import Foundation

@main
enum ChatPreviewTest {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        func picture() -> URL { root.appendingPathComponent("view-\(UUID().uuidString).jpg") }
        let live = picture(), stale = picture(), link = picture()
        let other = root.appendingPathComponent("view-other.jpg")
        let source = root.appendingPathComponent("download")
        for url in [source, stale, other] { try Data([1]).write(to: url) }
        try fm.createSymbolicLink(at: link, withDestinationURL: other)
        let preview = try ChatPreview(download: source, target: live)
        withExtendedLifetime(preview) {
            ChatPreview.removeAbandoned(in: root)
            precondition(fm.fileExists(atPath: live.path))
            precondition(!fm.fileExists(atPath: stale.path))
            precondition(fm.fileExists(atPath: other.path))
            precondition(fm.fileExists(atPath: link.path))
        }
        preview.close()
        precondition(!fm.fileExists(atPath: live.path))
    }
}
