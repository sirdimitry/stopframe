import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum AppTab: Hashable { case setup,timeline,screenshots }

struct RootView: View {
    @Environment(AppState.self) private var appState
    @State private var selectedTab: AppTab = .setup
    @State private var isExporting = false
    @State private var exportDone = 0
    @State private var exportTotal = 0
    @State private var exportTask: Task<Void,Never>?
    @State private var dropTarget = false
    @State private var exportErrors: [String] = []
    @State private var didRevealImport = false
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "viewfinder").font(.title2).foregroundStyle(Palette.accent)
                Text("StopFrame").font(.title3.bold())
                Text("\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0") · Native").font(.caption).foregroundStyle(Palette.textSecondary)
                Spacer()
                if appState.isImporting {
                    HStack(spacing: 8) {
                        ProgressView(value: Double(appState.importDone), total: Double(max(1, appState.importTotal))).frame(width: 80)
                        Text("Загрузка \(appState.importDone)/\(appState.importTotal)").monospacedDigit()
                        Button { appState.importTask?.cancel() } label: { Image(systemName: "xmark.circle") }
                            .buttonStyle(.plain).help("Остановить загрузку; прочитанные файлы останутся")
                    }.font(.caption).foregroundStyle(Palette.textSecondary)
                }
                Text("\(appState.videos.count) файлов · \(appState.frameCandidates.filter(\.included).count) кадров")
                    .font(.caption).foregroundStyle(Palette.textSecondary)
            }.padding(.horizontal,24).padding(.vertical,14).background(Palette.bgSurface)
            TabView(selection: $selectedTab) {
                SetupView().tabItem { Label("1. Файлы и отбор",systemImage: "folder") }.tag(AppTab.setup)
                TimelineView(isActive: selectedTab == .timeline).tabItem { Label("2. Временная шкала",systemImage: "film") }.tag(AppTab.timeline)
                ScreenshotsView().tabItem { Label("3. Кадры и экспорт",systemImage: "photo.on.rectangle") }.tag(AppTab.screenshots)
            }
            if !appState.message.isEmpty {
                HStack(alignment: .top) {
                    Image(systemName: "info.circle")
                    Text(appState.message).font(.callout).textSelection(.enabled)
                    Spacer()
                    Button { appState.message = "" } label: { Image(systemName: "xmark") }.accessibilityLabel("Скрыть сообщение")
                }.padding(12).background(Palette.bgElevated)
            }
            if selectedTab == .screenshots {
                Divider()
                HStack {
                    Text("PNG / JPEG · исходное разрешение · оригиналы сохраняются").font(.caption).foregroundStyle(Palette.textSecondary)
                    Spacer()
                    Button { startExport() } label: {
                        Text("Экспортировать \(appState.frameCandidates.filter(\.included).count) кадров")
                    }
                    .buttonStyle(.primary).disabled(isExporting || appState.frameCandidates.filter(\.included).isEmpty)
                    .help("Выбрать одну папку для всей пачки кадров.")
                }.padding(16).background(Palette.bgSurface)
            }
        }
        .frame(minWidth: 1100,minHeight: 720).background(Palette.bgApp).stopFrameTheme()
        .overlay { if dropTarget { RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.accent,lineWidth: 3).allowsHitTesting(false) } }
        .onDrop(of: [UTType.fileURL.identifier],isTargeted: $dropTarget) { providers in
            guard !isExporting, !appState.isImporting else { return false }
            appState.importTask = Task {
                var urls: [URL] = []
                for provider in providers {
                    let url: URL? = await withCheckedContinuation { continuation in
                        _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data,_ in
                            continuation.resume(returning: data.flatMap { URL(dataRepresentation: $0,relativeTo: nil) })
                        }
                    }
                    if let url { urls.append(url) }
                }
                await appState.importFiles(urls)
            }
            return true
        }
        .sheet(isPresented: $isExporting) { ExportProgressView(done: exportDone,total: exportTotal,onCancel: { exportTask?.cancel() }) }
        .onChange(of: appState.isImporting) { _, importing in
            if importing { didRevealImport = false }
            else if !didRevealImport, !appState.videos.isEmpty, appState.videoSources.isEmpty { selectedTab = .screenshots }
        }
        .onChange(of: appState.frameCandidates.count) { _, count in
            if appState.isImporting, !didRevealImport, count > 0, appState.videoSources.isEmpty, selectedTab == .setup {
                didRevealImport = true
                selectedTab = .screenshots
            }
        }
    }
    private func chooseFolder(at url: URL?) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Сохранить сюда"
        panel.message = "Выберите одну папку для всех кадров. Файлы сохранятся непосредственно в неё."
        panel.directoryURL = url
        return panel.runModal() == .OK ? panel.url : nil
    }
    private func startExport() {
        guard !isExporting else {return}
        // Snapshot completed imports; a running import can continue independently.
        let sourceByID = Dictionary(appState.videos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pairs = appState.frameCandidates.filter(\.included).compactMap { c in
            sourceByID[c.videoID].map { (candidate: c, video: $0) }
        }
        guard !pairs.isEmpty else {return}

        // A remembered destination supplies the starting location, never
        // silently redirects the current batch. The user picks exactly one
        // authorized directory; source-folder write access is not required.
        var last = appState.settingsStore.settings.lastExportFolder
        let previous = try? last?.resolve()
        let previousScope = previous?.startAccessingSecurityScopedResource() ?? false
        defer { if previousScope { previous?.stopAccessingSecurityScopedResource() } }
        var firstBookmark = pairs[0].video.bookmark
        let start = previous ?? (try? firstBookmark.resolve().deletingLastPathComponent())
        guard let chosen = chooseFolder(at: start) else {return}
        let scoped = chosen.startAccessingSecurityScopedResource()
        if let bookmark = try? SecureBookmark(url: chosen) {
            appState.settingsStore.settings.lastExportFolder = bookmark
        }
        isExporting=true;exportDone=0;exportTotal=pairs.count;exportErrors=[]
        let settings=appState.settingsStore.settings
        exportTask=Task {
            defer { if scoped { chosen.stopAccessingSecurityScopedResource() } }
            let exporter=BatchExporter()
            let stream=await exporter.run(candidates:pairs,settings:settings,destinationFolder:chosen,createLogoSubfolder:false)
            var written:[URL]=[]
            for await event in stream {
                if Task.isCancelled{break}
                switch event {
                case .progress(let done,let total):exportDone=done;exportTotal=total
                case .failure(let error):exportErrors.append(error)
                case .finished(let folders):written=folders
                }
            }
            isExporting=false
            let locations=written.count==1 ? " Папка: \(written[0].path)" : written.isEmpty ? "" : " Сохранено в \(written.count) папок."
            appState.message=Task.isCancelled ? "Экспорт остановлен. Уже сохранённые файлы остались на диске." : "Экспорт завершён: \(exportDone-exportErrors.count) из \(exportTotal)."+locations+(exportErrors.isEmpty ? "" : " Ошибки: "+exportErrors.joined(separator:"; "))
            if !Task.isCancelled,let folder=written.first{NSWorkspace.shared.open(folder)}
        }
    }
}
