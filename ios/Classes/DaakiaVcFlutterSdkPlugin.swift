import Flutter
import UIKit
import AVFoundation
import CallKit
import UserNotifications

public class DaakiaVcFlutterSdkPlugin: NSObject, FlutterPlugin {
    private var channel: FlutterMethodChannel?
    private var isInterrupted = false

    // Another app (YouTube, Music, …) took the audio session. Unlike a phone
    // call this must not be fought over: taking the session back while that
    // app still plays pauses it again, over and over. Meeting audio resumes
    // once the other app stops playing or the user returns to the meeting.
    private var isMediaInterrupted = false
    private var mediaResumeTimer: Timer?
    private var quietChecks = 0
    // How many one-second checks in a row the other app must be silent before
    // the meeting takes its audio back, so a video loading or buffering for a
    // moment isn't paused.
    private static let quietChecksToResume = 3

    // Tells a phone or FaceTime call apart from another app playing audio.
    private let callObserver = CXCallObserver()

    // `.allowBluetooth` (Bluetooth HFP). Xcode 26+ deprecates the name in favour
    // of `.allowBluetoothHFP`, which older SDKs don't have; the raw value is the
    // same flag in both, so it builds warning-free on every Xcode.
    private static let allowBluetoothHFP = AVAudioSession.CategoryOptions(rawValue: 0x4)

    public static func register(with registrar: FlutterPluginRegistrar) {
        let ch = FlutterMethodChannel(
            name: "io.daakia/meeting_service",
            binaryMessenger: registrar.messenger()
        )
        let instance = DaakiaVcFlutterSdkPlugin()
        instance.channel = ch
        registrar.addMethodCallDelegate(instance, channel: ch)
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "startMeetingService":
            activateAudioSession()
            registerInterruptionObserver()
            result(nil)
        case "stopMeetingService":
            // Let the video engine manage teardown — we don't force-deactivate here
            // because its internal ref-counting will handle it on disconnect.
            unregisterInterruptionObserver()
            result(nil)
        case "showAutoLeaveAlert":
            let args = call.arguments as? [String: Any]
            showAutoLeaveAlert(
                title: args?["title"] as? String ?? "Are you still in the meeting?",
                body: args?["body"] as? String ?? ""
            )
            result(nil)
        case "cancelAutoLeaveAlert":
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: [DaakiaVcFlutterSdkPlugin.autoLeaveAlertId])
            center.removeDeliveredNotifications(withIdentifiers: [DaakiaVcFlutterSdkPlugin.autoLeaveAlertId])
            result(nil)
        case "getAudioRoute":
            result(DaakiaVcFlutterSdkPlugin.audioRouteSnapshot())
        case "updateMuteState":
            // iOS keeps the audio session alive regardless of mute state — no-op.
            result(nil)
        case "saveFileToDownloads":
            guard let args = call.arguments as? [String: Any],
                  let sourcePath = args["sourcePath"] as? String,
                  let fileName = args["fileName"] as? String else {
                result(FlutterError(code: "INVALID_ARG", message: "sourcePath and fileName are required", details: nil))
                return
            }
            do {
                let savedPath = try saveFileToDownloads(sourcePath: sourcePath, fileName: fileName)
                result(savedPath)
            } catch {
                result(FlutterError(code: "SAVE_ERROR", message: error.localizedDescription, details: nil))
            }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private static let autoLeaveAlertId = "io.daakia.auto_leave_alert"

    // "Are you still in the meeting?" while the app is in the background.
    // No Stay / Leave actions: those would need this SDK to take over the host
    // app's notification delegate. Tapping it opens the meeting, where the
    // prompt shows the time really left. Shown only if the host app already
    // has notification permission; never asks for it mid-meeting.
    private func showAutoLeaveAlert(title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: DaakiaVcFlutterSdkPlugin.autoLeaveAlertId,
                content: content,
                trigger: nil
            )
            center.add(request, withCompletionHandler: nil)
        }
    }

    // Copies a file into the app's Documents/Downloads directory (the only
    // writable persistent location available within the iOS sandbox).
    // Files here are visible in Files > On My iPhone > [App Name] > Downloads
    // when the host app sets UIFileSharingEnabled = YES in its Info.plist.
    private func saveFileToDownloads(sourcePath: String, fileName: String) throws -> String {
        let fileManager = FileManager.default
        let sourceURL = URL(fileURLWithPath: sourcePath)
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        let targetDir = documentsURL.appendingPathComponent("Downloads", isDirectory: true)

        try fileManager.createDirectory(at: targetDir, withIntermediateDirectories: true, attributes: nil)
        let destinationURL = targetDir.appendingPathComponent(fileName)
        if fileManager.fileExists(atPath: destinationURL.path) {
            try fileManager.removeItem(at: destinationURL)
        }
        try fileManager.copyItem(at: sourceURL, to: destinationURL)
        return destinationURL.path
    }

    // Activates the audio session. Returns true on success, false if still interrupted.
    // When force=false (the default), skips reconfiguration if the video engine has already
    // set the session to .playAndRecord — reconfiguring mid-capture disrupts the
    // engine's audio pipeline and causes the mic to go silent despite appearing unmuted.
    // Set force=true only when recovering from a phone-call interruption, where the
    // session must be explicitly reclaimed.
    @discardableResult
    private func activateAudioSession(force: Bool = false) -> Bool {
        let session = AVAudioSession.sharedInstance()
        if !force && session.category == .playAndRecord {
            return true
        }
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .videoChat,
                options: [DaakiaVcFlutterSdkPlugin.allowBluetoothHFP, .allowBluetoothA2DP, .allowAirPlay]
            )
            try session.setActive(true)
            return true
        } catch {
            return false
        }
    }

    private func registerInterruptionObserver() {
        callObserver.setDelegate(self, queue: DispatchQueue.main)
        let session = AVAudioSession.sharedInstance()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: session
        )
        // iOS 16+ often skips AVAudioSessionInterruptionTypeEnded after phone calls.
        // didBecomeActive covers the case where the app was backgrounded during the call.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        // Dynamic Island calls: app stays in foreground the whole time, so
        // didBecomeActive never fires. Route change is the only reliable signal
        // that the call released the audio session.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: session
        )
    }

    private func unregisterInterruptionObserver() {
        let session = AVAudioSession.sharedInstance()
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.interruptionNotification, object: session)
        NotificationCenter.default.removeObserver(self, name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.routeChangeNotification, object: session)
        callObserver.setDelegate(nil, queue: nil)
        isInterrupted = false
        endMediaInterruption()
    }

    private var hasActiveCall: Bool {
        callObserver.calls.contains { !$0.hasEnded }
    }

    // Called by iOS when a phone call (or other audio interruption) begins or ends.
    // On `.ended` we reactivate AVAudioSession and tell Flutter so it can restart
    // the microphone track — without this, the video engine never resumes capturing
    // even though the track is still "enabled" from its perspective.
    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }

        if type == .began {
            if hasActiveCall {
                isInterrupted = true
                channel?.invokeMethod("audioInterruptionBegan", arguments: nil)
            } else {
                DispatchQueue.main.async { [weak self] in self?.beginMediaInterruption() }
            }
            return
        }

        // .ended path — not reliable on iOS 16+ for phone calls; handleAppDidBecomeActive
        // and handleRouteChange are the primary recovery paths.
        guard type == .ended else { return }

        if !isInterrupted {
            // The other app stopped and handed the audio back.
            var shouldResume = false
            if let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt {
                shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                    .contains(.shouldResume)
            }
            if shouldResume {
                DispatchQueue.main.async { [weak self] in self?.resumeAfterMedia() }
            }
            return
        }

        var shouldResume = true
        if let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt {
            shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                .contains(.shouldResume)
        }
        guard shouldResume else { return }

        recoverAudioSession()
    }

    // Fires when the user returns from a backgrounded phone call.
    @objc private func handleAppDidBecomeActive() {
        // Back in the meeting: take the audio back unless the other app is
        // still playing (e.g. a video in picture in picture).
        if isMediaInterrupted && !AVAudioSession.sharedInstance().isOtherAudioPlaying {
            resumeAfterMedia()
        }
        guard isInterrupted else { return }
        recoverAudioSession()
    }

    // Fires when the audio route changes — the only reliable signal when a Dynamic
    // Island call ends while the app stays in the foreground.
    @objc private func handleRouteChange(_ notification: Notification) {
        // Diagnostics: report every route change with the live session state so
        // the Dart side can log what iOS actually routed to (see audio_routing.dart).
        let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
        var snapshot = DaakiaVcFlutterSdkPlugin.audioRouteSnapshot()
        snapshot["reason"] = DaakiaVcFlutterSdkPlugin.routeChangeReasonName(reason)
        DispatchQueue.main.async { [weak self] in
            self?.channel?.invokeMethod("audioRouteChanged", arguments: snapshot)
        }
        guard isInterrupted else { return }
        guard notification.userInfo?[AVAudioSessionRouteChangeReasonKey] is UInt else { return }
        recoverAudioSession()
    }

    static func audioRouteSnapshot() -> [String: Any] {
        let session = AVAudioSession.sharedInstance()
        let ports: ([AVAudioSessionPortDescription]) -> [String] = { list in
            list.map { "\($0.portType.rawValue):\($0.portName)" }
        }
        var options: [String] = []
        let o = session.categoryOptions
        if o.contains(.mixWithOthers) { options.append("mixWithOthers") }
        if o.contains(.duckOthers) { options.append("duckOthers") }
        if o.contains(allowBluetoothHFP) { options.append("allowBluetooth") }
        if o.contains(.allowBluetoothA2DP) { options.append("allowBluetoothA2DP") }
        if o.contains(.allowAirPlay) { options.append("allowAirPlay") }
        if o.contains(.defaultToSpeaker) { options.append("defaultToSpeaker") }
        return [
            "category": session.category.rawValue,
            "mode": session.mode.rawValue,
            "options": options,
            "outputs": ports(session.currentRoute.outputs),
            "inputs": ports(session.currentRoute.inputs),
            "availableInputs": ports(session.availableInputs ?? []),
        ]
    }

    static func routeChangeReasonName(_ raw: UInt) -> String {
        switch AVAudioSession.RouteChangeReason(rawValue: raw) {
        case .newDeviceAvailable: return "newDeviceAvailable"
        case .oldDeviceUnavailable: return "oldDeviceUnavailable"
        case .categoryChange: return "categoryChange"
        case .override: return "override"
        case .wakeFromSleep: return "wakeFromSleep"
        case .noSuitableRouteForCategory: return "noSuitableRouteForCategory"
        case .routeConfigurationChange: return "routeConfigurationChange"
        default: return "unknown(\(raw))"
        }
    }

    // MARK: Another app playing audio

    private func beginMediaInterruption() {
        guard !isInterrupted, !isMediaInterrupted else { return }
        isMediaInterrupted = true
        quietChecks = 0
        mediaResumeTimer?.invalidate()
        mediaResumeTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkOtherAudio()
        }
    }

    private func checkOtherAudio() {
        guard isMediaInterrupted else { return }
        if AVAudioSession.sharedInstance().isOtherAudioPlaying {
            quietChecks = 0
            return
        }
        quietChecks += 1
        if quietChecks >= DaakiaVcFlutterSdkPlugin.quietChecksToResume {
            resumeAfterMedia()
        }
    }

    private func resumeAfterMedia() {
        guard isMediaInterrupted, !isInterrupted else { return }
        // A call iOS reported late (e.g. still ringing): never take the audio
        // from it; hand over to the phone-call handling instead.
        if hasActiveCall {
            endMediaInterruption()
            isInterrupted = true
            channel?.invokeMethod("audioInterruptionBegan", arguments: nil)
            return
        }
        guard activateAudioSession(force: true) else {
            // Still held by someone else; keep waiting.
            quietChecks = 0
            return
        }
        endMediaInterruption()
        // Restores the speaker / earpiece choice, as after a phone call.
        channel?.invokeMethod("audioSessionResumed", arguments: nil)
    }

    private func endMediaInterruption() {
        isMediaInterrupted = false
        quietChecks = 0
        mediaResumeTimer?.invalidate()
        mediaResumeTimer = nil
    }

    private func recoverAudioSession() {
        guard isInterrupted else { return }
        // Do NOT clear isInterrupted yet — only clear it if activation succeeds.
        // This prevents the mic button from unlocking while the call is still active.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, self.isInterrupted else { return }
            if self.activateAudioSession(force: true) {
                // Session is ours again — call has truly ended.
                self.isInterrupted = false
                self.channel?.invokeMethod("audioInterruptionEnded", arguments: nil)
            }
            // If activation failed the call is still active; isInterrupted stays true
            // and the next route change / didBecomeActive will retry.
        }
    }
}

extension DaakiaVcFlutterSdkPlugin: CXCallObserverDelegate {
    // A call that iOS reported only after the interruption began: handle it as
    // a phone call from here on (mic muted, banner shown).
    public func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        guard isMediaInterrupted, !call.hasEnded else { return }
        endMediaInterruption()
        isInterrupted = true
        channel?.invokeMethod("audioInterruptionBegan", arguments: nil)
    }
}
