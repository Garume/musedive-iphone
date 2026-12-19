import AppIntents

struct AskMuseDiveIntent: AppIntent {
    static var title: LocalizedStringResource = "MuseDive に依頼する"
    static var description = IntentDescription("MuseDive を開いて接続を準備し、依頼を開始します。画面を設定済みの AI に送信して操作します。")
    static var openAppWhenRun = true
    @Parameter(title: "依頼する内容") var request: String
    static var parameterSummary: some ParameterSummary { Summary("MuseDive に \(\.$request) を依頼") }

    @MainActor func perform() async throws -> some IntentResult {
        TaskCoordinator.shared.receiveShortcut(request)
        return .result()
    }
}

struct StopMuseDiveIntent: AppIntent {
    static var title: LocalizedStringResource = "MuseDive の依頼を停止"
    static var openAppWhenRun = false
    @MainActor func perform() async throws -> some IntentResult {
        TaskCoordinator.shared.finishTask("ショートカットから依頼を停止しました。")
        return .result()
    }
}

struct MuseDiveShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AskMuseDiveIntent(), phrases: ["\(.applicationName) に依頼する"], shortTitle: "依頼する", systemImageName: "text.bubble")
        AppShortcut(intent: StopMuseDiveIntent(), phrases: ["\(.applicationName) の操作を止める"], shortTitle: "依頼を停止", systemImageName: "stop.circle")
    }
}
