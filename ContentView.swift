import SwiftUI
import LibtorrentSDK

struct TaskItem: Identifiable {
    let id = UUID()
    var url: String
    var name: String
    var progress: Double = 0
    var status: String = "等待"
    var fileURL: URL? = nil
}

final class Downloader: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var tasks: [TaskItem] = []
    private var sessions: [UUID: URLSessionDownloadTask] = [:]
    private var resumeData: [UUID: Data] = [:]

    private let torrent = LibtorrentSessionFactory.makeDefault()

    func add(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("magnet:") { addMagnet(t); return }
        guard let url = URL(string: t), ["http", "https"].contains(url.scheme ?? "") else { return }
        var item = TaskItem(url: t, name: url.lastPathComponent.isEmpty ? "download" : url.lastPathComponent)
        item.status = "下载中"
        tasks.insert(item, at: 0)
        start(item)
    }

    private func addMagnet(_ rawMagnet: String) {
        // 给没有 tracker 的磁力补公共 tracker，提高找源成功率
        var magnet = rawMagnet
        if !magnet.contains("tr=") {
            let trackers = [
                "udp://tracker.opentrackr.org:1337/announce",
                "udp://open.stealth.si:80/announce",
                "udp://tracker.torrent.eu.org:451/announce",
                "udp://exodus.desync.com:6969/announce",
                "udp://tracker.moeking.me:6969/announce",
                "udp://tracker.openbittorrent.com:6969/announce",
                "udp://opentracker.i2p.rocks:6969/announce",
                "udp://tracker.dler.org:6969/announce",
                "udp://tracker.bitsearch.to:1337/announce",
                "udp://tracker.renfei.net:8080/announce",
                "https://tracker.tamersunion.org:443/announce",
                "udp://tracker2.dler.org:80/announce",
                "udp://open.demonii.com:1337/announce",
                "udp://tracker.publictracker.xyz:6969/announce",
                "udp://tracker.leechers-paradise.org:6969/announce"
            ]
            for tr in trackers {
                if let enc = tr.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
                    magnet += "&tr=" + enc
                }
            }
        }
        var item = TaskItem(url: magnet, name: "磁力链接")
        item.status = "找源中"
        tasks.insert(item, at: 0)
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let id = item.id
        Task {
            do {
                try await torrent.start(
                    input: LibtorrentJobInput(jobId: id, magnetUri: magnet, downloadDirectory: docs),
                    selection: LibtorrentFileSelection(all: true, primaryFileIndex: 0)
                ) { [weak self] event in
                    guard case let .progress(pr) = event else { return }
                    await MainActor.run {
                        self?.update(id) {
                            if let n = pr.name, !n.isEmpty { $0.name = n }
                            $0.progress = min(1, max(0, (pr.percentComplete ?? 0) > 1 ? (pr.percentComplete ?? 0) / 100 : (pr.percentComplete ?? 0)))
                            let speed = pr.bytesPerSecond.map { String(format: " %.1f MB/s", $0 / 1048576) } ?? ""
                            let peers = pr.peerCount.map { " · \($0)个连接" } ?? ""
                            $0.status = pr.status + peers + speed
                            if $0.progress >= 1 { $0.status = "已完成"; $0.fileURL = docs.appendingPathComponent($0.name) }
                        }
                    }
                }
            } catch {
                await MainActor.run { self.update(id) { $0.status = "失败：\(error.localizedDescription)" } }
            }
        }
        // 每 60 秒重新向 tracker 汇报并刷新 peer，帮冷门磁力找源
        Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard let self else { return }
                let alive = await MainActor.run {
                    self.tasks.contains { $0.id == id && $0.progress < 1 }
                }
                if !alive { return }
                try? await torrent.reannounce(jobId: id)
                try? await torrent.refreshPeers(jobId: id)
            }
        }
    }

    private func start(_ item: TaskItem) {
        let cfg = URLSessionConfiguration.background(withIdentifier: "dl-\(item.id.uuidString)")
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        let task: URLSessionDownloadTask
        if let data = resumeData[item.id] {
            task = session.downloadTask(withResumeData: data)
        } else {
            task = session.downloadTask(with: URL(string: item.url)!)
        }
        task.taskDescription = item.id.uuidString
        sessions[item.id] = task
        task.resume()
    }

    func pause(_ item: TaskItem) {
        if item.url.hasPrefix("magnet:") {
            Task { try? await torrent.pause(jobId: item.id) }
            update(item.id) { $0.status = "已暂停" }
            return
        }
        sessions[item.id]?.cancel(byProducingResumeData: { [weak self] data in
            DispatchQueue.main.async {
                self?.resumeData[item.id] = data
                self?.update(item.id) { $0.status = "已暂停" }
            }
        })
    }

    func resume(_ item: TaskItem) {
        update(item.id) { $0.status = "下载中" }
        if item.url.hasPrefix("magnet:") {
            Task { try? await torrent.resume(jobId: item.id) }
        } else {
            start(item)
        }
    }

    func remove(_ item: TaskItem) {
        if item.url.hasPrefix("magnet:") { Task { try? await torrent.cancel(jobId: item.id) } }
        sessions[item.id]?.cancel()
        tasks.removeAll { $0.id == item.id }
    }

    private func update(_ id: UUID, _ change: (inout TaskItem) -> Void) {
        guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        change(&tasks[i])
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData _: Int64, totalBytesWritten w: Int64, totalBytesExpectedToWrite e: Int64) {
        guard let id = UUID(uuidString: downloadTask.taskDescription ?? ""), e > 0 else { return }
        DispatchQueue.main.async { self.update(id) { $0.progress = Double(w) / Double(e) } }
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = UUID(uuidString: downloadTask.taskDescription ?? "") else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let name = downloadTask.response?.suggestedFilename ?? "download"
        let dest = docs.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dest)
        try? FileManager.default.moveItem(at: location, to: dest)
        DispatchQueue.main.async {
            self.update(id) { $0.status = "已完成"; $0.progress = 1; $0.fileURL = dest; $0.name = name }
        }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let id = UUID(uuidString: task.taskDescription ?? "") else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        DispatchQueue.main.async { self.update(id) { $0.status = "失败：\(error.localizedDescription)" } }
    }
}

struct ContentView: View {
    @StateObject var dl = Downloader()
    @State var input = ""

    var body: some View {
        NavigationStack {
            VStack {
                HStack {
                    TextField("粘贴直链或磁力链接", text: $input)
                        .textFieldStyle(.roundedBorder)
                        .autocapitalization(.none)
                    Button("粘贴") { if let v = UIPasteboard.general.string { input = v } }
                    Button("下载") { dl.add(input); input = "" }
                        .buttonStyle(.borderedProminent)
                }.padding()
                List(dl.tasks) { t in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(t.name).font(.headline).lineLimit(1)
                        ProgressView(value: t.progress)
                        HStack {
                            Text("\(Int(t.progress * 100))%  \(t.status)").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            if t.status == "下载中" { Button("暂停") { dl.pause(t) } }
                            if t.status == "已暂停" { Button("继续") { dl.resume(t) } }
                            if let f = t.fileURL { ShareLink(item: f) { Text("保存/分享") } }
                            Button("删除", role: .destructive) { dl.remove(t) }
                        }.font(.caption)
                    }
                }
                Text("文件保存在 App 的文稿目录，可在「文件」App 中查看。磁力速度取决于做种人数。")
                    .font(.footnote).foregroundStyle(.secondary).padding()
            }
            .navigationTitle("我的下载器")
        }
    }
}
