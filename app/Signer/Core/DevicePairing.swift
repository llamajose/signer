import AVFoundation
import Foundation
import Observation
import UserNotifications

/// Creates a pairing file on this iPhone (iOS 27+): Signer shows up as a
/// computer in Settings › Privacy & Security › Developer Mode, and the user
/// types the code Signer shows.
@MainActor @Observable
final class DevicePairing {
    static let shared = DevicePairing()

    enum State: Equatable {
        case idle
        case waiting
        case connected
        case code(String)
        case done(String)
        case failed(String)
    }

    private(set) var state: State = .idle
    private var service: NetService?
    private var keepAlive: KeepAlive?
    private var task: Task<Void, Never>?

    var isRunning: Bool {
        switch state {
        case .waiting, .connected, .code: true
        default: false
        }
    }

    static var supported: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0))
    }

    func start(portal: PortalModel) {
        guard !isRunning else { return }
        state = .waiting
        keepAlive = KeepAlive()
        keepAlive?.start()
        let bridge = Bridge(owner: self)
        task = Task {
            do {
                let result = try await hostDevicePairing(listener: bridge)
                try portal.savePairingData(result.pairingFile)
                state = .done(result.deviceName)
                notify(title: "Paired", body: "Signer made a pairing file for \(result.deviceName).", id: "pairing-code")
                await portal.testConnection()
            } catch CoreError.Cancelled {
                state = .idle
            } catch {
                state = .failed(PortalModel.message(for: error) ?? error.localizedDescription)
            }
            stopAdvertising()
        }
    }

    func cancel() {
        cancelDevicePairing()
        task?.cancel()
        stopAdvertising()
        state = .idle
    }

    private func stopAdvertising() {
        service?.stop()
        service = nil
        keepAlive?.stop()
        keepAlive = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["pairing-code"])
    }

    fileprivate func advertise(type: String, name: String, port: Int32, txt: [TxtEntry]) {
        let service = NetService(domain: "local.", type: type + ".", name: name, port: port)
        var records: [String: Data] = [:]
        for entry in txt { records[entry.key] = Data(entry.value.utf8) }
        service.setTXTRecord(NetService.data(fromTXTRecord: records))
        service.publish()
        self.service = service
    }

    fileprivate func connected() {
        if case .waiting = state { state = .connected }
    }

    fileprivate func show(code: String) {
        state = .code(code)
        // Visible as a banner while the user is in Settings, and on the Lock Screen.
        notify(title: "Pairing code: \(code)", body: "Type it into Settings to pair with Signer.", id: "pairing-code")
    }

    private func notify(title: String, body: String, id: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    /// Hands Rust's callbacks to the main actor.
    private final class Bridge: PairingHostListener, @unchecked Sendable {
        weak var owner: DevicePairing?
        init(owner: DevicePairing) { self.owner = owner }

        func advertise(serviceType: String, identifier: String, port: UInt16, txt: [TxtEntry]) {
            Task { @MainActor in owner?.advertise(type: serviceType, name: identifier, port: Int32(port), txt: txt) }
        }

        func connected() {
            Task { @MainActor in owner?.connected() }
        }

        func showCode(code: String) {
            Task { @MainActor in owner?.show(code: code) }
        }
    }
}

/// Keeps Signer running while the user is in Settings, by playing silence.
/// Without it iOS suspends Signer a few seconds after it leaves the screen and
/// the iPhone can't reach it to pair.
private final class KeepAlive {
    private var player: AVAudioPlayer?

    func start() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, options: [.mixWithOthers])
        try? session.setActive(true)
        player = try? AVAudioPlayer(data: Self.silence)
        player?.numberOfLoops = -1
        player?.volume = 0
        player?.play()
    }

    func stop() {
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    /// One second of 8 kHz 8-bit mono silence as a WAV file.
    private static let silence: Data = {
        let samples = 8000
        var data = Data()
        func append<T>(_ value: T) { withUnsafeBytes(of: value) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + samples).littleEndian)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16).littleEndian)
        append(UInt16(1).littleEndian); append(UInt16(1).littleEndian)
        append(UInt32(8000).littleEndian); append(UInt32(8000).littleEndian)
        append(UInt16(1).littleEndian); append(UInt16(8).littleEndian)
        data.append(contentsOf: Array("data".utf8)); append(UInt32(samples).littleEndian)
        data.append(Data(repeating: 128, count: samples))
        return data
    }()
}
