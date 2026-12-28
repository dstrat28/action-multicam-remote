#if INSTA360_SDK && !targetEnvironment(simulator)
import CoreBluetooth
import Foundation
import INSCameraServiceSDK

private enum Insta360SDKRuntime {
    static var users = 0
    static func acquire() {
        // The sample initializes the camera manager before Bluetooth use. Its
        // header directs setup through the explicit USB manager, not shared().
        if users == 0 { INSCameraManager.usb().setup() }
        users += 1
    }
    static func release() {
        guard users > 0 else { return }
        users -= 1
        if users == 0 { INSCameraManager.usb().shutdown() }
    }
}

private final class Insta360SDKConnectionDelegate: NSObject, INSBluetoothManagerDelegate {
    let onDisconnect: (INSBluetoothDevice, Error?) -> Void
    init(onDisconnect: @escaping (INSBluetoothDevice, Error?) -> Void) { self.onDisconnect = onDisconnect }
    func device(_ device: INSBluetoothDevice, didDisconnectWithError error: Error?) { onDisconnect(device, error) }
}

/// Each camera owns a vendor Bluetooth manager, device, and command interface.
/// Capture and status commands always use the per-device command interface.
final class Insta360SDKClient: NSObject, BLECameraDeviceClient {
    let cameraID: UUID
    let cameraName: String
    private let cameraModel: CameraModel
    var managesOwnConnection: Bool { true }
    private var manager: INSBluetoothManager?
    private var connectionDelegate: Insta360SDKConnectionDelegate?
    private var holdsRuntime = false
    private var device: INSBluetoothDevice?
    private var commands: INSCameraBasicCommands?
    private var connectTask: Any?
    private var stateObservation: NSKeyValueObservation?
    private var timer: Timer?
    private var generation = UUID()
    private var beganAt: TimeInterval = 0
    private var nextStatusAt: TimeInterval = 0
    private var nextTelemetryAt: TimeInterval = 0
    private var statusQuery: (beganAt: TimeInterval, oneRMode: CaptureMode?, oneRReadToken: UUID?)?
    private struct TelemetryRequest {
        let id = UUID()
        let beganAt: TimeInterval
        var expired = false
    }
    private var telemetryRequest: TelemetryRequest?
    private var ready = false
    private var telemetry = CameraTelemetry()
    private var telemetryAt: TimeInterval?
    private var lastStatusAt: TimeInterval?
    private var recordingElapsedVisible = false
    private var lastPublishedStatus: CameraStatusUpdate?
    private var nextModeErrorLogAt: TimeInterval = 0
    private var lastModeReadback: String?
    private var oneRFeedback = Insta360OneRModeFeedback()
    private var usesOneRZeroPair = false
    private var oneRAcknowledgedModeID: UUID?
    private var oneRProbedCommandID: UUID?
    private var oneRPrefersSeparateReads = false
    private var oneRRecoveryAt: TimeInterval?
    private var lastOneRSeparateReadback: String?
    private let session: Insta360SDKSession
    private let onStatus: (UUID, CameraConnectionState, String?) -> Void
    private let onCameraStatus: (UUID, CameraStatusUpdate) -> Void
    private let onLog: (String) -> Void

    init(cameraID: UUID, cameraName: String, cameraModel: CameraModel,
         onStatus: @escaping (UUID, CameraConnectionState, String?) -> Void,
         onCameraStatus: @escaping (UUID, CameraStatusUpdate) -> Void,
         onLog: @escaping (String) -> Void,
         onCommandCompleted: @escaping (CameraCommandResult) -> Void) {
        self.cameraID = cameraID
        self.cameraName = cameraName
        self.cameraModel = cameraModel
        self.onStatus = onStatus
        self.onCameraStatus = onCameraStatus
        self.onLog = onLog
        session = Insta360SDKSession(cameraID: cameraID, cameraName: cameraName)
        super.init()
        session.onCompletion = { [weak self] result in
            // Commands can change the store's progress without changing the
            // camera. Its next status must be allowed to restore that state.
            self?.lastPublishedStatus = nil
            if case .setMode = result.command {
                self?.log("\(result.command.label): \(result.message)")
            }
            onCommandCompleted(result)
        }
    }

    deinit { disconnectManagedConnection() }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func observeOneRStatus(_ data: Data) {
        guard cameraModel == .insta360OneR, manager != nil else { return }
        let time = now
        let previousDisplay = oneRFeedback.confirmedDisplayMode(at: time)
        oneRFeedback.receive(data, cameraName: cameraName, at: time)
        if usesOneRZeroPair { nextStatusAt = 0 }
        guard let display = oneRFeedback.confirmedDisplayMode(at: time), display != previousDisplay else { return }
        if oneRPrefersSeparateReads, let current = session.currentMode {
            guard (current == .photo) != (display == .photo) else { return }
        } else {
            // Even with the shutter disabled, a second switch supersedes the
            // pending read. Repeated reports of the same mode let it finish.
            guard let statusQuery, oneRPrefersSeparateReads || statusQuery.oneRMode != nil,
                  statusQuery.oneRMode != display else { return }
        }
        session.invalidateMode(discardInFlightRead: true)
        nextStatusAt = 0
        publish()
    }

    private func expireOneRModeIfNeeded() {
        guard usesOneRZeroPair, session.currentMode != oneRFeedback.modeForZeroPair(at: now) else { return }
        session.invalidateMode()
        usesOneRZeroPair = false
    }

    func setRecordingElapsedVisible(_ visible: Bool) {
        guard recordingElapsedVisible != visible else { return }
        recordingElapsedVisible = visible
        if ready { publish() }
    }

    func didConnect() {
        disconnectManagedConnection()
        Insta360SDKRuntime.acquire()
        holdsRuntime = true
        beganAt = now
        let manager = INSBluetoothManager()
        self.manager = manager
        let token = generation
        let delegate = Insta360SDKConnectionDelegate { [weak self] device, error in
            DispatchQueue.main.async {
                guard let self, self.generation == token,
                      UUID(uuidString: device.identifierUUIDStringSafe) == self.cameraID else { return }
                self.fail(error?.localizedDescription ?? "Camera disconnected from SDK Bluetooth.")
            }
        }
        connectionDelegate = delegate
        manager.delegate = delegate
        stateObservation = manager.observe(\.state, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.pump()
            }
        }
        // Tick command deadlines and poll per-device capture status. The
        // vendor's sendHeartbeats API is documented for socket connections;
        // its Bluetooth sample polls capture status instead. Common modes
        // keep our polling active while menus and scrolling track touches.
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.pump() }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        log("Opening per-camera SDK Bluetooth session.")
        pump()
    }

    func didDisconnect(error: Error?) { disconnectManagedConnection() }

    func disconnectManagedConnection() {
        generation = UUID()
        timer?.invalidate()
        timer = nil
        stateObservation = nil
        let oldManager = manager
        manager = nil
        oldManager?.delegate = nil
        connectionDelegate = nil
        if let connectTask { oldManager?.cancelConnect(connectTask) }
        if let device { oldManager?.disconnectDevice(device) }
        oldManager?.stopScan()
        connectTask = nil
        device = nil
        commands = nil
        statusQuery = nil
        telemetryRequest = nil
        nextStatusAt = 0
        nextTelemetryAt = 0
        ready = false
        telemetry = CameraTelemetry()
        telemetryAt = nil
        lastStatusAt = nil
        lastPublishedStatus = nil
        nextModeErrorLogAt = 0
        lastModeReadback = nil
        oneRFeedback = Insta360OneRModeFeedback()
        usesOneRZeroPair = false
        oneRAcknowledgedModeID = nil
        oneRProbedCommandID = nil
        oneRPrefersSeparateReads = false
        oneRRecoveryAt = nil
        lastOneRSeparateReadback = nil
        session.end()
        if holdsRuntime {
            holdsRuntime = false
            Insta360SDKRuntime.release()
        }
    }

    func send(_ command: CameraCommand) -> CameraCommandResult {
        // Even a rejected command can change the store's progress state.
        lastPublishedStatus = nil
        guard ready, let commands else {
            return result(for: command, status: .skipped, message: "SDK Bluetooth is not ready.")
        }
        expireOneRModeIfNeeded()
        // A physical mode switch may precede its display update. Keep a
        // shutter tap tied to this read, never a later poll or connection.
        if statusQuery?.oneRReadToken == session.observationToken || oneRFeedback.selectedMode != nil,
           command == .startRecording || command == .capturePhoto {
            let result = session.send(command, at: now) { [weak self] result in
                guard let self, let commands = self.commands else { return }
                self.dispatch(result, using: commands)
            }
            if result.status == .queued, statusQuery == nil { readStatus() }
            return result
        }
        let result = session.send(command, at: now)
        if result.status == .queued { dispatch(result, using: commands) }
        return result
    }

    private func dispatch(_ result: CameraCommandResult, using commands: INSCameraBasicCommands) {
        let command = result.command
        let token = generation
        let completion: (Error?, [NSNumber]?) -> Void = { [weak self] error, successTypes in
            DispatchQueue.main.async {
                guard let self, self.generation == token, self.session.pendingID == result.id else { return }
                if case let .setMode(mode) = command, self.cameraModel == .insta360OneR {
                    self.oneRFeedback.invalidateMode()
                    self.oneRAcknowledgedModeID = error == nil && successTypes?.contains(Self.modeOption(mode)) == true
                        ? result.id : nil
                    let fields = successTypes?.map(\.stringValue).joined(separator: ",") ?? "nil"
                    self.log("SDK mode write: requested=\(Self.modeOption(mode)), successTypes=[\(fields)], error=\(error?.localizedDescription ?? "none").")
                }
                self.session.accepted(result.id, error: error, at: self.now)
                self.log("\(command.label): \(error?.localizedDescription ?? "SDK accepted; awaiting status").")
                self.nextStatusAt = 0
            }
        }
        switch command {
        case .startRecording:
            commands.startCapture(with: nil) { completion($0, nil) }
        case .stopRecording:
            commands.stopCapture(with: nil) { error, _ in completion(error, nil) }
        case .capturePhoto:
            commands.takePicture(with: nil) { error, _ in completion(error, nil) }
        case .setMode(let mode):
            lastModeReadback = nil
            lastOneRSeparateReadback = nil
            if oneRFeedback.selectedMode != nil { oneRFeedback.invalidateMode() }
            publish()
            let options = INSCameraOptions()
            if mode == .video { options.videoSubMode = 0 } else { options.photoSubMode = 0 }
            commands.setOptions(options, forTypes: [Self.modeOption(mode)], completion: completion)
        default:
            break // Rejected by session.send before any SDK call.
        }
    }

    private static func modeOption(_ mode: CaptureMode) -> NSNumber {
        NSNumber(value: (mode == .video ? INSCameraOptionsType.videoSubMode : .photoSubMode).rawValue)
    }

    private func pump() {
        guard let manager else { return }
        expireOneRModeIfNeeded()
        session.tick(at: now)
        if manager.state == .bluetoothDisable || manager.state == .bluetoothUnauthorized {
            fail("Bluetooth is disabled or unavailable to the SDK.")
            return
        }
        if commands == nil {
            guard now - beganAt < 30 else { fail("SDK Bluetooth connection timed out."); return }
            if manager.state == .ready, connectTask == nil {
                let token = generation
                connectTask = manager.connect(with: cameraID) { [weak self] error, device in
                    DispatchQueue.main.async {
                        guard let self, self.generation == token else { return }
                        guard let device, error == nil,
                              UUID(uuidString: device.identifierUUIDStringSafe) == self.cameraID,
                              let commands = self.manager?.getCommandBy(device) as? INSCameraBasicCommands else {
                            self.fail(error?.localizedDescription ?? "SDK did not return this camera's command interface.")
                            return
                        }
                        self.device = device
                        self.commands = commands
                        self.connectTask = nil
                        self.pump()
                    }
                }
            }
            return
        }
        guard now - (lastStatusAt ?? beganAt) < 30 else {
            fail("SDK has not returned a capture status for 30 seconds.")
            return
        }
        publish()
        if let request = telemetryRequest, !request.expired, now - request.beganAt >= 5 {
            // Keep one outstanding vendor request until it returns. Expiry
            // discards its result without queuing more optional work behind it.
            telemetryRequest?.expired = true
            log("SDK battery/storage request expired; capture polling continues.")
        }
        if let statusQuery {
            if now - statusQuery.beganAt >= 30 { fail("SDK status request timed out; closing the session.") }
            return
        }
        if now >= nextStatusAt {
            readStatus()
        } else if telemetryRequest == nil, now >= nextTelemetryAt, ready, !session.isBusy {
            readTelemetry()
        }
    }

    private func readStatus() {
        guard let commands else { return }
        let time = now
        // If ordinary polls still cannot resolve a stopped camera, try
        // the previously working individual reads again on a fresh poll.
        if let recoveryAt = oneRRecoveryAt, time >= recoveryAt, !session.isBusy,
           session.recordingState == .stopped, session.currentMode == nil {
            oneRPrefersSeparateReads = true
            oneRRecoveryAt = nil
        }
        let token = generation
        let commandID = session.statusCommandID
        // Only the first poll following the mode write can use its acknowledgment.
        let acknowledgedMode = commandID == oneRAcknowledgedModeID ? session.pendingMode : nil
        oneRAcknowledgedModeID = nil
        let observationToken = session.observationToken
        // Cover the whole ONE R poll, including the capture-status request
        // that precedes the individual mode reads.
        let checkBeforeShutter = oneRPrefersSeparateReads || oneRFeedback.selectedMode != nil
        statusQuery = (time, oneRPrefersSeparateReads ? oneRFeedback.confirmedDisplayMode(at: time) : nil,
                       checkBeforeShutter ? observationToken : nil)
        commands.getCurrentCaptureStatus { [weak self] error, status in
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                guard error == nil, let status else {
                    self.statusQuery = nil
                    self.session.cancelWaitingShutter()
                    self.nextStatusAt = self.now + 1
                    self.log("SDK capture status failed: \(error?.localizedDescription ?? "missing status").")
                    return
                }
                let observedAt = self.now
                let recordingState = Insta360SDKSession.recordingState(rawValue: status.state.rawValue)
                let elapsed = UInt32(clamping: status.captureTime)
                let finishMode: (CaptureMode?) -> Void = { [weak self] mode in
                    self?.finishStatus(recordingState, mode: mode, elapsed: elapsed,
                        observedAt: observedAt, commandID: commandID, observationToken: observationToken)
                }
                // Capture status remains the health signal while recording.
                // Mode must be read again for transitions and pending commands.
                if recordingState == .recording, self.session.recordingState == .recording,
                   !self.session.isBusy, let mode = self.session.currentMode {
                    finishMode(mode)
                    return
                }
                if self.oneRPrefersSeparateReads {
                    self.readOneRModeSeparately(token: token, observationToken: observationToken,
                        observedAt: observedAt, afterZeroPair: false, completion: finishMode)
                    return
                }
                let photoType = Self.modeOption(.photo)
                let videoType = Self.modeOption(.video)
                let readMode: (Error?, INSCameraOptions?, [NSNumber]?) -> Void = { [weak self] error, options, successTypes in
                    DispatchQueue.main.async {
                        guard let self, self.validateModeRead(token: token, observationToken: observationToken,
                            observedAt: observedAt) else { return }
                        // The SDK contract says nil error means all requested
                        // options succeeded; successTypes itself is nullable.
                        let successful = error == nil ? [photoType, videoType] : (successTypes ?? [])
                        let photoSubMode = successful.contains(photoType) ? options?.photoSubMode : nil
                        let videoSubMode = successful.contains(videoType) ? options?.videoSubMode : nil
                        let bothReported = error == nil && successTypes?.contains(photoType) == true
                            && successTypes?.contains(videoType) == true
                        let captureMode: CaptureMode?
                        if self.cameraModel == .insta360OneR, photoSubMode == 0, videoSubMode == 0 {
                            if !bothReported && self.oneRFeedback.selectedMode != nil {
                                self.oneRFeedback.invalidateMode()
                            }
                            captureMode = self.oneRFeedback.modeForZeroPair(at: self.now)
                            self.usesOneRZeroPair = captureMode != nil
                        } else {
                            captureMode = Insta360SDKSession.mode(
                                photoSubMode: photoSubMode, videoSubMode: videoSubMode)
                            if captureMode != nil { self.oneRRecoveryAt = nil }
                            self.oneRFeedback.invalidateMode(reportedMode: recordingState == .stopped
                                && photoSubMode != nil && videoSubMode != nil)
                            self.usesOneRZeroPair = false
                        }
                        if self.session.pendingMode != nil || self.cameraModel == .insta360OneR {
                            let fields = successTypes?.map(\.stringValue).joined(separator: ",") ?? "nil"
                            let source = self.oneRFeedback.selectedMode == nil ? "" : " (Multicam selection)"
                            let readback = "photoSubMode=\(photoSubMode.map(String.init) ?? "unavailable"), "
                                + "videoSubMode=\(videoSubMode.map(String.init) ?? "unavailable"), "
                                + "successTypes=[\(fields)], state=\(recordingState.rawValue), "
                                + "mode=\(captureMode?.rawValue ?? "unknown")\(source), error=\(error?.localizedDescription ?? "none")"
                            if readback != self.lastModeReadback {
                                self.log("SDK mode readback: \(readback).")
                                self.lastModeReadback = readback
                            }
                        } else if captureMode == nil, self.now >= self.nextModeErrorLogAt {
                            let values = "photoSubMode=\(photoSubMode.map { String($0) } ?? "unavailable"), videoSubMode=\(videoSubMode.map { String($0) } ?? "unavailable")"
                            self.log("SDK capture mode is unknown (\(values)): \(error?.localizedDescription ?? "unsupported or incomplete mode response").")
                            self.nextModeErrorLogAt = self.now + 30
                        }
                        // A local choice may have been superseded on the camera.
                        // Recheck both fields before releasing this tap, even between polls.
                        if self.session.waitingForShutter, recordingState == .stopped,
                           let selection = self.oneRFeedback.selectedMode {
                            self.statusQuery?.oneRMode = selection
                            self.oneRFeedback.invalidateMode()
                            self.readOneRModeSeparately(token: token, observationToken: observationToken,
                                observedAt: observedAt, afterZeroPair: true, selection: selection, completion: finishMode)
                            return
                        }
                        if self.cameraModel == .insta360OneR, photoSubMode == 0, videoSubMode == 0,
                           let commandID, self.oneRProbedCommandID != commandID,
                           self.session.needsOneRModeProbe(state: recordingState, mode: captureMode) {
                            self.oneRProbedCommandID = commandID
                            self.statusQuery?.oneRMode = self.session.pendingMode ?? .video
                            // Only an explicitly acknowledged mode choice on a stopped
                            // ONE R can qualify. A Start probe never supplies a choice.
                            let selection = bothReported && recordingState == .stopped
                                && self.now - time <= Insta360SDKSession.statusLifetime ? acknowledgedMode : nil
                            self.readOneRModeSeparately(token: token, observationToken: observationToken,
                                observedAt: observedAt, afterZeroPair: true, selection: selection,
                                recording: recordingState == .recording, completion: finishMode)
                            return
                        }
                        finishMode(captureMode)
                    }
                }
                if self.cameraModel == .insta360OneR {
                    // Match the vendor's current-mode request on ONE R.
                    let request = INSCameraRequestOptions()
                    request.timeout = 10
                    self.commands?.getOptionsWithTypes([videoType, photoType], requestOptions: request, completion: readMode)
                } else {
                    self.commands?.getOptionsWithTypes([photoType, videoType], completion: readMode)
                }
            }
        }
    }

    // A superseded or expired poll says nothing about which read method works.
    // Release the query without delivering a mode result to the current command.
    private func validateModeRead(token: UUID, observationToken: UUID, observedAt: TimeInterval) -> Bool {
        guard generation == token else { return false }
        let time = now
        session.tick(at: time)
        guard session.observationToken == observationToken,
              time - observedAt <= Insta360SDKSession.statusLifetime else {
            statusQuery = nil
            session.cancelWaitingShutter()
            nextStatusAt = 0
            publish()
            return false
        }
        return true
    }

    // Older cameras can reply successfully with both families at zero. Try
    // each field separately without resending the command. Only a unique
    // active family qualifies as a verified SDK mode.
    private func readOneRModeSeparately(token: UUID, observationToken: UUID,
                                       observedAt: TimeInterval, afterZeroPair: Bool,
                                       selection: CaptureMode? = nil, recording: Bool = false,
                                       completion: @escaping (CaptureMode?) -> Void) {
        guard let commands else { return }
        let finish: (CaptureMode?) -> Void = { [weak self] mode in
            guard let self else { return }
            // Only recover a read method that previously worked on this
            // connection. A failed first probe retains the usual fallback.
            if mode != nil {
                self.oneRRecoveryAt = nil
            } else if self.oneRPrefersSeparateReads {
                self.oneRRecoveryAt = self.now + Insta360SDKSession.statusLifetime
            }
            self.oneRPrefersSeparateReads = mode != nil && !recording
            // A display or local choice is valid only alongside a fresh combined zero pair.
            let fallback = mode == nil && afterZeroPair ? self.oneRFeedback.modeForZeroPair(at: self.now) : nil
            self.usesOneRZeroPair = fallback != nil
            completion(mode ?? fallback)
        }
        let videoType = Self.modeOption(.video)
        let photoType = Self.modeOption(.photo)
        let request = INSCameraRequestOptions()
        request.timeout = 2
        commands.getOptionsWithTypes([videoType], requestOptions: request) { [weak self] error, options, successTypes in
            DispatchQueue.main.async {
                guard let self, self.validateModeRead(token: token, observationToken: observationToken,
                    observedAt: observedAt) else { return }
                let video = error == nil && (successTypes?.contains(videoType) ?? true) ? options?.videoSubMode : nil
                let videoReported = successTypes?.contains(videoType) == true
                let videoFields = successTypes?.map(\.stringValue).joined(separator: ",") ?? "nil"
                let videoReadback = "videoSubMode=\(video.map(String.init) ?? "unavailable"), successTypes=[\(videoFields)], error=\(error?.localizedDescription ?? "none")"
                guard let video else {
                    self.logOneRSeparateReadback(videoReadback)
                    finish(nil)
                    return
                }
                // Zero is ambiguous on ONE R. A nonzero reply can rule out
                // the previous mode, but cannot enable a shutter on its own.
                if video != 0 && !recording {
                    let possibleMode = video == 100 ? .photo : Insta360SDKSession.videoMode(subMode: video)
                    self.oneRFeedback.discardEvidenceIncompatible(with: possibleMode)
                    // A return to the ruled-out display is a new switch, even
                    // if it matches the display when this poll began.
                    if self.oneRPrefersSeparateReads, self.statusQuery?.oneRMode != possibleMode {
                        self.statusQuery?.oneRMode = nil
                    }
                    if let current = self.session.currentMode, current != possibleMode {
                        self.session.invalidateMode()
                        self.publish()
                    }
                }
                let photoRequest = INSCameraRequestOptions()
                photoRequest.timeout = 2
                commands.getOptionsWithTypes([photoType], requestOptions: photoRequest) { [weak self] error, options, successTypes in
                    DispatchQueue.main.async {
                        guard let self, self.validateModeRead(token: token, observationToken: observationToken,
                            observedAt: observedAt) else { return }
                        let photo = error == nil && (successTypes?.contains(photoType) ?? true) ? options?.photoSubMode : nil
                        let photoFields = successTypes?.map(\.stringValue).joined(separator: ",") ?? "nil"
                        self.logOneRSeparateReadback(videoReadback + "; photoSubMode=\(photo.map(String.init) ?? "unavailable"), successTypes=[\(photoFields)], error=\(error?.localizedDescription ?? "none")")
                        guard let photo else { finish(nil); return }
                        if recording {
                            // Evidence specific to an active clip says nothing about idle mode.
                            finish(photo == 100 ? Insta360SDKSession.videoMode(subMode: video) : nil)
                            return
                        }
                        let bothReported = videoReported && successTypes?.contains(photoType) == true
                        finish(self.oneRFeedback.resolveSeparateMode(photoSubMode: photo, videoSubMode: video,
                            selection: bothReported ? selection : nil))
                    }
                }
            }
        }
    }

    private func logOneRSeparateReadback(_ readback: String) {
        guard readback != lastOneRSeparateReadback else { return }
        lastOneRSeparateReadback = readback
        log("ONE R individual mode reads: \(readback).")
    }

    private func finishStatus(
        _ state: CameraRecordingState, mode: CaptureMode?, elapsed: UInt32,
        observedAt: TimeInterval, commandID: UUID?, observationToken: UUID
    ) {
        statusQuery = nil
        nextStatusAt = now + 1
        session.tick(at: now)
        let accepted = session.observe(state: state, mode: mode, at: observedAt,
            queryCommandID: commandID, queryToken: observationToken, isLocalSelection: oneRFeedback.selectedMode != nil)
        guard accepted else { publish(); return }
        if state == .recording, oneRFeedback.selectedMode == .photo { oneRFeedback.invalidateMode() }
        lastStatusAt = observedAt
        telemetry.recordingElapsedSeconds = elapsed
        if !ready {
            ready = true
            log("SDK Bluetooth ready; capture status received.")
            onStatus(cameraID, .connected, "Insta360 SDK Bluetooth ready (experimental).")
        }
        publish()
    }

    private func readTelemetry() {
        guard let commands else { return }
        let request = TelemetryRequest(beganAt: now)
        telemetryRequest = request
        nextTelemetryAt = now + 30
        let token = generation
        let battery = NSNumber(value: INSCameraOptionsType.batteryStatus.rawValue)
        let storage = NSNumber(value: INSCameraOptionsType.storageState.rawValue)
        let storageList = NSNumber(value: INSCameraOptionsType.storageStateList.rawValue)
        let types = cameraModel == .insta360X6 ? [battery, storage, storageList] : [battery, storage]
        commands.getOptionsWithTypes(types) { [weak self] error, options, successTypes in
            DispatchQueue.main.async {
                guard let self, self.generation == token,
                      let pending = self.telemetryRequest, pending.id == request.id else { return }
                self.telemetryRequest = nil
                guard !pending.expired, self.now - pending.beganAt < 5 else { return }
                let successful = error == nil ? types : (successTypes ?? [])
                guard let options else {
                    self.log("SDK telemetry failed: \(error?.localizedDescription ?? "missing options").")
                    return
                }
                // Partial responses refresh only explicitly successful fields.
                self.telemetry.batteryPercent = nil
                self.telemetry.isExternalPowerConnected = nil
                self.telemetry.storageState = nil
                self.telemetry.storageFreeMB = nil
                self.telemetry.storageTotalMB = nil
                self.telemetry.storageVolumes = []
                if successful.contains(battery), let value = options.batteryStatus,
                   value.batteryScale > 0, (0...value.batteryScale).contains(value.batteryLevel) {
                    self.telemetry.batteryPercent = Int((Double(value.batteryLevel) / Double(value.batteryScale) * 100).rounded())
                    self.telemetry.isExternalPowerConnected = value.powerType == .adapter
                }
                if self.cameraModel == .insta360X6 {
                    // Preserve each reported volume; neither is asserted as primary.
                    if successful.contains(storage), let value = options.cameraStorageStatus {
                        self.telemetry.storageVolumes?.append(self.storageVolume(value, location: .internalStorage))
                    }
                    if successful.contains(storageList),
                       let values = options.storageStateList as? [INSCameraStorageStatus] {
                        let sd = values.filter { $0.cardLocation == .SD }
                        if sd.count == 1 {
                            self.telemetry.storageVolumes?.append(self.storageVolume(sd[0], location: .sdCard))
                        }
                    }
                } else if successful.contains(storage), let value = options.storageStatus {
                    let volume = self.storageVolume(value, location: .sdCard)
                    self.telemetry.storageVolumes = [volume]
                    self.telemetry.storageState = value.cardState == .normal ? "Ready" : "Storage unavailable"
                    self.telemetry.storageFreeMB = volume.freeMB
                    self.telemetry.storageTotalMB = volume.totalMB
                }
                self.telemetryAt = self.now
                self.publish()
            }
        }
    }

    private func storageVolume(_ value: INSCameraStorageStatus, location: CameraStorageVolume.Location) -> CameraStorageVolume {
        if value.cardState == .noCard {
            return .init(location: location, state: location == .sdCard ? .notInserted : .unavailable)
        }
        let readable = value.cardState == .normal || (value.cardState == .noSpace && value.freeSpace == 0)
        if readable, value.freeSpace >= 0, value.totalSpace > 0, value.freeSpace <= value.totalSpace,
           let free = UInt32(exactly: value.freeSpace / 1_048_576),
           let total = UInt32(exactly: value.totalSpace / 1_048_576), total > 0,
           free != .max, total != .max {
            return .init(location: location, freeMB: free, totalMB: total)
        }
        return .init(location: location, state: .unavailable)
    }

    private func publish() {
        var value = telemetry
        if telemetryAt.map({ now - $0 > 75 }) != false {
            value = CameraTelemetry(recordingElapsedSeconds: telemetry.recordingElapsedSeconds)
        }
        if session.statusAt == nil || !recordingElapsedVisible { value.recordingElapsedSeconds = nil }
        // Keep freshness internal; a new display timestamp is not a change.
        value.lastUpdated = nil
        // Neither the old shutter action nor the requested mode is valid
        // during a transition. An active recording must still offer Stop.
        var update = CameraStatusUpdate(recordingState: session.recordingState,
            currentMode: session.pendingMode == nil ? session.currentMode : nil,
            pendingSDKMode: session.pendingMode, telemetry: value, replacesTelemetry: true)
        guard update != lastPublishedStatus else { return }
        lastPublishedStatus = update
        update.telemetry?.lastUpdated = Date()
        onCameraStatus(cameraID, update)
    }

    private func fail(_ message: String) {
        log(message)
        disconnectManagedConnection()
        onCameraStatus(cameraID, CameraStatusUpdate(recordingState: .unknown,
            telemetry: CameraTelemetry(), replacesTelemetry: true))
        onStatus(cameraID, .failed(message), message)
    }

    private func log(_ message: String) { onLog("\(cameraName): Insta360 SDK: \(message)") }
}
#endif
