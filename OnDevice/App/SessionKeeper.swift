import AVFoundation
import Combine
import UIKit

/// A user-visible standby session. No microphone or location permission is used.
/// Audio interruptions end input permission; reconnection never resumes old input.
@MainActor final class SessionKeeper: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var message = ""
    var playing: Bool { player?.isPlaying == true }
    private var player: AVAudioPlayer?
    private var watches: [AnyCancellable] = []
    private var wanted = false
    private var interrupted = false
    var onInterrupted: (() -> Void)?

    init() {
        watches.append(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification).receive(on: RunLoop.main).sink { [weak self] note in
            guard let self, let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if type == .began {
                self.interrupted = true
                self.player?.stop(); self.running = false
                self.message = "通話などで待機が中断しました。終了後に接続を復帰します。"
                self.onInterrupted?()
            } else {
                self.interrupted = false
                if self.wanted { self.start() }
            }
        })
        watches.append(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification).receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self, self.wanted else { return }
            self.player = nil; self.running = false; self.start()
        })
        watches.append(Timer.publish(every: 5, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self, self.wanted, !self.interrupted, self.player?.isPlaying != true else { return }
            self.start()
        })
    }

    func start() {
        wanted = true
        guard !interrupted else { return }
        guard player?.isPlaying != true else { running = true; return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let next = try AVAudioPlayer(data: Self.silence())
            next.numberOfLoops = -1
            next.volume = 0
            guard next.prepareToPlay(), next.play() else { throw LocalFailure("Audio unavailable") }
            player = next; running = true; message = ""
        } catch {
            running = false
            message = "待機を維持できません。アプリを開くと接続を復帰します。"
        }
    }

    func stop() {
        wanted = false
        player?.stop(); player = nil; running = false; message = ""
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private static func silence() -> Data {
        // One second of mono 16-bit PCM; generated in memory, not a bundled recording.
        let samples: UInt32 = 8_000, bytes = samples * 2
        var data = Data("RIFF".utf8)
        func word<T: FixedWidthInteger>(_ value: T) { var v = value.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
        word(UInt32(36) + bytes); data.append(Data("WAVEfmt ".utf8))
        word(UInt32(16)); word(UInt16(1)); word(UInt16(1)); word(samples)
        word(samples * 2); word(UInt16(2)); word(UInt16(16))
        data.append(Data("data".utf8)); word(bytes); data.append(Data(count: Int(bytes)))
        return data
    }
}
