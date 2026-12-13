import Foundation

internal enum OverlayRendererAssets {
    static let directoryName = "OverlayRenderer"

    static func directoryURL() -> URL? {
        for candidate in candidateDirectories() {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory), isDirectory.boolValue {
                return candidate
            }
        }
        return nil
    }

    static func runtimeHTMLURL() -> URL? {
        resourceURL(named: "runtime.html")
    }

    static func previewHTMLURL() -> URL? {
        resourceURL(named: "preview.html")
    }

    static func overlayCoreURL() -> URL? {
        resourceURL(named: "overlay-core.js")
    }

    static func previewStylesheetURL() -> URL? {
        resourceURL(named: "overlay-preview.css")
    }

    private static func resourceURL(named name: String) -> URL? {
        directoryURL()?.appendingPathComponent(name)
    }

    private static func candidateDirectories() -> [URL] {
        let workingDirectory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let bundleResource = Bundle.main.resourceURL?.appendingPathComponent(directoryName)
        let environmentResource = ProcessInfo.processInfo.environment["WHISPERTYPE_RENDERER_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }

        return [
            bundleResource,
            environmentResource,
            workingDirectory.appendingPathComponent("Resources/\(directoryName)"),
        ].compactMap { $0 }
    }
}
