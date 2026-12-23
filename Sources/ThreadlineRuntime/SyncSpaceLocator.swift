import ConversationCore
import Foundation

/// Finds the sync space a person means when they pick its parent folder, which
/// is where the system panel opens.
public enum SyncSpaceLocator {
    /// The folder itself, or its only child that is a Threadline sync space.
    public static func existingSpace(at folderURL: URL) -> URL? {
        if isSpace(folderURL) { return folderURL }
        // Looking inside an arbitrary cloud folder can start a download, so
        // only folders named after the app are inspected.
        let children = (try? FileManager.default.contentsOfDirectory(
            at: folderURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        let spaces = children.filter {
            $0.lastPathComponent.localizedCaseInsensitiveContains("threadline") && isSpace($0)
        }
        return spaces.count == 1 ? spaces[0] : nil
    }

    private static func isSpace(_ url: URL) -> Bool {
        let manifest = url.appending(path: FolderSyncManifest.fileName, directoryHint: .notDirectory)
        let folder = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let file = try? manifest.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return folder?.isDirectory == true && folder?.isSymbolicLink != true
            && file?.isRegularFile == true && file?.isSymbolicLink != true
    }
}
