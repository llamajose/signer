import Foundation
import Observation
import UIKit

/// One IPA download from a source: either a new app (`get`) or an update for
/// a library app. Persisted so downloads survive Signer being closed by iOS.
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
}

/// Downloads IPAs with a background URLSession: they keep going when Signer
/// is in the background or the phone is locked, and resume after failures.
@MainActor
@Observable
final class DownloadQueue {
    static let sessionIdentifier = "com.llamajose.signer.downloads"

    private(set) var jobs: [DownloadJob] = []
    /// Bytes written / expected, by job ID (not persisted).
    private(set) var bytes: [String: (written: Int64, expected: Int64)] = [:]

    /// Called when a file is ready, with the job and the file's location.
    @ObservationIgnored var onReady: ((DownloadJob) -> Void)?
    @ObservationIgnored var onFailed: ((DownloadJob, String) -> Void)?

    @ObservationIgnored private let delegate = SessionDelegate()
    @ObservationIgnored private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.allowsCellularAccess = true
        config.timeoutIntervalForResource = 6 * 3600
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }()

    init() {
        delegate.queue = self
        load()
        _ = session // reconnect to downloads that kept running while Signer was closed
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

    func fileURL(for job: DownloadJob) -> URL { Self.fileURL(job.id) }

    // MARK: Control

    @discardableResult
    func start(_ job: DownloadJob) -> DownloadJob {
        // One download per app at a time.
        if let existing = jobs.first(where: { $0.key == job.key && $0.state == .downloading }) {
            return existing
        }
        jobs.removeAll { $0.key == job.key }
        jobs.append(job)
        save()
        let task = session.downloadTask(with: job.downloadURL)
        task.taskDescription = job.id
        task.resume()
        Notifier.requestPermission()
        return job
    }

    func retry(_ id: String) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].state = .downloading
        save()
        let resumeURL = Self.resumeURL(id)
        let task: URLSessionDownloadTask
        if let data = try? Data(contentsOf: resumeURL) {
            try? FileManager.default.removeItem(at: resumeURL)
            task = session.downloadTask(withResumeData: data)
        } else {
            task = session.downloadTask(with: jobs[index].downloadURL)
        }
        task.taskDescription = id
        task.resume()
    }

    /// Cancels a running download, or forgets a finished/failed one.
    func remove(_ id: String) {
        session.getAllTasks { tasks in
            tasks.filter { $0.taskDescription == id }.forEach { $0.cancel() }
        }
        jobs.removeAll { $0.id == id }
        bytes[id] = nil
        try? FileManager.default.removeItem(at: Self.fileURL(id))
        try? FileManager.default.removeItem(at: Self.resumeURL(id))
        save()
    }

    /// Hands a ready job's file to the caller and forgets the job (the file stays).
    func take(_ id: String) -> (DownloadJob, URL)? {
        guard let job = job(id), job.state == .ready else { return nil }
        jobs.removeAll { $0.id == id }
        bytes[id] = nil
        save()
        return (job, Self.fileURL(id))
    }

    // MARK: Background session events

    @ObservationIgnored private var backgroundCompletion: (() -> Void)?

    /// From the app delegate when iOS wakes Signer for finished downloads.
    func setBackgroundCompletion(_ handler: @escaping () -> Void) {
        backgroundCompletion = handler
        _ = session
    }

    fileprivate func finishedEvents() {
        backgroundCompletion?()
        backgroundCompletion = nil
    }

    fileprivate func progressed(_ id: String, written: Int64, expected: Int64) {
        guard job(id)?.state == .downloading else { return }
        bytes[id] = (written, expected)
    }

    fileprivate func finished(_ id: String, error: String?) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else {
            try? FileManager.default.removeItem(at: Self.fileURL(id)) // cancelled meanwhile
            return
        }
        bytes[id] = nil
        if let error {
            jobs[index].state = .failed(error)
            save()
            onFailed?(jobs[index], error)
        } else {
            jobs[index].state = .ready
            save()
            onReady?(jobs[index])
        }
    }

    fileprivate func failed(_ id: String, message: String, resumeData: Data?) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        if let resumeData { try? resumeData.write(to: Self.resumeURL(id)) }
        bytes[id] = nil
        jobs[index].state = .failed(message)
        save()
        onFailed?(jobs[index], message)
    }

    /// Downloads marked as running with no task behind them (e.g. the phone
    /// restarted) become failed, so they can be retried.
    private func reconcile() async {
        let tasks = await session.allTasks
        let running = Set(tasks.compactMap(\.taskDescription))
        var changed = false
        for index in jobs.indices where jobs[index].state == .downloading && !running.contains(jobs[index].id) {
            if FileManager.default.fileExists(atPath: Self.fileURL(jobs[index].id).path) {
                jobs[index].state = .ready
            } else {
                jobs[index].state = .failed("Interrupted")
            }
            changed = true
        }
        if changed { save() }
    }

    // MARK: Files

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

    static func fileURL(_ id: String) -> URL {
        directory.appendingPathComponent("\(id).ipa")
    }

    static func resumeURL(_ id: String) -> URL {
        directory.appendingPathComponent("\(id).resume")
    }

    private static var jobsURL: URL { directory.appendingPathComponent("jobs.json") }

    private func load() {
        guard let data = try? Data(contentsOf: Self.jobsURL),
              let saved = try? JSONDecoder().decode([DownloadJob].self, from: data) else { return }
        jobs = saved
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(jobs) else { return }
        try? data.write(to: Self.jobsURL, options: .atomic)
    }
}

/// URLSession calls these on its own queue; results hop to the main actor.
/// The finished file must be moved before `didFinishDownloadingTo` returns.
private final class SessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    weak var queue: DownloadQueue?
    private let destination: (String) -> URL = { id in
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("downloads/\(id).ipa")
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten written: Int64, totalBytesExpectedToWrite expected: Int64) {
        guard let id = downloadTask.taskDescription else { return }
        Task { @MainActor [weak queue] in queue?.progressed(id, written: written, expected: expected) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription else { return }
        var failure: String?
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            failure = "The server answered \(http.statusCode)."
        } else {
            let dest = destination(id)
            try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: dest)
            do {
                try FileManager.default.moveItem(at: location, to: dest)
            } catch {
                failure = "Couldn't save the download: \(error.localizedDescription)"
            }
        }
        let result = failure
        Task { @MainActor [weak queue] in queue?.finished(id, error: result) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let id = task.taskDescription else { return }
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
