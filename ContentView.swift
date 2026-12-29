import SwiftUI
import AVKit
import LibtorrentSDK

// MARK: - 模型

struct TaskItem: Identifiable {
    let id = UUID()
    var url: String
    var name: String
    var progress: Double = 0
    var status: String = "等待"
    var speed: Double = 0          // bytes/s
    var peers: Int = 0
    var totalBytes: Int64 = 0
    var doneBytes: Int64 = 0
    var fileURL: URL? = nil
    var isMagnet: Bool { url.hasPrefix("magnet:") }
    var isVideo: Bool {
        ["mp4", "mov", "m4v", "mkv", "avi", "webm"].contains((name as NSString).pathExtension.lowercased())
    }
}

func fmtBytes(_ b: Int64) -> String {
    if b <= 0 { return "--" }
    let u = ["B", "KB", "MB", "GB", "TB"]; var v = Double(b); var i = 0
    while v >= 1024 && i < u.count - 1 { v /= 1024; i += 1 }
    return String(format: "%.1f %@", v, u[i])
}
func fmtSpeed(_ b: Double) -> String { b <= 0 ? "0 KB/s" : fmtBytes(Int64(b)) + "/s" }

// MARK: - 下载引擎

final class Downloader: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var tasks: [TaskItem] = []
    @Published var files: [URL] = []
    private var sessions: [UUID: URLSessionDownloadTask] = [:]
    private var resumeData: [UUID: Data] = [:]
    private var lastSample: [UUID: (Date, Int64)] = [:]
    private let torrent = LibtorrentSessionFactory.makeDefault()

    var totalSpeed: Double { tasks.reduce(0) { $0 + $1.speed } }
    var docs: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    func refreshFiles() {
        let items = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        files = items.filter { !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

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
        var magnet = rawMagnet
        if !magnet.contains("tr=") {
            let trackers = [
                "udp://tracker.opentrackr.org:1337/announce", "udp://open.stealth.si:80/announce",
                "udp://tracker.torrent.eu.org:451/announce", "udp://exodus.desync.com:6969/announce",
                "udp://tracker.moeking.me:6969/announce", "udp://tracker.openbittorrent.com:6969/announce",
                "udp://opentracker.i2p.rocks:6969/announce", "udp://tracker.dler.org:6969/announce",
                "udp://tracker.bitsearch.to:1337/announce", "udp://tracker.renfei.net:8080/announce",
                "https://tracker.tamersunion.org:443/announce", "udp://tracker2.dler.org:80/announce",
                "udp://open.demonii.com:1337/announce", "udp://tracker.publictracker.xyz:6969/announce",
                "udp://tracker.leechers-paradise.org:6969/announce", "udp://tracker.srv00.com:6969/announce",
                "udp://tracker.gmi.gd:6969/announce", "udp://open.tracker.cl:1337/announce",
                "udp://tracker.fnix.net:6969/announce", "udp://tracker.0x7c0.com:6969/announce",
                "udp://tracker.skyts.net:6969/announce", "udp://tracker.privateseedbox.xyz:6969/announce",
                "udp://tracker.filemail.com:6969/announce", "udp://tracker.tryhackx.org:6969/announce",
                "udp://tracker1.bt.moack.co.kr:80/announce", "udp://tracker.bitcoinindia.com:6969/announce",
                "udp://tracker.almondcloud.com:6969/announce", "udp://tracker.foreverpirates.co:6969/announce",
                "udp://tracker.cloudit.top:6969/announce", "udp://tracker.duks.party:6969/announce"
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
        let id = item.id; let docs = self.docs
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
                            $0.speed = pr.bytesPerSecond ?? 0
                            $0.peers = pr.peerCount ?? 0
                            $0.doneBytes = Int64(pr.bytesCompleted ?? 0)
                            $0.totalBytes = Int64(pr.totalBytes ?? 0)
                            $0.status = $0.progress >= 1 ? "已完成" : (pr.status.isEmpty ? "下载中" : pr.status)
                            if $0.progress >= 1 { $0.speed = 0; $0.fileURL = docs.appendingPathComponent($0.name) }
                        }
                        if (pr.percentComplete ?? 0) >= 100 { self?.refreshFiles() }
                    }
                }
            } catch {
                await MainActor.run { self.update(id) { $0.status = "失败：\(error.localizedDescription)" } }
            }
        }
        Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self else { return }
                let alive = await MainActor.run { self.tasks.contains { $0.id == id && $0.progress < 1 } }
                if !alive { return }
                try? await torrent.reannounce(jobId: id)
                try? await torrent.refreshPeers(jobId: id)
            }
        }
    }

    private func start(_ item: TaskItem) {
        let cfg = URLSessionConfiguration.background(withIdentifier: "dl-\(item.id.uuidString)")
        cfg.httpMaximumConnectionsPerHost = 8
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        let task: URLSessionDownloadTask
        if let data = resumeData[item.id] {
            task = session.downloadTask(withResumeData: data)
        } else {
            var req = URLRequest(url: URL(string: item.url)!)
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            task = session.downloadTask(with: req)
        }
        task.taskDescription = item.id.uuidString
        sessions[item.id] = task
        task.resume()
    }

    func pause(_ item: TaskItem) {
        if item.isMagnet {
            Task { try? await torrent.pause(jobId: item.id) }
            update(item.id) { $0.status = "已暂停"; $0.speed = 0 }
            return
        }
        sessions[item.id]?.cancel(byProducingResumeData: { [weak self] data in
            DispatchQueue.main.async {
                self?.resumeData[item.id] = data
                self?.update(item.id) { $0.status = "已暂停"; $0.speed = 0 }
            }
        })
    }

    func resume(_ item: TaskItem) {
        update(item.id) { $0.status = "下载中" }
        if item.isMagnet { Task { try? await torrent.resume(jobId: item.id) } } else { start(item) }
    }

    func remove(_ item: TaskItem) {
        if item.isMagnet { Task { try? await torrent.cancel(jobId: item.id) } }
        sessions[item.id]?.cancel()
        tasks.removeAll { $0.id == item.id }
    }

    func deleteFile(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        refreshFiles()
    }

    private func update(_ id: UUID, _ change: (inout TaskItem) -> Void) {
        guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        change(&tasks[i])
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData _: Int64, totalBytesWritten w: Int64, totalBytesExpectedToWrite e: Int64) {
        guard let id = UUID(uuidString: downloadTask.taskDescription ?? "") else { return }
        let now = Date()
        var speed = 0.0
        if let (t0, w0) = lastSample[id], now.timeIntervalSince(t0) > 0.5 {
            speed = Double(w - w0) / now.timeIntervalSince(t0)
            lastSample[id] = (now, w)
        } else if lastSample[id] == nil { lastSample[id] = (now, w) }
        DispatchQueue.main.async {
            self.update(id) {
                if e > 0 { $0.progress = Double(w) / Double(e); $0.totalBytes = e }
                $0.doneBytes = w
                if speed > 0 { $0.speed = speed }
            }
        }
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = UUID(uuidString: downloadTask.taskDescription ?? "") else { return }
        let name = downloadTask.response?.suggestedFilename ?? "download"
        let dest = docs.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dest)
        try? FileManager.default.moveItem(at: location, to: dest)
        DispatchQueue.main.async {
            self.update(id) { $0.status = "已完成"; $0.progress = 1; $0.speed = 0; $0.fileURL = dest; $0.name = name }
            self.refreshFiles()
        }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let id = UUID(uuidString: task.taskDescription ?? "") else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        DispatchQueue.main.async { self.update(id) { $0.status = "失败：\(error.localizedDescription)"; $0.speed = 0 } }
    }
}

// MARK: - 界面（深色蓝调，任务卡片式）

let brandBlue = Color(red: 0.10, green: 0.45, blue: 1.0)
let bgDark = Color(red: 0.06, green: 0.08, blue: 0.13)
let cardDark = Color(red: 0.11, green: 0.14, blue: 0.21)

struct ContentView: View {
    @StateObject var dl = Downloader()
    @State var tab = 0
    @State var showAdd = false
    @State var playURL: URL? = nil

    var body: some View {
        TabView(selection: $tab) {
            downloadTab.tabItem { Label("下载", systemImage: "arrow.down.circle.fill") }.tag(0)
            filesTab.tabItem { Label("文件", systemImage: "folder.fill") }.tag(1)
            playTab.tabItem { Label("在线播放", systemImage: "play.rectangle.fill") }.tag(2)
        }
        .tint(brandBlue)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showAdd) { AddSheet(dl: dl) }
        .sheet(item: Binding(get: { playURL.map { PlayItem(url: $0) } }, set: { playURL = $0?.url })) { item in
            PlayerView(url: item.url)
        }
        .onAppear { dl.refreshFiles() }
    }

    var downloadTab: some View {
        NavigationStack {
            ZStack(alignment: .bottomTrailing) {
                bgDark.ignoresSafeArea()
                VStack(spacing: 0) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(fmtSpeed(dl.totalSpeed)).font(.system(size: 30, weight: .bold, design: .rounded))
                            Text("当前总速度 · \(dl.tasks.filter { $0.progress < 1 }.count) 个任务进行中")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "bolt.fill").font(.title).foregroundStyle(brandBlue)
                    }.padding()
                    if dl.tasks.isEmpty {
                        Spacer()
                        Image(systemName: "arrow.down.to.line.circle").font(.system(size: 56)).foregroundStyle(.secondary)
                        Text("还没有任务\n点右下角 + 粘贴链接开始下载")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary).padding()
                        Spacer()
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 12) {
                                ForEach(dl.tasks) { t in taskCard(t) }
                            }.padding()
                        }
                    }
                }
                Button { showAdd = true } label: {
                    Image(systemName: "plus").font(.title2.bold()).foregroundStyle(.white)
                        .frame(width: 58, height: 58).background(brandBlue).clipShape(Circle())
                        .shadow(radius: 8)
                }.padding(22)
            }
            .navigationTitle("我的下载器")
        }
    }

    func taskCard(_ t: TaskItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: t.isVideo ? "film.fill" : (t.isMagnet ? "magnet" : "doc.fill"))
                    .foregroundStyle(brandBlue).font(.title3)
                Text(t.name).font(.headline).lineLimit(1)
                Spacer()
                Text("\(Int(t.progress * 100))%").font(.headline).foregroundStyle(brandBlue)
            }
            ProgressView(value: t.progress).tint(brandBlue)
            HStack(spacing: 12) {
                Text(t.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if t.totalBytes > 0 {
                    Text("\(fmtBytes(t.doneBytes)) / \(fmtBytes(t.totalBytes))").font(.caption).foregroundStyle(.secondary)
                }
                if t.peers > 0 { Text("\(t.peers) 连接").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if t.progress < 1 && t.speed > 0 {
                    Text(fmtSpeed(t.speed)).font(.caption.bold()).foregroundStyle(.green)
                }
            }
            HStack(spacing: 16) {
                if t.progress < 1 && t.status != "已暂停" {
                    Button { dl.pause(t) } label: { Label("暂停", systemImage: "pause.fill") }
                }
                if t.status == "已暂停" {
                    Button { dl.resume(t) } label: { Label("继续", systemImage: "play.fill") }
                }
                if t.isVideo && t.progress >= 1, let f = t.fileURL {
                    Button { playURL = f } label: { Label("播放", systemImage: "play.rectangle.fill") }
                }
                if !t.isMagnet && t.isVideo && t.progress < 1 {
                    Button { if let u = URL(string: t.url) { playURL = u } } label: { Label("边下边播", systemImage: "play.rectangle") }
                }
                if let f = t.fileURL { ShareLink(item: f) { Label("分享", systemImage: "square.and.arrow.up") } }
                Spacer()
                Button(role: .destructive) { dl.remove(t) } label: { Label("删除", systemImage: "trash") }
            }.font(.caption)
        }
        .padding(14)
        .background(cardDark)
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    var filesTab: some View {
        NavigationStack {
            ZStack {
                bgDark.ignoresSafeArea()
                if dl.files.isEmpty {
                    Text("暂无文件，下载完成后会出现在这里").foregroundStyle(.secondary)
                } else {
                    List {
                        ForEach(dl.files, id: \.self) { f in
                            HStack(spacing: 10) {
                                Image(systemName: isVideoFile(f) ? "film.fill" : "doc.fill").foregroundStyle(brandBlue)
                                VStack(alignment: .leading) {
                                    Text(f.lastPathComponent).lineLimit(1)
                                    Text(fmtBytes(fileSize(f))).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if isVideoFile(f) {
                                    Button { playURL = f } label: { Image(systemName: "play.circle.fill").font(.title2) }
                                }
                                ShareLink(item: f) { Image(systemName: "square.and.arrow.up") }
                            }
                            .listRowBackground(cardDark)
                            .swipeActions {
                                Button(role: .destructive) { dl.deleteFile(f) } label: { Label("删除", systemImage: "trash") }
                            }
                        }
                    }.scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("文件")
            .toolbar { Button("刷新") { dl.refreshFiles() } }
            .onAppear { dl.refreshFiles() }
        }
    }

    var playTab: some View {
        PlayTabView(playURL: $playURL)
    }

    func isVideoFile(_ f: URL) -> Bool {
        ["mp4", "mov", "m4v", "mkv", "avi", "webm"].contains(f.pathExtension.lowercased())
    }
    func fileSize(_ f: URL) -> Int64 {
        Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
}

struct PlayTabView: View {
    @Binding var playURL: URL?
    @State var input = ""
    var body: some View {
        NavigationStack {
            ZStack {
                bgDark.ignoresSafeArea()
                VStack(spacing: 16) {
                    Image(systemName: "play.rectangle.fill").font(.system(size: 56)).foregroundStyle(brandBlue)
                    Text("粘贴视频直链，在线播放\n支持 mp4 / mov / m3u8").multilineTextAlignment(.center).foregroundStyle(.secondary)
                    TextField("https://…/video.mp4", text: $input)
                        .textFieldStyle(.roundedBorder).autocapitalization(.none).keyboardType(.URL)
                    HStack(spacing: 12) {
                        Button("粘贴") { if let v = UIPasteboard.general.string { input = v } }
                            .buttonStyle(.bordered)
                        Button("播放") {
                            if let u = URL(string: input.trimmingCharacters(in: .whitespaces)) { playURL = u }
                        }.buttonStyle(.borderedProminent).tint(brandBlue)
                    }
                    Spacer()
                }.padding()
            }
            .navigationTitle("在线播放")
        }
    }
}

struct AddSheet: View {
    @ObservedObject var dl: Downloader
    @Environment(\.dismiss) var dismiss
    @State var input = ""
    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                TextField("粘贴直链或磁力链接", text: $input, axis: .vertical)
                    .textFieldStyle(.roundedBorder).autocapitalization(.none).lineLimit(3...6)
                HStack(spacing: 12) {
                    Button("从剪贴板粘贴") { if let v = UIPasteboard.general.string { input = v } }
                        .buttonStyle(.bordered)
                    Button("开始下载") { dl.add(input); dismiss() }
                        .buttonStyle(.borderedProminent).tint(brandBlue)
                        .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Text("磁力速度取决于做种人数；直链视频可边下边播。")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
            }.padding()
            .navigationTitle("新建下载")
            .toolbar { Button("取消") { dismiss() } }
            .onAppear { if let v = UIPasteboard.general.string, v.hasPrefix("magnet:") || v.hasPrefix("http") { input = v } }
        }
        .presentationDetents([.medium])
    }
}

struct PlayItem: Identifiable { let url: URL; var id: String { url.absoluteString } }

struct PlayerView: View {
    let url: URL
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            VideoPlayer(player: AVPlayer(url: url))
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(url.lastPathComponent)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("关闭") { dismiss() } }
        }
    }
}
