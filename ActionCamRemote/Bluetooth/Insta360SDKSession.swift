import Foundation

/// ONE R can send a mode frame just before its serial on the remote service.
/// Only the two normal mode frames seen alongside the corresponding 5.7K
/// and 18MP display messages qualify. Never interpret battery or preview data.
struct Insta360OneRModeFeedback {
    private var identityConfirmed = false
    private var allowsLocalSelection = true
    private(set) var selectedMode: CaptureMode?
    private var observation: (mode: CaptureMode, time: TimeInterval)?
    private var displayMatches = false

    mutating func receive(_ data: Data, cameraName: String, at now: TimeInterval) {
        if let identifier = Insta360RemoteProtocol.cameraIdentifier(from: data) {
            identityConfirmed = Insta360CameraNameClassifier.isCredibleCameraName(cameraName)
                && identifier == Insta360RemoteProtocol.wakeIdentifier(from: cameraName)
            if !identityConfirmed { observation = nil }
            return
        }
        if data.count == 11, data.starts(with: [0xFE, 0xEF, 0xFE, 0x02, 0x00, 0x05, 0x00, 0x28, 0x17]) {
            allowsLocalSelection = false
            selectedMode = nil
            displayMatches = false
            switch Array(data.suffix(2)) {
            case [0x01, 0x60]: observation = (.video, now)
            case [0x01, 0x70]: observation = (.photo, now)
            default: observation = nil
            }
            return
        }
        // The selector can describe a preview. Also require a complete,
        // subsequent settings line, not a timer or a remaining-capacity line.
        guard let observation, data.count > 10,
              data.starts(with: [0xFE, 0xEF, 0xFE, 0x10, 0x81]),
              data[data.startIndex + 8] == 0x5E, data[data.startIndex + 9] == 0 else { return }
        displayMatches = false
        guard Int(data[data.startIndex + 5]) == data.count - 6,
              let text = String(data: data.dropFirst(10), encoding: .ascii) else { return }
        let fields = text.split(separator: "|", omittingEmptySubsequences: false)
        guard fields.count == 2, let resolution = fields[0].split(separator: " ").first else { return }
        switch observation.mode {
        case .video:
            displayMatches = resolution.hasSuffix("K") && (Double(resolution.dropLast()) ?? 0) > 0
                && (Int(fields[1]) ?? 0) > 0
        case .photo:
            displayMatches = resolution.hasSuffix("MP") && (Int(resolution.dropLast(2)) ?? 0) > 0
        default: break
        }
    }

    mutating func invalidateMode(reportedMode: Bool = false) {
        if reportedMode { allowsLocalSelection = false }
        observation = nil
        selectedMode = nil
    }

    mutating func discardEvidenceIncompatible(with possibleMode: CaptureMode?) {
        if observation?.mode != possibleMode { observation = nil }
        selectedMode = nil
        allowsLocalSelection = false
    }

    mutating func resolveSeparateMode(photoSubMode: UInt32, videoSubMode: UInt32,
                                      selection: CaptureMode? = nil) -> CaptureMode? {
        // Some standalone ONE R sessions report only zeroes, even after
        // a successful write. Keep the user's choice separate from readback.
        guard photoSubMode != 0 || videoSubMode != 0 else {
            if allowsLocalSelection { selectedMode = selection }
            return nil
        }
        invalidateMode(reportedMode: true)
        let oneActiveFamily = (photoSubMode == 100) != (videoSubMode == 100)
        return oneActiveFamily
            ? Insta360SDKSession.mode(photoSubMode: photoSubMode, videoSubMode: videoSubMode)
            : nil
    }

    func modeForZeroPair(at now: TimeInterval) -> CaptureMode? {
        confirmedDisplayMode(at: now) ?? selectedMode
    }

    func confirmedDisplayMode(at now: TimeInterval) -> CaptureMode? {
        guard identityConfirmed, displayMatches, let observation,
              (0...Insta360SDKSession.statusLifetime).contains(now - observation.time) else { return nil }
        return observation.mode
    }
}

/// Vendor-independent command safety and confirmation, exercised on the host.
final class Insta360SDKSession {
    static let statusLifetime: TimeInterval = 5

    private struct Pending {
        var result: CameraCommandResult
        let queuedAt: TimeInterval
        var acceptedAt: TimeInterval?
        var afterModeRead: ((CameraCommandResult) -> Void)?
        var deadline: TimeInterval {
            queuedAt + (afterModeRead == nil ? 25 : Insta360SDKSession.statusLifetime)
        }
    }

    let cameraID: UUID
    let cameraName: String
    var onCompletion: ((CameraCommandResult) -> Void)?
    private(set) var recordingState: CameraRecordingState = .unknown
    private(set) var currentMode: CaptureMode?
    private(set) var statusAt: TimeInterval?
    private var pending: Pending?
    private(set) var observationToken = UUID()
    var pendingID: UUID? { pending?.result.id }
    var pendingMode: CaptureMode? {
        guard case let .setMode(mode) = pending?.result.command else { return nil }
        return mode
    }
    var isBusy: Bool { pending != nil }
    var waitingForShutter: Bool { pending?.afterModeRead != nil }
    var statusCommandID: UUID? { waitingForShutter ? nil : pendingID }

    func needsOneRModeProbe(state: CameraRecordingState, mode: CaptureMode?) -> Bool {
        guard let pending, pending.acceptedAt != nil else { return false }
        switch pending.result.command {
        case .setMode(let target): return mode != target
        case .startRecording: return state == .recording && !Self.isVideoMode(mode)
        default: return false
        }
    }

    func invalidateMode(discardInFlightRead: Bool = false) {
        currentMode = nil
        if discardInFlightRead {
            observationToken = UUID()
            cancelWaitingShutter()
        }
    }

    func cancelWaitingShutter() {
        if pending?.afterModeRead != nil {
            finish(.failed, "Camera mode could not be verified. No shutter command was sent.")
        }
    }

    init(cameraID: UUID, cameraName: String) {
        self.cameraID = cameraID
        self.cameraName = cameraName
    }

    static func mode(photoSubMode: UInt32?, videoSubMode: UInt32?) -> CaptureMode? {
        // Both requested fields must have been returned successfully. Follow
        // the vendor example's Photo-first priority: (0, 0) is normal Photo.
        guard let photoSubMode, let videoSubMode else { return nil }
        if photoSubMode != 100 {
            // Advanced Photo submodes remain unsupported; do not fall through
            // to Video when the Photo family is active.
            return photoSubMode == 0 ? .photo : nil
        }
        return videoMode(subMode: videoSubMode)
    }

    static func videoMode(subMode: UInt32) -> CaptureMode? {
        // SDK v1.11.3 defines video submodes 0...15 (Normal through PTZ).
        // Values between that range and the inactive sentinel remain unknown.
        guard subMode <= 15 else { return nil }
        return subMode == 0 ? .video : .cameraVideo
    }

    private static func isVideoMode(_ mode: CaptureMode?) -> Bool {
        mode == .video || mode == .cameraVideo
    }

    static func recordingState(rawValue: UInt) -> CameraRecordingState {
        switch rawValue {
        case 0: .stopped
        case 1, 2, 7, 9, 12, 13, 17, 18, 20, 21, 22, 23, 24, 29, 30: .recording
        default: .unknown
        }
    }

    func send(_ command: CameraCommand, at now: TimeInterval,
              afterModeRead: ((CameraCommandResult) -> Void)? = nil) -> CameraCommandResult {
        tick(at: now)
        if command == .stopRecording, let previous = pending?.result.command, previous != .stopRecording {
            finish(.failed, "\(previous.label) confirmation was superseded by explicit Stop; the command will not be repeated.")
        }
        let reason: String?
        if isBusy {
            reason = "Waiting for the previous SDK command to finish."
        } else {
            let fresh = statusAt != nil // tick(at:) has already expired stale observations.
            switch command {
            case .startRecording:
                reason = fresh && recordingState == .stopped && Self.isVideoMode(currentMode)
                    ? nil : "SDK Start requires a fresh stopped status and a video mode."
            case .capturePhoto:
                reason = fresh && recordingState == .stopped && currentMode == .photo
                    ? nil : "SDK Photo requires a fresh stopped status in normal Photo mode."
            case .setMode(let mode):
                reason = fresh && recordingState == .stopped && (mode == .video || mode == .photo)
                    ? nil : "SDK mode changes require a fresh stopped status and normal Video or Photo mode."
            case .stopRecording:
                reason = nil // Explicit Stop is safe even when status is unknown.
            default:
                reason = "This command is not supported by the Insta360 SDK prototype."
            }
        }
        let result = CameraCommandResult(cameraID: cameraID, cameraName: cameraName, command: command,
            status: reason == nil ? .queued : .skipped,
            message: reason ?? "SDK command queued; waiting for camera confirmation.", timestamp: Date())
        if reason == nil {
            // Only a shutter waiting for an in-flight mode check may use
            // the current poll. It still needs a new poll after dispatch.
            pending = Pending(result: result, queuedAt: now, afterModeRead: afterModeRead)
            if afterModeRead == nil { observationToken = UUID() }
        }
        return result
    }

    func accepted(_ id: UUID, error: Error?, at now: TimeInterval) {
        guard pendingID == id else { return }
        tick(at: now)
        guard pendingID == id else { return }
        if let error {
            let isCapture: Bool
            switch pending?.result.command {
            case .startRecording, .stopRecording, .capturePhoto: isCapture = true
            default: isCapture = false
            }
            if isCapture {
                recordingState = .unknown
                currentMode = nil
                statusAt = nil
            }
            finish(.failed, isCapture
                ? "SDK capture outcome is unconfirmed: \(error.localizedDescription). Check the camera; no retry was sent."
                : "SDK command failed: \(error.localizedDescription)")
        } else if pending?.result.command == .capturePhoto {
            finish(.sent, "SDK photo request completed. Verify the photo on the camera.")
        } else {
            pending?.acceptedAt = now
            observationToken = UUID()
        }
    }

    @discardableResult
    func observe(state: CameraRecordingState, mode: CaptureMode?, at now: TimeInterval,
                 queryCommandID: UUID?, queryToken: UUID, isLocalSelection: Bool = false) -> Bool {
        guard queryToken == observationToken, queryCommandID == statusCommandID else { return false }
        // These active states identify video capture. Conflicting Photo mode
        // must not turn the UI's Stop control into a disabled Capture button.
        let mode = state == .recording && mode == .photo ? nil : mode
        recordingState = state
        currentMode = mode
        statusAt = now
        tick(at: now)
        if let pending, let dispatch = pending.afterModeRead {
            let matches = pending.result.command == .startRecording ? Self.isVideoMode(mode) : mode == .photo
            guard state == .stopped, matches else {
                cancelWaitingShutter()
                return true
            }
            self.pending?.afterModeRead = nil
            observationToken = UUID()
            dispatch(pending.result)
            return true
        }
        guard let pending, let acceptedAt = pending.acceptedAt, now >= acceptedAt,
              pending.result.id == queryCommandID else { return true }
        let confirmed: Bool
        switch pending.result.command {
        case .startRecording: confirmed = state == .recording && Self.isVideoMode(mode)
        case .stopRecording: confirmed = state == .stopped
        case .setMode(let target):
            confirmed = mode == target && state == .stopped
            if confirmed && isLocalSelection {
                finish(.sent, "\(target.rawValue) selected in Multicam. Camera mode unavailable.")
                return true
            }
        default: confirmed = false
        }
        if confirmed { finish(.sent, "SDK camera status confirmed \(pending.result.command.label).") }
        return true
    }

    func tick(at now: TimeInterval) {
        if let statusAt, now - statusAt > Self.statusLifetime {
            recordingState = .unknown
            currentMode = nil
            self.statusAt = nil
        }
        if let pending, now >= pending.deadline {
            if pending.afterModeRead != nil { cancelWaitingShutter(); return }
            finish(.failed, "SDK command confirmation timed out. Check the camera; the command was not repeated.")
        }
    }

    func end() {
        finish(.failed, "SDK disconnected before the command was confirmed. No command will be replayed.")
        recordingState = .unknown
        currentMode = nil
        statusAt = nil
        observationToken = UUID()
    }

    private func finish(_ status: CameraCommandStatus, _ message: String) {
        guard var result = pending?.result else { return }
        pending = nil
        observationToken = UUID()
        result.status = status
        result.message = message
        onCompletion?(result)
    }
}
