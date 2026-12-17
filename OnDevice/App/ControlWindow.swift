@preconcurrency import BackgroundTasks
import Foundation

/// Only enable Muse after iOS approves a finite, user-started foreground continuation.
@MainActor final class ControlWindow {
    private var id: String?
    private var job: BGContinuedProcessingTask?
    private var timer: Task<Void, Never>?
    private var deadline: ContinuousClock.Instant?
    var active: Bool { job != nil && ContinuousClock.now < (deadline ?? .now) }

    func begin(tick: @escaping (Int) -> Void, ended: @escaping (String) -> Void) {
        guard id == nil, let bundle = Bundle.main.bundleIdentifier else { return }
        let name = bundle + ".musedive." + UUID().uuidString
        id = name
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: name, using: .main) { [weak self] received in
            MainActor.assumeIsolated {
                guard let self, self.id == name, let job = received as? BGContinuedProcessingTask else {
                    received.setTaskCompleted(success: false)
                    return
                }
                self.job = job
                self.timer?.cancel()
                self.deadline = .now + .seconds(120)
                job.expirationHandler = { [weak self] in
                    Task { @MainActor in
                        if self?.id == name { ended("iOS が操作時間を終了しました") }
                    }
                }
                job.progress.totalUnitCount = 120
                self.timer = Task { [weak self] in
                    for seconds in (1...120).reversed() {
                        guard let self, self.id == name, !Task.isCancelled else { return }
                        if !self.active { break }
                        job.progress.completedUnitCount = Int64(120 - seconds)
                        tick(seconds)
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    }
                    if self?.id == name { ended("操作時間が終了しました") }
                }
            }
        }
        guard registered else { ended("バックグラウンド処理を登録できませんでした"); return }
        let request = BGContinuedProcessingTaskRequest(identifier: name, title: "MuseDive Local",
                                                      subtitle: "Muse が画面を読み取り、操作できます")
        request.strategy = .fail
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            if self?.id == name, self?.job == nil { ended("iOS が操作を開始できませんでした") }
        }
        Task { [weak self] in
            do {
                try await BGTaskScheduler.shared.submitTaskRequest(request)
                if self?.id != name { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: name) }
            } catch {
                if self?.id == name { ended("iOS がバックグラウンド処理を許可しませんでした") }
            }
        }
    }

    func finish() {
        timer?.cancel()
        timer = nil
        deadline = nil
        if let job {
            job.expirationHandler = nil
            job.setTaskCompleted(success: true)
        } else if let id {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
        }
        job = nil
        id = nil
    }
}
