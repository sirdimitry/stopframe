import SwiftUI

struct ExportSettingsView: View {
    @Environment(AppState.self) private var appState
    var body: some View {
        @Bindable var store = appState.settingsStore
        Form {
            Section("Имя файла") {
                TextField("Префикс",text: $store.settings.exportPrefix)
                Picker("Положение",selection: $store.settings.prefixBeforeName) {
                    Text("Перед именем").tag(true); Text("После имени").tag(false)
                }
            }
            Section("Изображение") {
                Picker("Формат",selection: $store.settings.exportFormat) {
                    ForEach(ExportFormat.allCases,id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                if store.settings.exportFormat == .jpeg {
                    Stepper("Качество JPEG: \(store.settings.jpegQuality)",value: $store.settings.jpegQuality,in: 1...100)
                }
            }
            Text("Кадры и фото → подпапка logo рядом с исходниками или в указанной папке. Уже выбранная logo не дублируется. Оригиналы и существующие файлы не перезаписываются.")
                .font(.caption).foregroundStyle(Palette.textSecondary)
        }.formStyle(.grouped).frame(width: 370,height: 330)
    }
}
