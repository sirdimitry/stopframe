import Foundation
import Observation

@Observable @MainActor
final class AppState {
    let settingsStore = SettingsStore()
    var videos: [VideoItem] = []
    var frameCandidates: [FrameCandidate] = []
    var sessionID = UUID()
    var message = ""
    var isImporting = false
    var importDone = 0
    var importTotal = 0
    var importTask: Task<Void, Never>?
    var autoPickTask: Task<Void, Never>?
    var isAnalyzing = false
    var analysisDone = 0
    var analysisTotal = 0
    var analysisStatus = ""

    init() {
        if let project = ProjectStore.load() {
            videos = project.videos
            frameCandidates = project.frameCandidates
        }
    }
    var videoSources: [VideoItem] { videos.filter { !$0.isPhoto } }
    func saveProject() { ProjectStore.save(ProjectDocument(videos: videos, frameCandidates: frameCandidates)) }
    func markers(for videoID: UUID) -> [FrameCandidate] { frameCandidates.filter { $0.videoID == videoID && $0.included } }

    func placement(for source: VideoItem, side: LogoSide = .left) -> LogoPlacement {
        let aspect = source.logoAspect
        let key = LogoSlotKey.resolve(aspect: aspect, orientation: source.orientation, side: side)
        let slot = settingsStore.settings.logoSlots[key.stringValue] ?? LogoSlot()
        return LogoPlacement(slotKey: key, offsetX: slot.offsetX, offsetY: slot.offsetY, scale: slot.scale)
    }
    func captureManualFrame(video: VideoItem, timestampSeconds: Double, frameIndex: Int) {
        guard !frameCandidates.contains(where: { $0.videoID == video.id && $0.frameIndex == frameIndex && $0.included }) else { return }
        frameCandidates.append(FrameCandidate(videoID: video.id, frameIndex: frameIndex,
            timestampSeconds: timestampSeconds, origin: .manual, logoPlacement: placement(for: video)))
    }
    func addVideoFile(url: URL) async { await importFiles([url]) }
    func addVideoFolder(url: URL) async {
        guard !isImporting else { return }
        stopAnalysis()
        sessionID = UUID()
        videos.removeAll()
        frameCandidates.removeAll()
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        settingsStore.settings.lastVideoFolder = try? SecureBookmark(url: url)
        await importFiles([url])
    }
    nonisolated static func supports(_ url: URL) -> Bool { VideoFileType.isVideoFile(url) || PhotoSource.extensions.contains(url.pathExtension.lowercased()) }

    func importFiles(_ urls: [URL]) async {
        guard !isImporting else { return }
        let generation = sessionID
        isImporting = true
        importDone = 0
        importTotal = urls.count
        defer { if sessionID == generation { isImporting = false } }

        // Resolving a security-scoped bookmark is an expensive system RPC.
        // Resolve existing entries ONCE, off the main actor. All additions to
        // this batch then use an O(1) standardized-URL set.
        let existing = videos.map(\.bookmark)
        var paths = await Task.detached {
            Set(existing.compactMap { original -> URL? in
                var bookmark = original
                return try? bookmark.resolve().standardizedFileURL
            })
        }.value
        guard generation == sessionID, !Task.isCancelled else { return }
        await importBatch(urls, paths: &paths, generation: generation)
    }

    private func importBatch(_ urls: [URL], paths: inout Set<URL>, generation: UUID) async {
        for url in urls {
            guard !Task.isCancelled, generation == sessionID else { break }
            defer { if generation == sessionID { importDone += 1 } }
            let granted = url.startAccessingSecurityScopedResource()
            defer { if granted { url.stopAccessingSecurityScopedResource() } }
            let isDirectory = await Task.detached {
                (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            }.value
            guard generation == sessionID, !Task.isCancelled else { break }
            if isDirectory {
                let found = await Task.detached {
                    FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])?
                        .allObjects.compactMap { $0 as? URL }.filter { Self.supports($0) }.sorted { $0.path < $1.path } ?? []
                }.value
                guard generation == sessionID, !Task.isCancelled else { break }
                importTotal += found.count
                await importBatch(found, paths: &paths, generation: generation)
                continue
            }
            let path = url.standardizedFileURL
            guard Self.supports(url), !paths.contains(path) else { continue }
            do {
                let item: VideoItem
                if PhotoSource.extensions.contains(url.pathExtension.lowercased()) {
                    item = try await Task.detached {
                        let bookmark = try SecureBookmark(url: url)
                        let size = try PhotoSource.size(url: url)
                        let width = Int(size.width), height = Int(size.height)
                        return VideoItem(bookmark: bookmark, fileName: url.lastPathComponent, width: width, height: height, durationSeconds: 0, fps: 0, aspect: AspectClass.classify(width: width, height: height))
                    }.value
                } else {
                    let bookmark = try await Task.detached { try SecureBookmark(url: url) }.value
                    let p = try await VideoProbe.probe(url: url)
                    item = VideoItem(bookmark: bookmark, fileName: url.lastPathComponent, width: p.width, height: p.height, durationSeconds: p.durationSeconds, fps: p.fps, aspect: AspectClass.classify(width: p.width, height: p.height))
                }
                guard generation == sessionID, !Task.isCancelled else { break }
                paths.insert(path)
                videos.append(item)
                if item.isPhoto {
                    frameCandidates.append(FrameCandidate(videoID: item.id, frameIndex: 0, timestampSeconds: 0, origin: .photo, logoPlacement: placement(for: item)))
                }
            } catch {
                guard generation == sessionID, !Task.isCancelled else { break }
                message = "Не удалось открыть «\(url.lastPathComponent)»: \(error.localizedDescription). Проверьте файл или выберите другой формат."
                await StopFrameLogger.shared.error("import", message)
            }
        }
    }
    func removeVideos(ids: Set<UUID>) {
        stopAnalysis()
        videos.removeAll { ids.contains($0.id) }
        frameCandidates.removeAll { ids.contains($0.videoID) }
    }
    func stopAnalysis() { autoPickTask?.cancel(); autoPickTask = nil; isAnalyzing = false }
    func startAnalysis(count: Int) {
        guard !isAnalyzing, !videoSources.isEmpty else { return }
        let sources = videoSources
        let generation = sessionID
        isAnalyzing = true
        analysisDone = 0; analysisTotal = sources.count
        analysisStatus = "Подготовка анализа…"
        let settings = settingsStore.settings
        autoPickTask = Task {
            let engine = AutoPickEngine()
            var found = 0
            let stream = await engine.run(videos: sources, targetCount: count, settings: settings)
            for await event in stream {
                guard !Task.isCancelled, generation == sessionID else { break }
                switch event {
                case .progress(let done, let total): analysisDone = done; analysisTotal = total
                case .status(let text): analysisStatus = text
                case .warning(let text): message = text
                case .videoCompleted(let video, let candidates):
                    guard videos.contains(where: { $0.id == video.id }) else { continue }
                    frameCandidates.removeAll { $0.videoID == video.id && $0.origin == .auto }
                    frameCandidates.append(contentsOf: candidates)
                    found += candidates.count
                }
            }
            if generation == sessionID, !Task.isCancelled {
                isAnalyzing = false
                analysisStatus = "Готово: обработано \(analysisDone) из \(analysisTotal), найдено \(found) кадров. Результат в разделе «Кадры и экспорт»."
            }
        }
    }
}
