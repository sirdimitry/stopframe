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
                    Menu {
                        Button("Рядом с исходниками") { startExport() }
                        Button("Выбрать другую папку…") { startExport(chooseDestination:true) }
                    } label: {
                        Text("Экспортировать \(appState.frameCandidates.filter(\.included).count) кадров")
                    } primaryAction: { startExport() }
                    .buttonStyle(.primary).disabled(isExporting || appState.frameCandidates.filter(\.included).isEmpty)
                    .help("По умолчанию в logo рядом с исходниками. Стрелка — выбрать другую папку.")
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
    private func chooseFolder(title: String,at url: URL?) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = "Сохранить в logo"; panel.message = title; panel.directoryURL = url
        return panel.runModal() == .OK ? panel.url : nil
    }
    private func startExport(chooseDestination:Bool=false) {
        guard !isExporting else {return}
        // Snapshot only the already imported items. Import may keep running.
        let sourceByID = Dictionary(appState.videos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pairs=appState.frameCandidates.filter(\.included).compactMap{c in sourceByID[c.videoID].map{(candidate:c,video:$0)}}
        guard !pairs.isEmpty else{return}
        let sourceFolders:[VideoItem.ID:URL]
        do {sourceFolders=try ExportDestination.sourceFolders(videos:pairs.map(\.video))}
        catch {appState.message="Не удалось определить исходную папку. Добавьте недоступные файлы заново.";return}
        var bases:[URL]=[]
        for pair in pairs {if let source=sourceFolders[pair.video.id],!bases.contains(where:{ExportDestination.same($0,source)}){bases.append(source)}}
        guard let first=bases.first else{return}
        var destinations=sourceFolders
        var active:[URL]=[]
        var committed=false
        defer {if !committed {active.forEach{$0.stopAccessingSecurityScopedResource()}}}
        var bookmarks=appState.settingsStore.settings.exportFolderGrants ?? []
        func remember(_ url:URL) {
            guard let mark=try? SecureBookmark(url:url) else{return}
            bookmarks.removeAll{var old=$0;guard let path=try? old.resolve() else{return true};return ExportDestination.same(path,url)}
            bookmarks.append(mark);if bookmarks.count>24{bookmarks=Array(bookmarks.suffix(24))}
        }
        func activate(_ url:URL) -> Bool {
            if active.contains(where:{ExportDestination.same($0,url)}){return true}
            guard url.startAccessingSecurityScopedResource() else{return false}
            active.append(url);return true
        }
        func existingGrant(for target:URL)->Bool {
            if active.contains(where:{ExportDestination.covers(grant:$0,target:target)}){return true}
            var stored=bookmarks
            if let original=appState.settingsStore.settings.lastVideoFolder{stored.append(original)}
            for var mark in stored.reversed() {
                guard let url=try? mark.resolve(),ExportDestination.covers(grant:url,target:target) else{continue}
                if activate(url){return true}
            }
            return false
        }
        func chooseCommon(start:URL)->URL? {
            guard let chosen=chooseFolder(title:"Внутри выбранной папки будет создана папка logo. Можно выбрать исходную или любую другую папку.",at:start) else{return nil}
            _=activate(chosen);remember(chosen);return chosen
        }
        if chooseDestination {
            guard let chosen=chooseCommon(start:first) else{return}
            destinations=Dictionary(pairs.map{($0.video.id,chosen)},uniquingKeysWith:{a,_ in a})
        } else if bases.count==1 && !existingGrant(for:first) {
            // File-level grants do not grant writes to sibling files. The panel
            // starts in the actual source folder, and any deliberate override
            // applies consistently to BOTH photos and video frames.
            guard let chosen=chooseCommon(start:first) else{return}
            destinations=Dictionary(pairs.map{($0.video.id,chosen)},uniquingKeysWith:{a,_ in a})
        } else {
            for base in bases where !existingGrant(for:base) {
                guard let chosen=chooseFolder(title:"Разрешите сохранение в logo рядом с исходниками: выберите «\(base.lastPathComponent)». Для общей папки используйте «Выбрать другую папку…».",at:base) else{return}
                guard ExportDestination.same(chosen,base) else{appState.message="Экспорт не начат: для каждой исходной папки нужен отдельный доступ. Выберите общую папку через меню экспорта.";return}
                _=activate(chosen);remember(chosen)
            }
        }
        appState.settingsStore.settings.exportFolderGrants=bookmarks
        isExporting=true;exportDone=0;exportTotal=pairs.count;exportErrors=[]
        let settings=appState.settingsStore.settings,scopes=active,resolved=destinations
        committed=true
        exportTask=Task {
            defer{scopes.forEach{$0.stopAccessingSecurityScopedResource()}}
            let exporter=BatchExporter();let stream=await exporter.run(candidates:pairs,settings:settings,destinationFolders:resolved)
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
            let locations=written.count==1 ? " Папка: \(written[0].path)" : written.isEmpty ? "" : " Сохранено в \(written.count) папок logo рядом с исходниками."
            appState.message=Task.isCancelled ? "Экспорт остановлен. Уже сохранённые файлы остались на диске." : "Экспорт завершён: \(exportDone-exportErrors.count) из \(exportTotal)."+locations+(exportErrors.isEmpty ? "" : " Ошибки: "+exportErrors.joined(separator:"; "))
            if !Task.isCancelled,let folder=written.first{NSWorkspace.shared.open(folder)}
        }
    }
}
