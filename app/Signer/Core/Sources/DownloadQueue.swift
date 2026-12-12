import Foundation
import Observation
import UIKit

/// One IPA download: a new app from a source (`get`), an update for a library
/// app, or a pasted link. Persisted so downloads survive Signer being closed.
struct DownloadJob: Codable, Identifiable, Hashable {
    enum Kind: String, Codable { case get, update, link }
    enum State: Codable, Hashable {
        case downloading
        case ready
        case failed(String)
    }

    let id: String
    let kind: Kind
    /// SourceApp.id for `get`, LibraryApp.id for `update`, "link:<url>" for
    /// a pasted link; UI progress key.
    let key: String
    let appName: String
    let version: String
    let sourceURL: URL
    let bundleIdentifier: String
    let downloadURL: URL
    let iconURL: URL?
    var expectedBytes: Int64?
    var state: State = .downloading
    /// Started by auto-update rather than by the user.
    var automatic: Bool?
}

/// Where download files live. Not tied to the main actor: the URLSession
/// delegates use it on their own queues.
enum DownloadPaths {
    static var directory: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        var dir = base.appendingPathComponent("downloads", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
        }
        return dir
    }

    /// The finished IPA.
    static func ipa(_ id: String) -> URL { directory.appendingPathComponent("\(id).ipa") }
    /// Bytes downloaded so far (continued with an HTTP Range request).
    static func part(_ id: String) -> URL { directory.appendingPathComponent("\(id).part") }
    /// Resume data from a failed background download.
    static func resume(_ id: String) -> URL { directory.appendingPathComponent("\(id).resume") }
    static var jobs: URL { directory.appendingPathComponent("jobs.json") }

    static func size(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func removeAll(_ id: String) {
        for url in [ipa(id), part(id), resume(id)] { try? FileManager.default.removeItem(at: url) }
    }
}

/// Downloads IPAs. While Signer is on screen a download runs on a normal
/// (full-speed) connection; when Signer leaves the screen it is handed to a
/// background URLSession that continues from the same byte (HTTP Range), so it
/// keeps going when the phone is locked or iOS closes Signer.
@MainActor
@Observable
final class DownloadQueue {
    static let sessionIdentifier = "com.llamajose.signer.downloads"

    private(set) var jobs: [DownloadJob] = []
    /// Bytes written / expected, by job ID (not persisted).
    private(set) var bytes: [String: (written: Int64, expected: Int64)] = [:]
    /// Smoothed download speed in bytes per second, by job ID.
    private(set) var speeds: [String: Double] = [:]

    @ObservationIgnored var onReady: ((DownloadJob) -> Void)?
    @ObservationIgnored var onFailed: ((DownloadJob, String) -> Void)?
    /// Dynamic Island / Lock Screen progress.
    @ObservationIgnored let activities = DownloadActivities()

    @ObservationIgnored private var samples: [String: (time: Date, bytes: Int64)] = [:]
    @ObservationIgnored private var foregroundTasks: [String: URLSessionDataTask] = [:]
    @ObservationIgnored private let backgroundDelegate = BackgroundDelegate()
    @ObservationIgnored private let foregroundDelegate: ForegroundDelegate
    @ObservationIgnored private let foregroundQueue: OperationQueue
    @ObservationIgnored private lazy var backgroundSession: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.allowsCellularAccess = true
        config.timeoutIntervalForResource = 6 * 3600
        return URLSession(configuration: config, delegate: backgroundDelegate, delegateQueue: nil)
    }()
    @ObservationIgnored private lazy var foregroundSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: foregroundDelegate, delegateQueue: foregroundQueue)
    }()

    init() {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "com.llamajose.signer.downloads.foreground"
        foregroundQueue = queue
        foregroundDelegate = ForegroundDelegate(operationQueue: queue)
        backgroundDelegate.queue = self
        foregroundDelegate.queue = self
        load()
        _ = backgroundSession // reconnect to downloads that kept running while Signer was closed
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handOffToBackground() }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.bringToForeground() }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.bringToForeground() }
        }
        Task { await reconcile() }
    }

    // MARK: Queries

    func job(_ id: String) -> DownloadJob? { jobs.first { $0.id == id } }

    func activeJob(forKey key: String) -> DownloadJob? {
        jobs.first { $0.key == key && $0.state == .downloading }
    }

    func fraction(_ job: DownloadJob) -> Double {
        guard let progress = bytes[job.id] else { return 0 }
        let expected = progress.expected > 0 ? progress.expected : (job.expectedBytes ?? 0)
        return expected > 0 ? min(1, Double(progress.written) / Double(expected)) : 0
    }

    /// Seconds left at the current speed.
    func timeLeft(_ job: DownloadJob) -> TimeInterval? {
        guard let speed = speeds[job.id], speed > 1, let progress = bytes[job.id] else { return nil }
        let expected = progress.expected > 0 ? progress.expected : (job.expectedBytes ?? 0)
        guard expected > progress.written else { return nil }
        return Double(expected - progress.written) / speed
    }

    func fileURL(for job: DownloadJob) -> URL { DownloadPaths.ipa(job.id) }

    // MARK: Control

    @discardableResult
    func start(_ job: DownloadJob) -> DownloadJob {
        // One download per app at a time.
        if let existing = jobs.first(where: { $0.key == job.key && $0.state == .downloading }) {
            return existing
        }
        for old in jobs where old.key == job.key { forget(old.id) }
        jobs.append(job)
        save()
        launch(job.id)
        activities.start(job)
        Notifier.requestPermission()
        return job
    }

    func retry(_ id: String) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].state = .downloading
        save()
        if let data = try? Data(contentsOf: DownloadPaths.resume(id)) {
            // A background download failed part-way: its bytes are in the resume data.
            try? FileManager.default.removeItem(at: DownloadPaths.resume(id))
            let task = backgroundSession.downloadTask(withResumeData: data)
            task.taskDescription = id
            task.resume()
        } else {
            launch(id)
        }
        activities.start(jobs[index])
    }

    /// Cancels a running download, or forgets a finished/failed one.
    func remove(_ id: String) {
        forget(id)
        save()
    }

    /// Hands a ready job's file to the caller and forgets the job (the file stays).
    func take(_ id: String) -> (DownloadJob, URL)? {
        guard let job = job(id), job.state == .ready else { return nil }
        jobs.removeAll { $0.id == id }
        clearProgress(id)
        activities.end(id)
        save()
        return (job, DownloadPaths.ipa(id))
    }

    private func forget(_ id: String) {
        foregroundTasks.removeValue(forKey: id)?.cancel()
        backgroundSession.getAllTasks { tasks in
            tasks.filter { $0.taskDescription == id }.forEach { $0.cancel() }
        }
        jobs.removeAll { $0.id == id }
        clearProgress(id)
        activities.end(id)
        DownloadPaths.removeAll(id)
    }

    private func clearProgress(_ id: String) {
        bytes[id] = nil
        speeds[id] = nil
        samples[id] = nil
    }

    /// Starts (or continues from the partial file) on the connection that fits
    /// Signer's state: full speed when on screen, background session otherwise.
    private func launch(_ id: String) {
        guard let job = job(id) else { return }
        let offset = DownloadPaths.size(DownloadPaths.part(id))
        var request = URLRequest(url: job.downloadURL)
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        if UIApplication.shared.applicationState != .background {
            let task = foregroundSession.dataTask(with: request)
            task.taskDescription = id
            foregroundTasks[id] = task
            task.resume()
        } else {
            let task = backgroundSession.downloadTask(with: request)
            task.taskDescription = id
            task.resume()
        }
    }

    /// Signer left the screen: stop the full-speed downloads and continue each
    /// one in the background session from the byte it reached.
    private func handOffToBackground() {
        let ids = Array(foregroundTasks.keys)
        guard !ids.isEmpty else { return }
        let token = UIApplication.shared.beginBackgroundTask(withName: "download-handoff")
        for id in ids {
            if let job = job(id), let progress = bytes[id] {
                activities.progress(job, written: progress.written, total: progress.expected,
                                    speed: speeds[id], force: true)
            }
        }
        foregroundDelegate.handOff(ids) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                for id in ids where self.job(id)?.state == .downloading {
                    self.launch(id) // app is in the background now → background session
                }
                UIApplication.shared.endBackgroundTask(token)
            }
        }
        for id in ids { foregroundTasks.removeValue(forKey: id)?.cancel() }
    }

    /// Signer is back on screen: take over the background downloads and
    /// continue them at full speed. A running background download writes to a
    /// temp file in Signer's own Caches folder; its bytes so far are copied to
    /// the partial file *before* the task is cancelled (iOS moves the temp file
    /// away on cancel), then a full-speed Range request continues from there.
    private func bringToForeground() {
        backgroundSession.getAllTasks { tasks in
            let running = tasks.compactMap { task -> (String, URLSessionTask)? in
                guard task is URLSessionDownloadTask, task.state == .running, let id = task.taskDescription else { return nil }
                return (id, task)
            }
            guard !running.isEmpty else { return }
            Task { @MainActor [weak self] in self?.adopt(running) }
        }
    }

    /// Downloads being taken over right now (guards against willEnterForeground
    /// and didBecomeActive both firing).
    @ObservationIgnored private var takingOver: Set<String> = []

    private func adopt(_ running: [(String, URLSessionTask)]) {
        for (id, task) in running where job(id)?.state == .downloading {
            guard let download = task as? URLSessionDownloadTask,
                  foregroundTasks[id] == nil, takingOver.insert(id).inserted else { continue }
            let status = (task.response as? HTTPURLResponse)?.statusCode
            backgroundDelegate.beginAdopting(id)
            // Resume data names the exact temp file holding the bytes so far,
            // and iOS keeps that file while the resume data exists.
            download.cancel { [weak self] data in
                Task { @MainActor in self?.finishAdopting(id, resumeData: data, status: status) }
            }
        }
    }

    private func finishAdopting(_ id: String, resumeData: Data?, status: Int?) {
        takingOver.remove(id)
        guard job(id)?.state == .downloading, foregroundTasks[id] == nil else { return }
        let fm = FileManager.default
        if let resumeData, let temp = Self.tempFile(in: resumeData), let status, status == 200 || status == 206 {
            let part = DownloadPaths.part(id)
            do {
                if status == 200 || !fm.fileExists(atPath: part.path) {
                    try? fm.removeItem(at: part)
                    fm.createFile(atPath: part.path, contents: nil)
                }
                let writer = try FileHandle(forWritingTo: part)
                _ = try writer.seekToEnd()
                let reader = try FileHandle(forReadingFrom: temp)
                while let chunk = try reader.read(upToCount: 8 << 20), !chunk.isEmpty {
                    try writer.write(contentsOf: chunk)
                }
                try reader.close()
                try writer.close()
                try? fm.removeItem(at: temp)
                launch(id) // on screen → full speed, from the end of the partial file
                return
            } catch {
                LogStore.shared.append(level: .warn, target: "downloads", message: "Couldn't take over a background download: \(error.localizedDescription)")
            }
        }
        // Couldn't take it over: keep it going in the background from where it was.
        if let resumeData {
            let task = backgroundSession.downloadTask(withResumeData: resumeData)
            task.taskDescription = id
            task.resume()
        } else {
            launch(id)
        }
    }

    /// The CFNetworkDownload temp file a background download's resume data points at.
    private static func tempFile(in resumeData: Data) -> URL? {
        guard let plist = try? PropertyListSerialization.propertyList(from: resumeData, format: nil) else { return nil }
        var names: [String] = []
        func scan(_ value: Any) {
            switch value {
            case let text as String where text.contains("CFNetworkDownload"): names.append(text)
            case let dict as [String: Any]: dict.values.forEach(scan)
            case let array as [Any]: array.forEach(scan)
            default: break
            }
        }
        scan(plist)
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let bundle = Bundle.main.bundleIdentifier else { return nil }
        let tempDir = caches.appendingPathComponent("com.apple.nsurlsessiond/Downloads/\(bundle)", isDirectory: true)
        for name in names {
            let candidates = [URL(fileURLWithPath: name), tempDir.appendingPathComponent((name as NSString).lastPathComponent)]
            if let found = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) { return found }
        }
        return nil
    }

    // MARK: Background session events

    @ObservationIgnored private var backgroundCompletion: (() -> Void)?

    /// From the app delegate when iOS wakes Signer for finished downloads.
    func setBackgroundCompletion(_ handler: @escaping () -> Void) {
        backgroundCompletion = handler
        _ = backgroundSession
    }

    fileprivate func finishedEvents() {
        backgroundCompletion?()
        backgroundCompletion = nil
    }

    fileprivate func progressed(_ id: String, written: Int64, expected: Int64) {
        guard let job = job(id), job.state == .downloading else { return }
        bytes[id] = (written, expected)
        let now = Date()
        if let last = samples[id] {
            let elapsed = now.timeIntervalSince(last.time)
            if elapsed >= 0.5 {
                let instant = Double(max(0, written - last.bytes)) / elapsed
                speeds[id] = speeds[id].map { $0 * 0.7 + instant * 0.3 } ?? instant
                samples[id] = (now, written)
            }
        } else {
            samples[id] = (now, written)
        }
        activities.progress(job, written: written, total: expected > 0 ? expected : (job.expectedBytes ?? 0),
                            speed: speeds[id])
    }

    fileprivate func finished(_ id: String, error: String?) {
        foregroundTasks[id] = nil
        guard let index = jobs.firstIndex(where: { $0.id == id }) else {
            DownloadPaths.removeAll(id) // cancelled meanwhile
            return
        }
        clearProgress(id)
        if let error {
            jobs[index].state = .failed(error)
            save()
            activities.failed(jobs[index], message: error)
            onFailed?(jobs[index], error)
        } else {
            jobs[index].state = .ready
            save()
            activities.ready(jobs[index])
            onReady?(jobs[index])
        }
    }

    fileprivate func failed(_ id: String, message: String, resumeData: Data?) {
        foregroundTasks[id] = nil
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        if let resumeData { try? resumeData.write(to: DownloadPaths.resume(id)) }
        clearProgress(id)
        jobs[index].state = .failed(message)
        save()
        activities.failed(jobs[index], message: message)
        onFailed?(jobs[index], message)
    }

    /// Downloads marked as running with nothing behind them (Signer was closed
    /// during a full-speed download, or the phone restarted) continue from the
    /// partial file.
    private func reconcile() async {
        let tasks = await backgroundSession.allTasks
        let running = Set(tasks.compactMap(\.taskDescription))
        var changed = false
        for job in jobs where job.state == .downloading && !running.contains(job.id) && foregroundTasks[job.id] == nil {
            if FileManager.default.fileExists(atPath: DownloadPaths.ipa(job.id).path) {
                if let index = jobs.firstIndex(where: { $0.id == job.id }) { jobs[index].state = .ready }
                changed = true
            } else {
                launch(job.id)
            }
        }
        if changed { save() }
        // Signer was started (not resumed) while background downloads were running:
        // take them back to full speed now instead of waiting for the next switch.
        if UIApplication.shared.applicationState != .background { bringToForeground() }
    }

    // MARK: Persistence

    private func load() {
        guard let data = try? Data(contentsOf: DownloadPaths.jobs),
              let saved = try? JSONDecoder().decode([DownloadJob].self, from: data) else { return }
        jobs = saved
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(jobs) else { return }
        try? data.write(to: DownloadPaths.jobs, options: .atomic)
    }
}

// MARK: - Full-speed downloads (Signer on screen)

/// Writes a data task straight into `<id>.part`. Everything here runs on the
/// session's serial operation queue.
private final class ForegroundDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    weak var queue: DownloadQueue?
    private let operationQueue: OperationQueue
    private var handles: [String: FileHandle] = [:]
    private var written: [String: Int64] = [:]
    private var expected: [String: Int64] = [:]
    private var lastReport: [String: Date] = [:]
    private var failures: [String: String] = [:]
    private var handedOff: Set<String> = []

    init(operationQueue: OperationQueue) {
        self.operationQueue = operationQueue
    }

    /// Stops writing for these downloads and flushes their files, then calls
    /// `done`. Their cancellation that follows is not reported as a failure.
    func handOff(_ ids: [String], done: @escaping @Sendable () -> Void) {
        operationQueue.addOperation {
            for id in ids {
                self.handedOff.insert(id)
                try? self.handles.removeValue(forKey: id)?.close()
            }
            done()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let id = dataTask.taskDescription, let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        let part = DownloadPaths.part(id)
        var offset: Int64 = 0
        switch http.statusCode {
        case 206:
            offset = DownloadPaths.size(part)
        case 200:
            try? FileManager.default.removeItem(at: part) // server ignored the range: start over
        default:
            failures[id] = "The server answered \(http.statusCode)."
            completionHandler(.cancel)
            return
        }
        if !FileManager.default.fileExists(atPath: part.path) {
            FileManager.default.createFile(atPath: part.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: part) else {
            failures[id] = "Couldn't write the download to storage."
            completionHandler(.cancel)
            return
        }
        _ = try? handle.seekToEnd()
        handles[id] = handle
        written[id] = offset
        expected[id] = response.expectedContentLength > 0 ? offset + response.expectedContentLength : -1
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let id = dataTask.taskDescription, let handle = handles[id] else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            failures[id] = "Couldn't save the download (is storage full?)."
            dataTask.cancel()
            return
        }
        let total = (written[id] ?? 0) + Int64(data.count)
        written[id] = total
        let now = Date()
        if now.timeIntervalSince(lastReport[id] ?? .distantPast) >= 0.25 {
            lastReport[id] = now
            let expectedBytes = expected[id] ?? -1
            Task { @MainActor [weak queue] in queue?.progressed(id, written: total, expected: expectedBytes) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = task.taskDescription else { return }
        try? handles.removeValue(forKey: id)?.close()
        written[id] = nil
        expected[id] = nil
        lastReport[id] = nil
        if handedOff.remove(id) != nil { return } // continued in the background session
        if let failure = failures.removeValue(forKey: id) {
            Task { @MainActor [weak queue] in queue?.finished(id, error: failure) }
            return
        }
        if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return } // removed by the user
            let message = error.localizedDescription
            Task { @MainActor [weak queue] in queue?.failed(id, message: message, resumeData: nil) }
            return
        }
        var failure: String?
        do {
            try? FileManager.default.removeItem(at: DownloadPaths.ipa(id))
            try FileManager.default.moveItem(at: DownloadPaths.part(id), to: DownloadPaths.ipa(id))
        } catch {
            failure = "Couldn't save the download: \(error.localizedDescription)"
        }
        let result = failure
        Task { @MainActor [weak queue] in queue?.finished(id, error: result) }
    }
}

// MARK: - Background downloads (Signer off screen)

/// URLSession calls these on its own queue; results hop to the main actor.
/// The finished file must be moved before `didFinishDownloadingTo` returns.
private final class BackgroundDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    weak var queue: DownloadQueue?
    private let lock = NSLock()
    private var offsets: [String: Int64] = [:]
    /// Downloads being moved back to the full-speed connection; their
    /// cancellation isn't a failure.
    private var adopting: Set<String> = []

    func beginAdopting(_ id: String) {
        lock.lock(); adopting.insert(id); lock.unlock()
    }

    private func offset(_ id: String, task: URLSessionTask) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        if let known = offsets[id] { return known }
        // Only a ranged (206) download continues the partial file.
        let ranged = (task.response as? HTTPURLResponse)?.statusCode == 206
        let value = ranged ? DownloadPaths.size(DownloadPaths.part(id)) : 0
        offsets[id] = value
        return value
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten written: Int64, totalBytesExpectedToWrite expected: Int64) {
        guard let id = downloadTask.taskDescription else { return }
        let base = offset(id, task: downloadTask)
        let total = base + written
        let expectedTotal = expected > 0 ? base + expected : -1
        Task { @MainActor [weak queue] in queue?.progressed(id, written: total, expected: expectedTotal) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription else { return }
        lock.lock(); offsets[id] = nil; lock.unlock()
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        let part = DownloadPaths.part(id)
        let dest = DownloadPaths.ipa(id)
        var failure: String?
        do {
            try? FileManager.default.removeItem(at: dest)
            switch status {
            case 206 where FileManager.default.fileExists(atPath: part.path):
                // The rest of a download that started at full speed: append it.
                let writer = try FileHandle(forWritingTo: part)
                _ = try writer.seekToEnd()
                let reader = try FileHandle(forReadingFrom: location)
                while let chunk = try reader.read(upToCount: 8 << 20), !chunk.isEmpty {
                    try writer.write(contentsOf: chunk)
                }
                try reader.close()
                try writer.close()
                try FileManager.default.moveItem(at: part, to: dest)
            case 200..<300:
                try? FileManager.default.removeItem(at: part)
                try FileManager.default.moveItem(at: location, to: dest)
            default:
                failure = "The server answered \(status)."
            }
        } catch {
            failure = "Couldn't save the download: \(error.localizedDescription)"
        }
        let result = failure
        Task { @MainActor [weak queue] in queue?.finished(id, error: result) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let id = task.taskDescription else { return }
        lock.lock()
        offsets[id] = nil
        let adopted = adopting.remove(id) != nil
        lock.unlock()
        if adopted { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled,
           nsError.userInfo[NSURLSessionDownloadTaskResumeData] == nil {
            return // removed by the user
        }
        let resume = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let message = error.localizedDescription
        Task { @MainActor [weak queue] in queue?.failed(id, message: message, resumeData: resume) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor [weak queue] in queue?.finishedEvents() }
    }
}
