import Foundation

/// Every export has an explicit, authorized base directory. The logo subfolder
/// is idempotent and identical for photographs and video screenshots.
enum ExportDestination {
    static func logoFolder(in base: URL) -> URL {
        let folder=base.standardizedFileURL
        return folder.lastPathComponent.caseInsensitiveCompare("logo") == .orderedSame
            ? folder : folder.appendingPathComponent("logo",isDirectory:true)
    }
    static func same(_ a: URL,_ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath() == b.standardizedFileURL.resolvingSymlinksInPath()
    }
    static func covers(grant: URL,target: URL) -> Bool {
        let g=grant.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let t=target.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return t.count>=g.count && Array(t.prefix(g.count))==g
    }
    static func sourceFolders(videos:[VideoItem]) throws -> [VideoItem.ID:URL] {
        var result:[VideoItem.ID:URL]=[:]
        for video in videos where result[video.id]==nil {
            var bookmark=video.bookmark
            result[video.id]=try bookmark.resolve().deletingLastPathComponent().standardizedFileURL
        }
        return result
    }
}
