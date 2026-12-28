import AppKit

/// `brix .` in any terminal, and folders and files handed to Brix from outside.
@MainActor
extension AppStore {
    func openFromOutside(_ url: URL) {
        guard url.isFileURL else { return }
        AppDelegate.bringToFront()
        let url = url.resolvingSymlinksInPath().standardizedFileURL
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { toast(.error, "\(url.lastPathComponent) isn't there"); return }
        func path(_ p: Project) -> String { p.url.resolvingSymlinksInPath().standardizedFileURL.path }
        if isFolder.boolValue {
            if let p = library.projects.first(where: { !$0.isSample && path($0) == url.path }) { openProject(p.id); return }
            guard !["/", NSHomeDirectory()].contains(url.path) else { toast(.error, "That's too big for a project", detail: "Open a folder inside it instead."); return }
            openProject(addProject(Self.detect(url: url), pinned: false, preset: .code, hosts: [], databases: [], docker: []).id)
            return
        }
        guard let p = library.projects.filter({ !$0.isSample && url.path.hasPrefix(path($0) + "/") }).max(by: { path($0).count < path($1).count }) else {
            toast(.error, "\(url.lastPathComponent) isn't in a project", detail: "Open its folder first: brix \((url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)")
            return
        }
        openProject(p.id)
        workspace(for: p.id).open(String(url.path.dropFirst(path(p).count + 1)))
    }

    nonisolated static let commandMark = "# Installed by Brix"

    nonisolated static func commandScript(app: String) -> String {
        """
        #!/bin/sh
        \(commandMark): opens a folder (or a file in one) in Brix.
        for f in "${@:-.}"; do
          [ -e "$f" ] || { echo "brix: $f: no such file or folder" >&2; exit 1; }
        done
        exec open -a \(ProcessRunner.shellQuote(app)) "${@:-.}"

        """
    }

    /// Puts `brix` in the first folder terminals look in that Brix may write to.
    func installCommand() {
        let name = Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true ? "brix-dev" : "brix", fm = FileManager.default
        let onPath = Set(ProcessRunner.searchPath.split(separator: ":").map(String.init))
        guard let dir = ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin"].first(where: { onPath.contains($0) && fm.isWritableFile(atPath: $0) }) else {
            toast(.error, "No folder to put the command in", detail: "Brix can't write to /opt/homebrew/bin, /usr/local/bin or ~/.local/bin.")
            return
        }
        let file = dir + "/" + name
        // Another tool's command by that name is left alone.
        if (try? fm.attributesOfItem(atPath: file)) != nil, (try? String(contentsOfFile: file, encoding: .utf8))?.contains(Self.commandMark) != true {
            toast(.error, "There's already a “\(name)” command", detail: "\(file) isn't from Brix, so it was left alone.")
            return
        }
        do {
            try Self.commandScript(app: Bundle.main.bundlePath).write(toFile: file, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
            toast(.success, "“\(name)” is ready", detail: "Type \(name) . in any terminal to open that folder. It's in \(dir).")
        } catch { toast(.error, "Couldn't install the command", detail: error.localizedDescription) }
    }
}
