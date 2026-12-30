import SwiftUI
import AVKit
import WebKit
import UserNotifications
import PhotosUI
import LibtorrentSDK
import Speech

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
    var magnetFiles: [LibtorrentFileInfo] = []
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

    func refreshTrackers() {
        Task {
            guard let url = URL(string: "https://raw.githubusercontent.com/ngosang/trackerslist/master/trackers_best.txt"),
                  let (data, _) = try? await URLSession.shared.data(from: url),
                  let text = String(data: data, encoding: .utf8) else { return }
            let list = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if list.count > 10 { UserDefaults.standard.set(list, forKey: "cachedTrackers") }
        }
    }
    func add(_ text: String) {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("thunder://") {
            let b64 = String(t.dropFirst(10))
            if let data = Data(base64Encoded: b64), var decoded = String(data: data, encoding: .utf8) {
                if decoded.hasPrefix("AA") { decoded = String(decoded.dropFirst(2)) }
                if decoded.hasSuffix("ZZ") { decoded = String(decoded.dropLast(2)) }
                t = decoded
            }
        }
        if t.hasPrefix("magnet:") { addMagnet(t); return }
        guard let url = URL(string: t), ["http", "https"].contains(url.scheme ?? "") else { return }
        let fileExts = ["mp4","mov","m4v","mkv","avi","webm","mp3","zip","rar","7z","pdf","ipa","apk","dmg","iso","torrent"]
        if !fileExts.contains(url.pathExtension.lowercased()) {
            sniffWebVideo(url); return
        }
        var item = TaskItem(url: t, name: url.lastPathComponent.isEmpty ? "download" : url.lastPathComponent)
        item.status = "下载中"
        tasks.insert(item, at: 0)
        start(item)
    }


    // 网页视频识别：抓页面 HTML，找 mp4/mov/m3u8/webm 直链，找到就下第一个，找不到按原链接下
    func sniffWebVideo(_ pageURL: URL) {
        var probe = TaskItem(url: pageURL.absoluteString, name: "识别网页视频中…")
        probe.status = "扫描页面"
        tasks.insert(probe, at: 0)
        let probeId = probe.id
        Task {
            var found: String? = nil
            var req = URLRequest(url: pageURL)
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            if let (data, _) = try? await URLSession.shared.data(for: req),
               let html = String(data: data, encoding: .utf8) {
                let pattern = #"https?://[^\s"'<>]+\.(?:mp4|mov|m4v|webm|m3u8)(?:\?[^\s"'<>]*)?"#
                if let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                   let m = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                   let r = Range(m.range, in: html) {
                    found = String(html[r]).replacingOccurrences(of: "\\/", with: "/")
                }
            }
            await MainActor.run {
                self.tasks.removeAll { $0.id == probeId }
                if let f = found, let fu = URL(string: f) {
                    var item = TaskItem(url: f, name: fu.lastPathComponent.isEmpty ? "video.mp4" : fu.lastPathComponent)
                    item.status = "下载中（网页识别）"
                    self.tasks.insert(item, at: 0)
                    self.start(item)
                } else {
                    var item = TaskItem(url: pageURL.absoluteString, name: pageURL.lastPathComponent.isEmpty ? "download" : pageURL.lastPathComponent)
                    item.status = "未识别到视频，按原链接下载"
                    self.tasks.insert(item, at: 0)
                    self.start(item)
                }
            }
        }
    }

    private func addMagnet(_ rawMagnet: String) {
        var magnet = rawMagnet
        if true { // 总是追加 tracker（qBittorrent 式）
            let trackers = [
                "http://004430.xyz:80/announce",
                "http://1337.abcvg.info:80/announce",
                "http://207.241.226.111:6969/announce",
                "http://207.241.231.226:6969/announce",
                "http://bt1.archive.org:6969/announce",
                "http://bt2.archive.org:6969/announce",
                "http://nyaa.tracker.wf:7777/announce",
                "http://open.tracker.cl:1337/announce",
                "http://opentracker.lain.moscow:6969/announce",
                "http://retracker01-msk-virt.corbina.net:80/announce",
                "http://static.nyap2p.com:8080/announce",
                "http://t.overflow.biz:6969/announce",
                "http://torrentsmd.com:8080/announce",
                "http://tr.highstar.shop:80/announce",
                "http://tr.nyacat.pw:80/announce",
                "http://tracker.23794.top:6969/announce",
                "http://tracker.2550505.my:80/announce",
                "http://tracker.bittor.pw:1337/announce",
                "http://tracker.dler.com:6969/announce",
                "http://tracker.dler.org:6969/announce",
                "http://tracker.edkj.club:6969/announce",
                "http://tracker.internetwarriors.net:1337/announce",
                "http://tracker.mywaifu.best:6969/announce",
                "http://tracker.okade.pro:1337/announce",
                "http://tracker.opentrackr.org:1337/announce",
                "http://tracker.qu.ax:6969/announce",
                "http://tracker.renfei.net:8080/announce",
                "http://tracker.zhuqiy.dgj055.icu:80/announce",
                "http://tracker1.itzmx.com:8080/announce",
                "http://tracker2.dler.org:80/announce",
                "http://tracker2.itzmx.com:6961/announce",
                "http://www.wareztorrent.com:80/announce",
                "https://004430.xyz:443/announce",
                "https://1.tracker.eu.org:443/announce",
                "https://1337.abcvg.info:443/announce",
                "https://ht.therarbg.to:443/announce",
                "https://open.ftorrent.com:443/announce",
                "https://t.213891.xyz:443/announce",
                "https://t1.hloli.org:443/announce",
                "https://tr.abiir.top:443/announce",
                "https://tr.abir.ga:443/announce",
                "https://tr.nyacat.pw:443/announce",
                "https://track3r.site:443/announce",
                "https://tracker.7471.top:443/announce",
                "https://tracker.aburaya.live:443/announce",
                "https://tracker.augrains.com:443/announce",
                "https://tracker.foreverpirates.co:443/announce",
                "https://tracker.gcrenwp.top:443/announce",
                "https://tracker.jdx3.org:443/announce",
                "https://tracker.kuroy.me:443/announce",
                "https://tracker.nekomi.cn:443/announce",
                "https://tracker.pmman.tech:443/announce",
                "https://tracker.qingwapt.org:443/announce",
                "https://tracker.vectahosting.eu:443/announce",
                "https://tracker.yume-hatsuyuki.moe:443/announce",
                "https://tracker.zhuqiy.com:443/announce",
                "https://tracker1.520.jp:443/announce",
                "udp://52.58.128.163:6969/announce",
                "udp://93.158.213.92:6969/announce",
                "udp://[2a03:7220:8083:cd00::1]:451/announce",
                "udp://[2a04:ac00:1:3dd8::1:2710]:2710/announce",
                "udp://admin.52ywp.com:6969/announce",
                "udp://announce.augrains.com:6969/announce",
                "udp://archive.torrentonline.cc:42069/announce",
                "udp://bittorrent-tracker.e-n-c-r-y-p-t.net:1337/announce",
                "udp://discover.curiousfacts.blog:6969/announce",
                "udp://edgev.duckdns.org:6969/announce",
                "udp://evan.im:6969/announce",
                "udp://exodus.desync.com:6969/announce",
                "udp://explodie.org:6969/announce",
                "udp://hidden.torrentonline.cc:42069/announce",
                "udp://ipv4announce.sktorrent.eu:6969/announce",
                "udp://kolankoalastree.newtrackon.co.nz:1337/announce",
                "udp://mail.segso.net:6969/announce",
                "udp://martin-gebhardt.eu:25/announce",
                "udp://ns575949.ip-51-222-82.net:6969/announce",
                "udp://open.demonii.com:1337/announce",
                "udp://open.ftorrent.com:443/announce",
                "udp://open.stealth.si:80/announce",
                "udp://open.tracker.cl:1337/announce",
                "udp://open.tracker.ink:6969/announce",
                "udp://opentor.org:2710/announce",
                "udp://opentracker.lain.moscow:6969/announce",
                "udp://opentracker2.lain.moscow:6969/announce",
                "udp://p4p.arenabg.com:1337/announce",
                "udp://retracker.hotplug.ru:2710/announce",
                "udp://retracker01-msk-virt.corbina.net:80/announce",
                "udp://seedpeer.net:6969/announce",
                "udp://stairs.lat:6969/announce",
                "udp://su-data.com:6969/announce",
                "udp://t.overflow.biz:6969/announce",
                "udp://t1.itrus.su:1212/announce",
                "udp://t1.torrentstream.org:2710/announce",
                "udp://t2.itrus.su:1212/announce",
                "udp://tr.btube3.com:2010/announce",
                "udp://tr3.ysagin.top:2715/announce",
                "udp://tr4ck3r.duckdns.org:6969/announce",
                "udp://tracker-udp.gbitt.info:80/announce",
                "udp://tracker.2550505.my:6969/announce",
                "udp://tracker.bittor.pw:1337/announce",
                "udp://tracker.bluefrog.pw:2710/announce",
                "udp://tracker.bunk.im:6969/announce",
                "udp://tracker.cn.nyaa.net:6969/announce",
                "udp://tracker.corpscorp.online:80/announce",
                "udp://tracker.cyberia.is:6969/announce",
                "udp://tracker.dler.com:6969/announce",
                "udp://tracker.dler.org:6969/announce",
                "udp://tracker.ducks.party:1984/announce",
                "udp://tracker.edkj.club:6969/announce",
                "udp://tracker.evergarden.uk:1914/announce",
                "udp://tracker.fastpeer.top:6969/announce",
                "udp://tracker.filemail.com:6969/announce",
                "udp://tracker.fnix.net:6969/announce",
                "udp://tracker.gmi.gd:6969/announce",
                "udp://tracker.ilibr.org:6969/announce",
                "udp://tracker.ixuexi.click:6969/announce",
                "udp://tracker.kagami.blog:810/announce",
                "udp://tracker.nyaa.net:6969/announce",
                "udp://tracker.nyaa.vc:6969/announce",
                "udp://tracker.okade.pro:1337/announce",
                "udp://tracker.openface.co:6969/announce",
                "udp://tracker.opentrackr.com:6969/announce",
                "udp://tracker.opentrackr.org:1337/announce",
                "udp://tracker.peerfect.org:6969/announce",
                "udp://tracker.playground.ru:6969/announce",
                "udp://tracker.qu.ax:6969/announce",
                "udp://tracker.skynetcloud.site:6969/announce",
                "udp://tracker.skyts.net:6969/announce",
                "udp://tracker.startwork.cv:1337/announce",
                "udp://tracker.t-rb.org:6969/announce",
                "udp://tracker.theoks.net:6969/announce",
                "udp://tracker.torrent.eu.org:451/announce",
                "udp://tracker.torrents.observer:80/announce",
                "udp://tracker.transfur.org:6969/announce",
                "udp://tracker.tryhackx.org:6969/announce",
                "udp://tracker.wildkat.net:6969/announce",
                "udp://tracker.willy.pro:6969/announce",
                "udp://tracker1.itzmx.com:8080/announce",
                "udp://tracker2.dler.org:80/announce",
                "udp://tracker2.itzmx.com:6961/announce",
                "udp://tracker3.itzmx.com:6961/announce",
                "udp://tracker4.itzmx.com:2710/announce",
                "udp://whybother.torrentonline.cc:42069/announce",
                "wss://open.ftorrent.com:443",
                "wss://tracker.openwebtorrent.com:443",
                "wss://tracker.openwebtorrent.com:443/announce",
                "wss://tracker.webtorrent.dev:443",
                "wss://webtorrent.opentrackr.com:443/announce"
            ]
            let cached = UserDefaults.standard.stringArray(forKey: "cachedTrackers") ?? []
            for tr in Array(Set(trackers + cached)) {
                if let enc = tr.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
                    magnet += "&tr=" + enc
                }
            }
        }
        let dnName = URLComponents(string: rawMagnet)?.queryItems?.first(where: { $0.name == "dn" })?.value
        var item = TaskItem(url: magnet, name: (dnName?.isEmpty == false ? dnName! : "磁力链接"))
        item.status = "找源中"
        tasks.insert(item, at: 0)
        let id = item.id; let docs = self.docs
        Task {
            do {
                try await torrent.start(
                    input: LibtorrentJobInput(jobId: id, magnetUri: magnet, downloadDirectory: docs, rateLimits: LibtorrentRateLimits(downloadBytesPerSecond: nil, uploadBytesPerSecond: 1024 * 1024)),
                    selection: LibtorrentFileSelection(all: true, primaryFileIndex: 0)
                ) { [weak self] event in
                    guard case let .progress(pr) = event else { return }
                    await MainActor.run {
                        self?.update(id) {
                            if let n = pr.name, !n.isEmpty { $0.name = n }
                            $0.progress = min(1, max(0, (pr.percentComplete ?? 0) > 1 ? (pr.percentComplete ?? 0) / 100 : (pr.percentComplete ?? 0)))
                            $0.speed = pr.bytesPerSecond ?? 0
                            $0.peers = pr.peerCount ?? 0
                            $0.doneBytes = pr.bytesCompleted
                            $0.totalBytes = Int64(pr.totalBytes ?? 0)
                            if !pr.files.isEmpty { $0.magnetFiles = pr.files }
                            $0.status = $0.progress >= 1 ? "已完成" : (pr.peerCount == 0 ? "找源中（暂无连接）" : "下载中")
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
                try? await Task.sleep(nanoseconds: 5_000_000_000)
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
    @State var discover = 0
    @State var showAdd = false
    @State var playURL: URL? = nil
    @State var pendingDeleteTask: TaskItem? = nil
    @State var pendingDeleteFile: URL? = nil
    @State var previewTask: TaskItem? = nil
    @State var filter = 0
    @State var searchText = ""

    var body: some View {
        TabView(selection: $tab) {
            downloadTab.tabItem { Label("下载", systemImage: "arrow.down.circle.fill") }.tag(0)
            filesTab.tabItem { Label("文件", systemImage: "folder.fill") }.tag(1)
            playTab.tabItem { Label("在线播放", systemImage: "play.rectangle.fill") }.tag(2)
            DiscoverTabView(dl: dl, segment: $discover).tabItem { Label("发现", systemImage: "safari.fill") }.tag(3)
            CloudTabView(dl: dl).tabItem { Label("云盘", systemImage: "cloud.fill") }.tag(4)
        }
        .tint(brandBlue)
        .dynamicTypeSize(.small)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showAdd) { AddSheet(dl: dl) }
        .sheet(item: $previewTask) { t in MagnetFilesView(task: t, dl: dl, playURL: $playURL) }
        .sheet(item: Binding(get: { playURL.map { PlayItem(url: $0) } }, set: { playURL = $0?.url })) { item in
            PlayerView(url: item.url)
        }
        .onAppear { dl.refreshFiles(); dl.refreshTrackers() }
        .onChange(of: dl.tasks.filter { $0.progress < 1 }.count) { _, n in
            if n > 0 { _ = UIApplication.shared.beginBackgroundTask(expirationHandler: nil) }
        }
        .confirmationDialog("删除这个任务？", isPresented: Binding(get: { pendingDeleteTask != nil }, set: { if !$0 { pendingDeleteTask = nil } }), titleVisibility: .visible) {
            Button("确认删除", role: .destructive) { if let t = pendingDeleteTask { dl.remove(t) }; pendingDeleteTask = nil }
            Button("取消", role: .cancel) { pendingDeleteTask = nil }
        } message: { Text(pendingDeleteTask?.name ?? "") }
        .confirmationDialog("删除这个文件？删除后无法恢复", isPresented: Binding(get: { pendingDeleteFile != nil }, set: { if !$0 { pendingDeleteFile = nil } }), titleVisibility: .visible) {
            Button("确认删除", role: .destructive) { if let f = pendingDeleteFile { dl.deleteFile(f) }; pendingDeleteFile = nil }
            Button("取消", role: .cancel) { pendingDeleteFile = nil }
        } message: { Text(pendingDeleteFile?.lastPathComponent ?? "") }
    }

    var downloadTab: some View {
        NavigationStack {
            ZStack(alignment: .bottomTrailing) {
                bgDark.ignoresSafeArea()
                VStack(spacing: 0) {
                    VStack(spacing: 6) {
                        HStack(spacing: 10) {
                            Image(systemName: "bolt.circle.fill").font(.system(size: 22)).foregroundStyle(.white)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(fmtSpeed(dl.totalSpeed)).font(.system(size: 18, weight: .bold, design: .rounded)).foregroundStyle(.white)
                                Text("\(dl.tasks.filter { $0.progress < 1 }.count) 个任务下载中").font(.caption).foregroundStyle(.white.opacity(0.85))
                            }
                            Spacer()
                            Button { showAdd = true } label: { Image(systemName: "plus.circle.fill").font(.system(size: 26)).foregroundStyle(.white) }
                        }
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            TextField("搜索任务，或粘贴链接新建下载", text: $searchText)
                                .autocapitalization(.none)
                                .onSubmit { if searchText.hasPrefix("magnet:") || searchText.hasPrefix("http") { dl.add(searchText); searchText = "" } }
                        }
                        .padding(6).background(Color.white.opacity(0.95)).clipShape(RoundedRectangle(cornerRadius: 10))
                        HStack(spacing: 8) {
                            ForEach(["全部", "下载中", "已完成"], id: \.self) { name in
                                let idx = ["全部", "下载中", "已完成"].firstIndex(of: name) ?? 0
                                Button(name) { filter = idx }
                                    .font(.caption.bold())
                                    .padding(.horizontal, 12).padding(.vertical, 4)
                                    .background(filter == idx ? Color.white : Color.white.opacity(0.25))
                                    .foregroundStyle(filter == idx ? brandBlue : .white)
                                    .clipShape(Capsule())
                            }
                            Spacer()
                        }
                    }
                    .padding(.horizontal,12).padding(.vertical,8)
                    .background(LinearGradient(colors: [brandBlue, Color(red: 0.05, green: 0.30, blue: 0.85)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    if dl.tasks.isEmpty {
                        Spacer()
                        Image(systemName: "arrow.down.to.line.circle").font(.system(size: 56)).foregroundStyle(.secondary)
                        Text("还没有任务\n点右下角 + 粘贴链接开始下载")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary).padding()
                        Spacer()
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 6) {
                                ForEach(dl.tasks.filter { (filter == 0 || (filter == 1 && $0.progress < 1) || (filter == 2 && $0.progress >= 1)) && (searchText.isEmpty || $0.name.localizedCaseInsensitiveContains(searchText) || searchText.hasPrefix("http") || searchText.hasPrefix("magnet:")) }) { t in taskCard(t) }
                            }.padding(8).padding(.bottom, 60)
                        }
                    }
                }
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
            .toolbar {
                Menu {
                    Button { showAdd = true } label: { Label("输入下载链接", systemImage: "link") }
                    Button { tab = 2 } label: { Label("输入播放链接", systemImage: "play.rectangle") }
                    Button { dl.refreshFiles(); tab = 1 } label: { Label("查看文件", systemImage: "folder") }
                    Button { discover = 1; tab = 3 } label: { Label("打开浏览器", systemImage: "safari") }
                } label: { Image(systemName: "line.3.horizontal") }
                Button { showAdd = true } label: { Image(systemName: "plus.circle.fill") }
            }
        }
    }

    func taskCard(_ t: TaskItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                Image(systemName: t.isVideo ? "film.fill" : (t.isMagnet ? "magnet" : "doc.fill"))
                    .foregroundStyle(brandBlue).font(.title3)
                Text(t.name).font(.subheadline).lineLimit(1)
                Spacer()
                Text("\(Int(t.progress * 100))%").font(.subheadline.bold()).foregroundStyle(brandBlue)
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
            HStack(spacing: 12) {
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
                if t.isMagnet && !t.magnetFiles.isEmpty { Button { previewTask = t } label: { Label("文件预览", systemImage: "list.bullet.rectangle") } }
                if t.isMagnet { Button { UIPasteboard.general.string = t.url; tab = 4 } label: { Label("云离线", systemImage: "cloud.fill") } }
                if let f = t.fileURL { ShareLink(item: f) { Label("分享", systemImage: "square.and.arrow.up") } }
                Spacer()
                Button(role: .destructive) { pendingDeleteTask = t } label: { Label("删除", systemImage: "trash") }
            }.font(.caption)
        }
        .padding(8)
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
                                Button(role: .destructive) { pendingDeleteFile = f } label: { Label("删除", systemImage: "trash") }
                            }
                        }
                    }.scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("文件")
            .toolbar { Button("刷新") { dl.refreshFiles() } }
            .onAppear { dl.refreshFiles(); dl.refreshTrackers() }
        .onChange(of: dl.tasks.filter { $0.progress < 1 }.count) { _, n in
            if n > 0 { _ = UIApplication.shared.beginBackgroundTask(expirationHandler: nil) }
        }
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

struct SubtitleCue { let start: Double; let end: Double; let text: String }

struct PlayerView: View {
    let url: URL
    @Environment(\.dismiss) var dismiss
    @State var player: AVPlayer? = nil
    @State var cues: [SubtitleCue] = []
    @State var currentText = ""
    @State var autoText = ""
    @State var useAuto = false
    @State var recognizerTask: SFSpeechRecognitionTask? = nil

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                if let player { VideoPlayer(player: player).ignoresSafeArea(edges: .bottom) }
                let shown = useAuto ? autoText : currentText
                if !shown.isEmpty {
                    Text(shown).font(.headline).foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Color.black.opacity(0.65)).clipShape(RoundedRectangle(cornerRadius: 8))
                        .padding(.bottom, 70).padding(.horizontal, 16)
                }
            }
            .navigationTitle(url.lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(useAuto ? "关自动字幕" : "自动字幕") { toggleAuto() }
                }
                ToolbarItem(placement: .topBarTrailing) { Button("关闭") { dismiss() } }
            }
            .onAppear { setup() }
            .onDisappear { recognizerTask?.cancel(); player?.pause() }
        }
    }

    func setup() {
        let pl = AVPlayer(url: url); player = pl; pl.play()
        loadExternalSubtitle()
        pl.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { t in
            let sec = t.seconds
            currentText = cues.first(where: { sec >= $0.start && sec <= $0.end })?.text ?? ""
        }
    }

    // 外挂字幕：找同目录同名 .srt/.ass，解析时间轴
    func loadExternalSubtitle() {
        guard url.isFileURL else { return }
        let base = url.deletingPathExtension()
        for ext in ["srt", "ass", "vtt"] {
            let f = base.appendingPathExtension(ext)
            if let raw = try? String(contentsOf: f, encoding: .utf8) {
                cues = parseSubtitles(raw); return
            }
        }
    }

    func parseTime(_ s: String) -> Double {
        let parts = s.replacingOccurrences(of: ",", with: ".").split(separator: ":").map { Double($0) ?? 0 }
        if parts.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        return 0
    }

    func parseSubtitles(_ raw: String) -> [SubtitleCue] {
        var out: [SubtitleCue] = []
        for block in raw.components(separatedBy: "\n\n") {
            let lines = block.components(separatedBy: "\n").filter { !$0.isEmpty }
            guard let ti = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let times = lines[ti].components(separatedBy: "-->")
            guard times.count == 2 else { continue }
            let text = lines[(ti + 1)...].joined(separator: " ")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            if !text.isEmpty {
                out.append(SubtitleCue(start: parseTime(times[0].trimmingCharacters(in: .whitespaces)),
                                       end: parseTime(times[1].trimmingCharacters(in: .whitespaces)), text: text))
            }
        }
        return out
    }

    // 中文语音自动字幕：iPhone 本地语音识别
    func toggleAuto() {
        if useAuto { useAuto = false; recognizerTask?.cancel(); return }
        guard url.isFileURL else { autoText = "在线视频暂不支持自动字幕，下载后可用"; useAuto = true; return }
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                guard status == .authorized, let rec = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")), rec.isAvailable else {
                    autoText = "语音识别未授权或不可用"; useAuto = true; return
                }
                useAuto = true; autoText = "识别中…"
                let req = SFSpeechURLRecognitionRequest(url: url)
                req.shouldReportPartialResults = true
                if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
                recognizerTask = rec.recognitionTask(with: req) { result, _ in
                    if let r = result {
                        DispatchQueue.main.async {
                            let segs = r.bestTranscription.segments
                            autoText = segs.suffix(12).map { $0.substring }.joined()
                        }
                    }
                }
            }
        }
    }
}

struct MagnetFilesView: View {
    let task: TaskItem
    @ObservedObject var dl: Downloader
    @Binding var playURL: URL?
    @Environment(\.dismiss) var dismiss
    @State var pendingDelete: LibtorrentFileInfo? = nil
    var liveTask: TaskItem { dl.tasks.first(where: { $0.id == task.id }) ?? task }
    var body: some View {
        NavigationStack {
            List {
                ForEach(liveTask.magnetFiles) { f in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            if let u = f.localFileURL, ["jpg","jpeg","png","webp","gif"].contains(u.pathExtension.lowercased()),
                               let img = UIImage(contentsOfFile: u.path) {
                                Image(uiImage: img).resizable().scaledToFill().frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 8))
                            } else {
                                Image(systemName: ["mp4","mov","m4v","mkv"].contains((f.path as NSString).pathExtension.lowercased()) ? "film.fill" : "doc.fill")
                                    .foregroundStyle(brandBlue).frame(width: 56, height: 56)
                            }
                            Text((f.path as NSString).lastPathComponent).lineLimit(2)
                        }
                        ProgressView(value: min(1, max(0, (f.percentComplete ?? 0) > 1 ? (f.percentComplete ?? 0) / 100 : (f.percentComplete ?? 0))))
                        HStack {
                            Text("\(fmtBytes(f.bytesCompleted)) / \(fmtBytes(f.sizeBytes ?? 0))").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            if let u = f.localFileURL, ["mp4","mov","m4v"].contains(u.pathExtension.lowercased()) {
                                Button { playURL = u; dismiss() } label: { Label("播放", systemImage: "play.circle.fill") }.font(.caption)
                            }
                            Button(role: .destructive) { pendingDelete = f } label: { Label("删除此文件", systemImage: "trash") }.font(.caption)
                        }
                    }
                }
            }
            .navigationTitle("磁力内文件 (\(liveTask.magnetFiles.count))")
            .toolbar { Button("关闭") { dismiss() } }
            .confirmationDialog("删除这个文件？", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), titleVisibility: .visible) {
                Button("确认删除", role: .destructive) {
                    if let f = pendingDelete, let u = f.localFileURL { dl.deleteFile(u) }
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: { Text("任务还在下载时，删掉的文件可能会被重新下回来；想彻底不要，先暂停或删除整个任务。") }
        }
    }
}

struct WebTabView: View {
    @ObservedObject var dl: Downloader
    @State var address = "https://www.baidu.com"
    @State var loadURL: URL? = URL(string: "https://www.baidu.com")
    @State var notice = ""
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    TextField("输入网址，如 example.com", text: $address)
                        .autocapitalization(.none).keyboardType(.URL)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { go() }
                    Button("前往") { go() }.buttonStyle(.borderedProminent).tint(brandBlue)
                }.padding(10)
                if !notice.isEmpty {
                    Text(notice).font(.caption).foregroundStyle(.green).padding(.bottom, 6)
                }
                WebView(url: $loadURL) { link in
                    dl.add(link)
                    notice = "已加入下载：\(link.prefix(60))…"
                }
            }
            .navigationTitle("浏览器")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
    func go() {
        var a = address.trimmingCharacters(in: .whitespaces)
        if a.hasPrefix("magnet:") { dl.add(a); notice = "磁力已加入下载"; return }
        if !a.hasPrefix("http://") && !a.hasPrefix("https://") { a = "https://" + a }
        loadURL = URL(string: a)
    }
}

struct WebView: UIViewRepresentable {
    @Binding var url: URL?
    var onDownloadLink: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onDownloadLink: onDownloadLink) }
    func makeUIView(context: Context) -> WKWebView {
        let wv = WKWebView()
        wv.navigationDelegate = context.coordinator
        if let u = url { wv.load(URLRequest(url: u)) }
        return wv
    }
    func updateUIView(_ wv: WKWebView, context: Context) {
        if let u = url, wv.url != u { wv.load(URLRequest(url: u)) }
    }
    final class Coordinator: NSObject, WKNavigationDelegate {
        let onDownloadLink: (String) -> Void
        init(onDownloadLink: @escaping (String) -> Void) { self.onDownloadLink = onDownloadLink }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let u = navigationAction.request.url {
                let ext = u.pathExtension.lowercased()
                if u.scheme == "magnet" || ["zip","rar","7z","mp4","mkv","mov","avi","mp3","pdf","ipa","apk","dmg","iso","torrent"].contains(ext) {
                    onDownloadLink(u.absoluteString)
                    decisionHandler(.cancel)
                    return
                }
            }
            decisionHandler(.allow)
        }
    }
}

struct WatchItem: Identifiable, Codable {
    var id = UUID()
    var code: String
    var site: String
    var found: Bool = false
    var magnet: String = ""
    var lastCheck: String = "未检查"
}

struct WatchTabView: View {
    @ObservedObject var dl: Downloader
    @State var items: [WatchItem] = []
    @State var code = ""
    @State var site = "https://ltxlib.dpdns.org"
    @State var checking = false
    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack {
                    TextField("输入番号，如 ABC-123", text: $code).textFieldStyle(.roundedBorder).autocapitalization(.allCharacters)
                    Button("关注") {
                        let c = code.trimmingCharacters(in: .whitespaces).uppercased()
                        guard !c.isEmpty else { return }
                        items.insert(WatchItem(code: c, site: site), at: 0); code = ""; save()
                    }.buttonStyle(.borderedProminent).tint(brandBlue)
                }
                TextField("站点地址", text: $site).textFieldStyle(.roundedBorder).autocapitalization(.none).font(.caption)
                Button { checkAll() } label: {
                    Label(checking ? "检查中…" : "立即检查全部关注", systemImage: "arrow.clockwise")
                }.buttonStyle(.bordered).disabled(checking || items.isEmpty)
                List {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(item.code).font(.headline)
                                Spacer()
                                Text(item.found ? "已出现" : "未出现")
                                    .font(.caption.bold()).foregroundStyle(item.found ? .green : .secondary)
                            }
                            Text("上次检查：\(item.lastCheck)").font(.caption).foregroundStyle(.secondary)
                            if item.found && !item.magnet.isEmpty {
                                HStack(spacing: 14) {
                                    Button { UIPasteboard.general.string = item.magnet } label: { Label("复制磁力", systemImage: "doc.on.doc") }
                                    Button { dl.add(item.magnet) } label: { Label("加入下载", systemImage: "arrow.down.circle") }
                                }.font(.caption)
                            }
                        }
                        .swipeActions { Button(role: .destructive) { items.removeAll { $0.id == item.id }; save() } label: { Label("取消关注", systemImage: "trash") } }
                    }
                }
                Text("检查时会打开站点搜索页查找番号；站点有反爬时可能查不到，可在「浏览器」页手动打开确认。")
                    .font(.footnote).foregroundStyle(.secondary)
            }.padding()
            .navigationTitle("番号关注")
            .onAppear { load(); UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
        }
    }
    func save() { if let d = try? JSONEncoder().encode(items) { UserDefaults.standard.set(d, forKey: "watchItems") } }
    func load() {
        if let d = UserDefaults.standard.data(forKey: "watchItems"),
           let v = try? JSONDecoder().decode([WatchItem].self, from: d) { items = v }
    }
    func checkAll() {
        checking = true
        Task {
            for i in items.indices {
                let item = items[i]
                let q = item.code.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? item.code
                let candidates = ["\(item.site)/search?q=\(q)", "\(item.site)/?s=\(q)", "\(item.site)/search/\(q)"]
                var found = false; var magnet = ""
                for c in candidates {
                    guard let u = URL(string: c) else { continue }
                    var req = URLRequest(url: u); req.timeoutInterval = 15
                    req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
                    if let (data, _) = try? await URLSession.shared.data(for: req),
                       let html = String(data: data, encoding: .utf8),
                       html.uppercased().contains(item.code) {
                        found = true
                        if let r = html.range(of: "magnet:\\?xt=urn:btih:[A-Za-z0-9]+", options: .regularExpression) {
                            magnet = String(html[r])
                        }
                        break
                    }
                }
                let wasFound = item.found
                await MainActor.run {
                    items[i].found = found
                    if !magnet.isEmpty { items[i].magnet = magnet }
                    let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm"
                    items[i].lastCheck = f.string(from: Date())
                    save()
                    if found && !wasFound {
                        let content = UNMutableNotificationContent()
                        content.title = "关注的番号出现了"
                        content.body = "\(item.code) 已在站点出现，打开下载器可复制磁力"
                        content.sound = .default
                        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
                        UNUserNotificationCenter.current().add(req)
                    }
                }
            }
            await MainActor.run { checking = false }
        }
    }
}

struct ImageSearchTabView: View {
    @State var imageURL = ""
    @State var pickerItem: PhotosPickerItem? = nil
    @State var picked: UIImage? = nil
    @State var resultURL: URL? = nil
    @State var status = ""
    @State var engineResults: [(String, URL)] = []
    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                Image(systemName: "camera.viewfinder").font(.system(size: 48)).foregroundStyle(brandBlue)
                Text("以图识图 / 反向图片搜索").font(.headline)
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Label("从相册选图搜索", systemImage: "photo.on.rectangle")
                }.buttonStyle(.borderedProminent).tint(brandBlue)
                if let img = picked {
                    Image(uiImage: img).resizable().scaledToFit().frame(height: 160).clipShape(RoundedRectangle(cornerRadius: 12))
                }
                HStack {
                    TextField("或粘贴图片链接", text: $imageURL).textFieldStyle(.roundedBorder).autocapitalization(.none)
                    Button("搜索") { searchByURL() }.buttonStyle(.bordered)
                }
                if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
                ForEach(engineResults, id: \.0) { name, u in
                    Button { resultURL = u } label: { Label("查看 \(name) 结果", systemImage: "magnifyingglass") }
                        .buttonStyle(.bordered)
                }
                Spacer()
            }.padding()
            .navigationTitle("识图")
            .onChange(of: pickerItem) { _, item in
                Task {
                    if let data = try? await item?.loadTransferable(type: Data.self),
                       let img = UIImage(data: data) {
                        picked = img
                        await uploadToLens(data: data)
                    }
                }
            }
            .sheet(item: Binding(get: { resultURL.map { PlayItem(url: $0) } }, set: { resultURL = $0?.url })) { item in
                NavigationStack {
                    WebView(url: .constant(item.url)) { _ in }
                        .navigationTitle("识图结果").navigationBarTitleDisplayMode(.inline)
                }
            }
        }
    }
    func searchByURL() {
        let u = imageURL.trimmingCharacters(in: .whitespaces)
        guard !u.isEmpty, let enc = u.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return }
        engineResults = [
            ("Google Lens", URL(string: "https://lens.google.com/uploadbyurl?url=\(enc)")!),
            ("Yandex", URL(string: "https://yandex.com/images/search?rpt=imageview&url=\(enc)")!),
            ("Bing", URL(string: "https://www.bing.com/images/searchbyimage?imgurl=\(enc)")!)
        ]
        resultURL = engineResults.first?.1
    }
    func uploadToLens(data: Data) async {
        engineResults = []
        status = "正在同时上传 Google / Yandex / Bing 自动寻找…"
        async let g = upload(data: data, to: "https://lens.google.com/v3/upload", field: "encoded_image")
        async let y = upload(data: data, to: "https://yandex.com/images/search?rpt=imageview", field: "upfile")
        async let b = upload(data: data, to: "https://www.bing.com/images/searchbyimage/upload", field: "imgurl")
        let results = await [("Google Lens", g), ("Yandex", y), ("Bing", b)]
        engineResults = results.compactMap { name, u in u.map { (name, $0) } }
        if let first = engineResults.first {
            status = "已找到 \(engineResults.count) 个引擎结果，自动打开 \(first.0)"
            resultURL = first.1
        } else {
            status = "三个引擎都上传失败，试试粘贴图片链接搜索"
        }
    }
    func upload(data: Data, to urlString: String, field: String) async -> URL? {
        let boundary = "Boundary-\(UUID().uuidString)"
        var req = URLRequest(url: URL(string: urlString)!)
        req.httpMethod = "POST"; req.timeoutInterval = 30
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        var body = Data()
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"; filename=\"image.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode < 400 else { return nil }
        return http.url
    }
}

struct MagnetResult: Identifiable, Decodable {
    var id: String
    var name: String
    var info_hash: String
    var seeders: String
    var leechers: String
    var size: String
    var magnet: String { "magnet:?xt=urn:btih:\(info_hash)&dn=\(name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name)" }
}

struct MagnetSearchTabView: View {
    @ObservedObject var dl: Downloader
    @State var query = ""
    @State var results: [MagnetResult] = []
    @State var status = ""
    @State var searching = false
    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack {
                    TextField("输入番号/文字，或粘贴115/PikPak链接", text: $query)
                        .textFieldStyle(.roundedBorder).autocapitalization(.none)
                        .onSubmit { search() }
                    Button("搜索") { search() }.buttonStyle(.borderedProminent).tint(brandBlue).disabled(searching)
                }
                if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
                List(results) { r in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(r.name).font(.subheadline).lineLimit(2)
                        HStack(spacing: 12) {
                            Text("做种 \(r.seeders)").font(.caption.bold()).foregroundStyle(.green)
                            Text("下载 \(r.leechers)").font(.caption).foregroundStyle(.secondary)
                            Text(fmtBytes(Int64(r.size) ?? 0)).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button { UIPasteboard.general.string = r.magnet } label: { Label("复制磁力", systemImage: "doc.on.doc") }.font(.caption)
                            Button { dl.add(r.magnet) } label: { Label("下载", systemImage: "arrow.down.circle.fill") }.font(.caption)
                        }
                    }
                }
            }.padding()
            .navigationTitle("搜磁力")
        }
    }
    func search() {
        var q = query.trimmingCharacters(in: .whitespaces)
        // 115 / PikPak 分享链接：提取文件名/提取码关键词后按名称搜磁力
        if q.contains("115.com") || q.contains("115cdn") || q.contains("pikpak") || q.contains("mypikpak") {
            if let u = URL(string: q) {
                let name = u.lastPathComponent.removingPercentEncoding ?? ""
                let code = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "password" || $0.name == "code" })?.value ?? ""
                q = [name, code].filter { !$0.isEmpty && $0.count > 2 }.joined(separator: " ")
                status = "已识别云盘链接，按文件名搜索磁力…"
            }
        }
        guard !q.isEmpty, let enc = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let u = URL(string: "https://apibay.org/q.php?q=\(enc)&cat=0") else { return }
        searching = true; status = "搜索中…"
        Task {
            do {
                var req = URLRequest(url: u); req.timeoutInterval = 20
                req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
                let (data, _) = try await URLSession.shared.data(for: req)
                let all = try JSONDecoder().decode([MagnetResult].self, from: data)
                // 自动筛选：去掉没做种、哈希无效的，按做种数排序
                let usable = all.filter { (Int($0.seeders) ?? 0) > 0 && $0.info_hash.count >= 32 && $0.id != "0" }
                    .sorted { (Int($0.seeders) ?? 0) > (Int($1.seeders) ?? 0) }
                await MainActor.run {
                    results = usable
                    status = usable.isEmpty ? "没找到能用的磁力（无做种的已自动过滤）" : "找到 \(usable.count) 条可用磁力，已按做种数排序"
                    searching = false
                }
            } catch {
                await MainActor.run { status = "搜索失败：\(error.localizedDescription)"; searching = false }
            }
        }
    }
}

struct CloudTabView: View {
    @ObservedObject var dl: Downloader
    @State var link = ""
    @State var openURL: URL? = nil
    @State var notice = ""
    @State var playURL: URL? = nil
    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    Button { link = UIPasteboard.general.string ?? link } label: { Label("粘贴链接", systemImage: "doc.on.clipboard") }
                        .buttonStyle(.bordered)
                    Button { open(link) } label: { Label("打开并下载", systemImage: "cloud.fill") }
                        .buttonStyle(.borderedProminent).tint(brandBlue)
                }
                TextField("粘贴 115 或 PikPak 分享链接", text: $link)
                    .textFieldStyle(.roundedBorder).autocapitalization(.none)
                HStack(spacing: 10) {
                    Button("115 网盘") { openURL = URL(string: "https://115.com") }.buttonStyle(.bordered)
                    Button("PikPak") { openURL = URL(string: "https://mypikpak.com") }.buttonStyle(.bordered)
                }
                if !notice.isEmpty { Text(notice).font(.caption).foregroundStyle(.green) }
                if let u = openURL {
                    WebView(url: .constant(u)) { dlLink in
                        dl.add(dlLink)
                        notice = "已加入下载列表，完成后保存在本地「文件」页"
                        if ["mp4","mov","m4v"].contains(URL(string: dlLink)?.pathExtension.lowercased() ?? "") {
                            playURL = URL(string: dlLink)
                        }
                    }
                } else {
                    Spacer()
                    Text("粘贴分享链接打开，在页面里登录你自己的账号后点下载，文件下载到手机本地，保存在「文件」页，可在线播放。账号密码只在官网页面输入，本软件不保存。")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Spacer()
                }
            }.padding()
            .navigationTitle("115 / PikPak")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: Binding(get: { playURL.map { PlayItem(url: $0) } }, set: { playURL = $0?.url })) { item in
                PlayerView(url: item.url)
            }
        }
    }
    func open(_ s: String) {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        openURL = URL(string: t.hasPrefix("http") ? t : "https://" + t)
    }
}

// 「发现」页：把搜磁力/浏览器/关注/识图收进一个页签，底部保持 5 个页签，
// 避免 iOS 把超出 5 个的页签藏进「更多」。
struct DiscoverTabView: View {
    @ObservedObject var dl: Downloader
    @Binding var segment: Int
    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $segment) {
                Text("搜磁力").tag(0)
                Text("浏览器").tag(1)
                Text("关注").tag(2)
                Text("识图").tag(3)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)
            switch segment {
            case 1: WebTabView(dl: dl)
            case 2: WatchTabView(dl: dl)
            case 3: ImageSearchTabView()
            default: MagnetSearchTabView(dl: dl)
            }
        }
    }
}
