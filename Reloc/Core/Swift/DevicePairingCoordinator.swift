import Foundation
import RelocDeviceBridge
import SwiftUI
import UIKit

private final class DevicePairingContext {
    weak var owner: DevicePairingCoordinator?
    let session: UUID

    init(owner: DevicePairingCoordinator, session: UUID) {
        self.owner = owner
        self.session = session
    }
}

private let devicePairingEventCallback: @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void = { pointer, context in
    guard let pointer, let context else { return }
    let text = String(cString: pointer)
    DispatchQueue.main.async {
        let box = Unmanaged<DevicePairingContext>.fromOpaque(context).takeUnretainedValue()
        let event = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
        box.owner?.receive(event, session: box.session)
        if ["completed", "failed", "cancelled"].contains(event["type"] as? String ?? "") {
            Unmanaged<DevicePairingContext>.fromOpaque(context).release()
        }
    }
}

/// On-device iOS 27+ Remote Pairing responder (`_remotepairing-pairable-host._tcp.`)
/// with Picture-in-Picture floating 6-digit PIN display so the user can pair directly
/// inside iOS `Settings → Privacy & Security → Developer Mode` without a computer.
@MainActor
public final class DevicePairingCoordinator: NSObject, ObservableObject, NetServiceDelegate {
    public static let shared = DevicePairingCoordinator()

    @Published public private(set) var isRunning = false
    @Published public private(set) var stepIndex = 0 // 0=idle, 1=broadcasting, 2=connected/pin, 3=completed
    @Published public private(set) var status: String = ""
    @Published public private(set) var pin: String?
    @Published public private(set) var error: String?

    private var service: NetService?
    private var handle: UInt64 = 0
    private var session: UUID?
    private var cancelReason: String?
    private var background: UIBackgroundTaskIdentifier = .invalid
    private var onSaveRecord: ((Data, Data, String) throws -> Void)?
    private let pip = LocationRefreshPresenter.shared

    private override init() {
        super.init()
    }

    public func start(
        existingRequest: [String: String] = [:],
        onSaveRecord: @escaping (Data, Data, String) throws -> Void
    ) {
        guard !isRunning else { return }
        #if targetEnvironment(simulator)
        let msg = L10n.tr("pairing.error.simulator")
        error = msg
        status = msg
        return
        #else
        self.onSaveRecord = onSaveRecord
        let id = UUID()
        session = id
        isRunning = true
        stepIndex = 1
        pin = nil
        error = nil
        cancelReason = nil
        status = L10n.tr("pairing.status.preparing")

        pip.startPairingGuide()

        do {
            let json = String(decoding: try JSONSerialization.data(withJSONObject: existingRequest), as: UTF8.self)
            background = UIApplication.shared.beginBackgroundTask(withName: "Reloc.DevicePairing") { [weak self] in
                Task { @MainActor in
                    self?.cancel(reason: L10n.tr("pairing.error.background_expired"))
                }
            }
            let context = Unmanaged.passRetained(DevicePairingContext(owner: self, session: id)).toOpaque()
            handle = json.withCString { rl_device_pairing_start($0, devicePairingEventCallback, context) }
            if handle == 0 {
                Unmanaged<DevicePairingContext>.fromOpaque(context).release()
                finish(error: L10n.tr("pairing.error.start_failed"))
            }
        } catch {
            finish(error: error.localizedDescription)
        }
        #endif
    }

    public func toggleFloatingGuide() {
        pip.togglePiP()
    }

    public func cancel(reason: String? = nil) {
        cancelReason = reason
        service?.stop()
        service = nil
        if handle != 0 {
            rl_device_pairing_cancel(handle)
        } else {
            finish(error: reason)
        }
    }

    fileprivate func receive(_ event: [String: Any], session id: UUID) {
        guard session == id else { return }
        switch event["type"] as? String {
        case "ready":
            guard let identifier = event["identifier"] as? String,
                  let port = event["port"] as? Int,
                  (1...65535).contains(port),
                  let txt = event["txt"] as? [String: String] else {
                cancel(reason: L10n.tr("pairing.error.invalid_mdns"))
                return
            }
            let netService = NetService(
                domain: "local.",
                type: "_remotepairing-pairable-host._tcp.",
                name: identifier,
                port: Int32(port)
            )
            netService.includesPeerToPeer = true
            netService.delegate = self
            netService.setTXTRecord(NetService.data(fromTXTRecord: txt.mapValues { Data($0.utf8) }))
            self.service = netService
            netService.publish()
            stepIndex = 1
            status = L10n.tr("pairing.status.goto_settings")
            pip.updatePairingGuide(
                step: 1,
                headline: L10n.tr("pairing.pip.step1.headline"),
                subtitle: L10n.tr("pairing.pip.step1.subtitle")
            )

        case "connected":
            stepIndex = 2
            status = L10n.tr("pairing.status.connected")
            pip.updatePairingGuide(
                step: 2,
                headline: L10n.tr("pairing.pip.step2.headline"),
                subtitle: L10n.tr("pairing.pip.step2.subtitle")
            )

        case "pin":
            guard let pin = event["pin"] as? String else { return }
            self.pin = pin
            stepIndex = 2
            status = L10n.tr("pairing.status.enter_pin")
            RelocTheme.hapticSuccess()
            pip.updatePairingGuide(
                step: 2,
                headline: L10n.tr("pairing.pip.pin.headline"),
                subtitle: L10n.tr("pairing.pip.pin.subtitle"),
                pin: pin
            )

        case "completed":
            guard let encoded = event["record"] as? String,
                  let record = Data(base64Encoded: encoded),
                  let irk = (event["host_irk"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  irk.count == 16,
                  let save = onSaveRecord else {
                finish(error: L10n.tr("pairing.error.incomplete_record"))
                return
            }
            let udid = event["udid"] as? String ?? ""
            do {
                try save(record, irk, udid)
                stepIndex = 3
                RelocTheme.hapticSuccess()
                finish(error: nil, succeeded: true)
                status = L10n.tr("pairing.status.saved")
            } catch {
                finish(error: error.localizedDescription)
            }

        case "failed":
            finish(error: event["error"] as? String ?? L10n.tr("pairing.error.failed"))

        case "cancelled":
            finish(error: cancelReason)

        default:
            break
        }
    }

    private func finish(error: String?, succeeded: Bool = false) {
        self.error = error
        status = error ?? (succeeded ? L10n.tr("pairing.status.saved") : L10n.tr("pairing.status.ended"))
        isRunning = false
        stepIndex = succeeded ? 3 : 0
        pin = nil
        handle = 0
        session = nil
        onSaveRecord = nil
        service?.delegate = nil
        service?.stop()
        service = nil
        if background != .invalid {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        let finalMessage = error ?? (succeeded ? L10n.tr("pairing.pip.done.subtitle") : L10n.tr("pairing.status.ended"))
        pip.finishPairingGuide(succeeded: succeeded, message: finalMessage)
    }

    public nonisolated func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        let code = errorDict[NetService.errorCode]?.intValue ?? 0
        Task { @MainActor in
            guard sender === self.service else { return }
            self.cancel(reason: L10n.format("pairing.error.local_network", code))
        }
    }
}
