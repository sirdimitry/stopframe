import Foundation

enum ExportEvent: Sendable {
    case progress(done: Int,total: Int)
    case failure(String)
    case finished(destinationFolders: [URL])
}
actor BatchExporter {
    func run(candidates: [(candidate: FrameCandidate,video: VideoItem)],settings: Settings,destinationFolder: URL,createLogoSubfolder: Bool = true) -> AsyncStream<ExportEvent> {
        let folders=Dictionary(candidates.map{($0.video.id,destinationFolder)},uniquingKeysWith:{a,_ in a})
        return run(candidates:candidates,settings:settings,destinationFolders:folders,createLogoSubfolder:createLogoSubfolder)
    }
    func run(candidates: [(candidate: FrameCandidate,video: VideoItem)],settings: Settings,destinationFolders: [VideoItem.ID:URL],createLogoSubfolder: Bool = true) -> AsyncStream<ExportEvent> {
        AsyncStream { continuation in
            let task = Task {
                var done = 0
                var written:[URL]=[]
                for (candidate,video) in candidates {
                    if Task.isCancelled { break }
                    do {
                        guard let base=destinationFolders[video.id] else {throw FrameExportError.writeFailed}
                        let output=try await FrameExporter.export(candidate:candidate,video:video,settings:settings,destinationFolder:base,createLogoSubfolder:createLogoSubfolder)
                        let folder=output.deletingLastPathComponent().standardizedFileURL
                        if !written.contains(folder){written.append(folder)}
                    } catch is CancellationError { break }
                    catch { continuation.yield(.failure("\(video.fileName): \(error.localizedDescription)")) }
                    done += 1
                    continuation.yield(.progress(done:done,total:candidates.count))
                }
                if !Task.isCancelled { continuation.yield(.finished(destinationFolders:written)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
