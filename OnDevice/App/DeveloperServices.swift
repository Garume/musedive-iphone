import Foundation
import CryptoKit
import Combine
import MuseLoopback

struct DDICatalog: Decodable {
    struct File: Decodable { let name: String; let size: Int64; let sha256: String }
    let baseURL: URL
    let files: [File]

    func validate() throws {
        let names = Set(["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache", "Image.dmg.cryptex_info", "Image.dmg.root_hash"])
        guard baseURL.scheme == "https", baseURL.host == "raw.githubusercontent.com",
              files.count == names.count, Set(files.map(\.name)) == names,
              files.allSatisfy({ $0.size > 0 && $0.size < 100_000_000 && $0.sha256.count == 64 && $0.sha256.allSatisfy(\.isHexDigit) })
        else { throw LocalFailure("開発者用ファイルの配布情報を確認できません") }
    }

    static func verify(_ url: URL, file: File) throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey, .isRegularFileKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              Int64(values.fileSize ?? -1) == file.size else { throw LocalFailure("開発者用ファイルのサイズが一致しません") }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let bytes = try handle.read(upToCount: 64 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == file.sha256 else {
            throw LocalFailure("開発者用ファイルの内容が配布情報と一致しません")
        }
    }
}

@MainActor final class DeveloperServices: ObservableObject {
    @Published private(set) var downloading = false
    @Published private(set) var progress = ""
    private var task: Task<Void, Never>?
    private var operation = UUID()
    var onPrepared: ((URL) -> Void)?

    func prepare() {
        guard !downloading else { return }
        let id = UUID(); operation = id; downloading = true
        task = Task {
            do {
                let directory = try await download(id)
                try Task.checkCancellation()
                guard operation == id else { return }
                downloading = false
                progress = "取得と検証が完了しました。iPhone に接続して導入します。"
                onPrepared?(directory)
            } catch {
                guard operation == id else { return }
                downloading = false
                progress = (error as? LocalFailure)?.message ?? "取得できませんでした。通信を確認して、もう一度準備してください。"
            }
        }
    }

    func cancel() {
        operation = UUID(); task?.cancel(); task = nil; downloading = false
        _ = md_developer_image_set_directory(nil)
    }

    private func download(_ id: UUID) async throws -> URL {
        guard let url = Bundle.main.url(forResource: "DDICatalog", withExtension: "json") else {
            throw LocalFailure("配布情報が含まれていないビルドです")
        }
        let catalog = try JSONDecoder().decode(DDICatalog.self, from: Data(contentsOf: url))
        try catalog.validate()
        let manager = FileManager.default
        let parent = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("DeveloperServices", isDirectory: true)
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        var excluded = URLResourceValues(); excluded.isExcludedFromBackup = true
        var excludedURL = parent; try excludedURL.setResourceValues(excluded)
        let ready = parent.appendingPathComponent("27B52", isDirectory: true)
        if manager.fileExists(atPath: ready.path) {
            do {
                for file in catalog.files { try DDICatalog.verify(ready.appendingPathComponent(file.name), file: file) }
                return ready
            } catch is CancellationError { throw CancellationError() }
            catch { try manager.removeItem(at: ready) }
        }
        let staging = parent.appendingPathComponent(id.uuidString, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 180
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        for (index, file) in catalog.files.enumerated() {
            try Task.checkCancellation()
            progress = "開発者用ファイルを取得中（\(index + 1)/\(catalog.files.count)）"
            let (temporary, response) = try await session.download(from: catalog.baseURL.appendingPathComponent(file.name))
            defer { try? manager.removeItem(at: temporary) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw LocalFailure("配布元からファイルを取得できません") }
            try DDICatalog.verify(temporary, file: file)
            try manager.moveItem(at: temporary, to: staging.appendingPathComponent(file.name))
        }
        try Task.checkCancellation()
        try manager.moveItem(at: staging, to: ready)
        return ready
    }
}
