@preconcurrency import BackgroundTasks
import Foundation
import UIKit

/// Only enable Muse after iOS approves a finite, user-started foreground continuation.
@MainActor final class ExecutionLease {
    private var id: String?
    private var job: BGContinuedProcessingTask?
    private var timer: Task<Void, Never>?
    private var budget: RunBudget?
    private var standbyLease = false
    var shortMode: Bool {
        let bundle = Bundle.main.bundleIdentifier ?? ""
        let allowed = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        return !allowed.contains(bundle + ".musedive.*")
    }
    private var shortTask = UIBackgroundTaskIdentifier.invalid
    var active: Bool { (standbyLease || job != nil || shortTask != .invalid) && budget?.expired == false }

    func begin(keepAlive: Bool = false, tick: @escaping (Int) -> Void, ended: @escaping (String) -> Void) {
        guard id == nil, let bundle = Bundle.main.bundleIdentifier else { return }
        let name = bundle + ".musedive." + UUID().uuidString
        id = name
        if keepAlive {
            standbyLease = true
            budget = RunBudget(seconds: 600)
            timer = Task { [weak self] in
                while let self, self.id == name, !Task.isCancelled, self.active {
                    tick(self.budget?.remaining ?? 0)
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
                if self?.id == name { ended("依頼の上限時間に達しました。接続を保って次の依頼を待ちます。") }
            }
            return
        }
        // Re-signing can change the bundle ID without rewriting Info.plist.
        // Avoid submitting an unpermitted identifier. Use only iOS-granted time.
        let allowed = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        if !allowed.contains(bundle + ".musedive.*") {
            shortTask = UIApplication.shared.beginBackgroundTask(withName: "MuseDive Local") { [weak self] in
                Task { @MainActor in
                    if self?.id == name { ended("iOS のバックグラウンド実行時間が終了しました") }
                }
            }
            guard shortTask != .invalid else { ended("バックグラウンド実行を開始できませんでした"); return }
            budget = RunBudget(seconds: 25)
            timer = Task { [weak self] in
                for _ in 0..<25 {
                    guard self?.id == name, !Task.isCancelled else { return }
                    guard let remaining = self?.budget?.remaining, remaining > 0 else { break }
                    tick(remaining)
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
                if self?.id == name { ended("再署名後の短時間モードが終了しました") }
            }
            return
        }
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: name, using: .main) { [weak self] received in
            MainActor.assumeIsolated {
                guard let self, self.id == name, let job = received as? BGContinuedProcessingTask else {
                    received.setTaskCompleted(success: false)
                    return
                }
                self.job = job
                self.timer?.cancel()
                self.budget = RunBudget(seconds: 120)
                job.expirationHandler = { [weak self] in
                    Task { @MainActor in
                        if self?.id == name { ended("iOS が操作時間を終了しました") }
                    }
                }
                job.progress.totalUnitCount = 10
                self.timer = Task { [weak self] in
                    for _ in 0..<120 {
                        guard let self, self.id == name, !Task.isCancelled else { return }
                        if !self.active { break }
                        tick(self.budget?.remaining ?? 0)
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    }
                    if self?.id == name { ended("操作時間が終了しました") }
                }
            }
        }
        guard registered else { ended("バックグラウンド処理を登録できませんでした"); return }
        let request = BGContinuedProcessingTaskRequest(identifier: name, title: "MuseDive Local",
                                                      subtitle: "AI が画面を読み取り、操作できます")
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

    func report(completed: Int, subtitle: String) {
        guard let job else { return }
        job.progress.totalUnitCount = Int64(max(10, completed + 1))
        job.progress.completedUnitCount = Int64(completed)
        job.updateTitle("MuseDive Local", subtitle: subtitle)
    }

    func finish(success: Bool = false) {
        timer?.cancel()
        timer = nil
        budget = nil
        standbyLease = false
        if shortTask != .invalid {
            UIApplication.shared.endBackgroundTask(shortTask)
            shortTask = .invalid
        } else if let job {
            job.expirationHandler = nil
            job.setTaskCompleted(success: success)
        } else if let id {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
        }
        job = nil
        id = nil
    }
}
