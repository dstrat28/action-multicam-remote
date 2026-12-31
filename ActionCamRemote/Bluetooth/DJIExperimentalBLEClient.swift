import CoreBluetooth
import Foundation

final class DJIExperimentalBLEClient: NSObject, BLECameraDeviceClient {
    enum RSDKWriteDisposition {
        case sent
        case queued
        case skipped
    }

    private static let rSDKConnectionResponseLabel = "protocol connect response"

    private enum RSDKStatusSubscription {
        case awaitingAcknowledgement(UInt16)
        case acknowledgementReceived
    }

    private struct PendingRSDKWrite {
        var packet: Data
        var label: String
        var shouldLog: Bool
    }

    private struct PendingNanoWrite {
        var packet: Data
        var label: String
    }

    let cameraID: UUID
    let cameraName: String
    private(set) var cameraModel: CameraModel

    private weak var peripheral: CBPeripheral?
    private var writeCandidates: [DJIWritableCharacteristic] = []
    private var rSDKWriteCharacteristic: CBCharacteristic?
    private var rSDKNotifyCharacteristic: CBCharacteristic?
    private var rSDKReceiveBuffer = Data()
    private var rSDKSequenceNumber: UInt16 = UInt16.random(in: .min ... .max)
    private var hasSentRSDKConnectionRequest = false
    private var hasCompletedRSDKHandshake = false
    private var hasCompletedLegacyDumlHandshake = false
    private var hasReportedLegacyDumlReady = false
    private var hasReportedRSDKReady = false
    private var rSDKStatusRevision: UInt64 = 0
    private var rSDKStatusSubscription: RSDKStatusSubscription?
    private var pendingRSDKWrites: [PendingRSDKWrite] = []
    private var commandTracker = DJICommandTracker()
    private var commandDeadlineTimer: Timer?
    private var pendingNanoWrites: [PendingNanoWrite] = []
    private var isNanoWriteScheduled = false
    private var lastNanoWriteDate = Date.distantPast
    private var hasStartedNanoSession = false
    // Transport setup and cancellation are independent of DUML packet parsing.
    private enum ActionWakeStage {
        case disabled, requested, discovering, initializing, settling, exchanging, handedOff, cancelled
    }
    private var actionWakeStage: ActionWakeStage
    var requestsExperimentalActionWake: Bool { actionWakeStage != .disabled }
    private static let actionWakeCharacteristics = [DJIRSDKBLEUUID.notifyCharacteristic, DJIRSDKBLEUUID.writeCharacteristic]
    private var ignoreLateWakeDiscovery: Bool {
        actionWakeStage == .cancelled || (requestsExperimentalActionWake && hasReportedRSDKReady)
    }
    private var actionWakeActive: Bool {
        switch actionWakeStage {
        case .discovering, .initializing, .settling, .exchanging: true
        case .disabled, .requested, .handedOff, .cancelled: false
        }
    }
    private var actionWakeProbe = DJIActionWakeProbe()
    private var actionWakeDeadline: Timer?
    private var postVerificationByteCount = 0
    private var hasSentNanoConfigSubscriptions = false
    private var nextNanoConfigSubscriptionID: UInt32 = 0xCBD6
    private var nanoCaptureSettingUpdates: [String: DJINanoProtocol.CaptureSettingUpdate] = [:]
    private var lastNanoCaptureMode: CaptureMode?
    private var nanoKeepAliveTimer: Timer?
    private var nextNanoMetadataAt: TimeInterval = 0
    private var nanoMetadataDeferredUntil: TimeInterval = 0
    private let metadataTime: () -> TimeInterval
    private var silentRSDKStatusSubscriptionSequences: Set<UInt16> = []
    private var dumlRouting: DJIDUMLRouting
    private var sequenceNumber: UInt16 = UInt16.random(in: .min ... .max)
    private var pendingRecordActionsBySequence: [UInt16: RecordAction] = [:]
    private var pendingModeUpdatesBySequence: [UInt16: CaptureMode] = [:]
    private var pendingStatusProbeLabelsBySequence: [UInt16: String] = [:]
    private var pendingRSDKRecordActionsBySequence: [UInt16: RSDKCaptureAction] = [:]
    private var pendingRSDKModeUpdatesBySequence: [UInt16: CaptureMode] = [:]
    private var pendingRSDKModeTransition: CaptureMode?
    private var pendingRSDKModeStatusPayload: Data?
    private var pendingRSDKModeCaptureSettingsFingerprint: [UInt32]?
    private var rSDKModeStatusSettleTimer: Timer?
    private var hasSentInitialStatusProbe = false
    private var statusProbeTimer: Timer?
    private var lastCameraStateSummaryLabel: String?
    private var lastCameraStateSummaryLogDate = Date.distantPast
    private var lastRSDKStatusSummaryLabel: String?
    private var lastRSDKStatusSummaryLogDate = Date.distantPast
    private var lastRSDKBufferedFrameLogLabel: String?
#if DEBUG
    private var gpsWriteAttemptCount = 0
    private var gpsImmediateWriteCount = 0
    private var gpsQueuedWriteCount = 0
    private var gpsFlushedWriteCount = 0
    private var lastGPSDebugLogDate = Date.distantPast
    private var lastGPSNotReadyDebugLogDate = Date.distantPast
    private var lastGPSFlushDebugLogDate = Date.distantPast
    private var hasLoggedGPSFrame = false
    private let gpsDebugLogInterval: TimeInterval = 5
    private var lastRSDKStatusPayload: Data?
    private var lastDumlCameraStatePayload: Data?
#endif
    private let nanoWriteGap: TimeInterval = 0.12
    private var lastVideoRecordTime: UInt32?
    private var lastAction6StatusDiagnosticLabel: String?
    private var lastUnhandledDumlPacketLabel: String?
    private var compactStoppedProtectionUntil = Date.distantPast
    private let onStatus: (UUID, CameraConnectionState, String?) -> Void
    private let onCameraStatus: (UUID, CameraStatusUpdate) -> Void
    private let onProtocolActivity: (UUID) -> Void
    private let onNanoPairingStatus: (UUID, DJINanoProtocol.PairingStatus) -> Void
    private let onLog: (String) -> Void
    private let isInitialPairing: Bool
    private let requiresAwakeRSDKStatus: Bool
    private let onCommandCompleted: (CameraCommandResult) -> Void
    private let onPairingRejected: (UUID, String) -> Void
    private let hasConfirmedAwakeNanoAdvertisement: Bool

    init(
        cameraID: UUID,
        cameraName: String,
        cameraModel: CameraModel,
        peripheral: CBPeripheral,
        onStatus: @escaping (UUID, CameraConnectionState, String?) -> Void,
        onCameraStatus: @escaping (UUID, CameraStatusUpdate) -> Void,
        onProtocolActivity: @escaping (UUID) -> Void,
        onNanoPairingStatus: @escaping (UUID, DJINanoProtocol.PairingStatus) -> Void,
        hasConfirmedAwakeNanoAdvertisement: Bool,
        onLog: @escaping (String) -> Void,
        isInitialPairing: Bool = false,
        requiresAwakeRSDKStatus: Bool = false,
        experimentalActionWake: Bool = false,
        onCommandCompleted: @escaping (CameraCommandResult) -> Void = { _ in },
        onPairingRejected: @escaping (UUID, String) -> Void,
        metadataTime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.cameraID = cameraID
        self.cameraName = cameraName
        self.cameraModel = cameraModel
        self.peripheral = peripheral
        self.dumlRouting = Self.defaultDumlRouting(cameraModel: cameraModel, cameraName: cameraName)
        self.onStatus = onStatus
        self.onCameraStatus = onCameraStatus
        self.onProtocolActivity = onProtocolActivity
        self.onNanoPairingStatus = onNanoPairingStatus
        self.hasConfirmedAwakeNanoAdvertisement = hasConfirmedAwakeNanoAdvertisement
        self.onLog = onLog
        self.isInitialPairing = isInitialPairing
        let tryWake = experimentalActionWake && cameraModel.supportsExperimentalDJIActionWake
        self.actionWakeStage = tryWake ? .requested : .disabled
        self.requiresAwakeRSDKStatus = requiresAwakeRSDKStatus || tryWake
        self.onCommandCompleted = onCommandCompleted
        self.onPairingRejected = onPairingRejected
        self.metadataTime = metadataTime
        super.init()
    }

    deinit {
        actionWakeDeadline?.invalidate()
        commandDeadlineTimer?.invalidate()
        nanoKeepAliveTimer?.invalidate()
        rSDKModeStatusSettleTimer?.invalidate()
        statusProbeTimer?.invalidate()
    }

    func didConnect() {
        guard actionWakeStage != .cancelled else { return }
        peripheral?.delegate = self
        if actionWakeStage == .requested {
            actionWakeStage = .discovering
            actionWakeDeadline = commonModeTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
                guard let self, let peripheral = self.peripheral, self.actionWakeActive else { return }
                self.finishExperimentalActionWake(to: peripheral, reason: "DUML wake window expired")
            }
            onLog("\(cameraName): experimental Action wake BLE link connected; waiting for FFF4/FFF5.")
        }
        peripheral?.discoverServices(requestsExperimentalActionWake ? [DJIRSDKBLEUUID.service] : nil)
        if cameraBehavior.kind == .djiOsmoNano {
            onLog("\(cameraName): DJI Nano BLE connected; discovering legacy DUML characteristics.")
        } else {
            onLog("\(cameraName): DJI BLE connected; discovering R SDK characteristics.")
        }
        onStatus(cameraID, .connecting, "BLE link established; discovering DJI control characteristics.")
    }

    // CoreBluetooth can still deliver callbacks between cancellation and
    // didDisconnect. Retire the experiment synchronously, without a handoff.
    func cancelExperimentalActionWake() {
        guard requestsExperimentalActionWake, actionWakeStage != .cancelled else { return }
        actionWakeStage = .cancelled
        clearExperimentalActionWake()
    }

    private func clearExperimentalActionWake() {
        actionWakeDeadline?.invalidate()
        actionWakeDeadline = nil
        pendingNanoWrites.removeAll()
        _ = actionWakeProbe.finish("DUML exchange ended")
    }

    func didDisconnect(error: Error?) {
        cancelExperimentalActionWake()
        commandDeadlineTimer?.invalidate()
        commandDeadlineTimer = nil
        for entry in commandTracker.removeAll() {
            onCommandCompleted(commandTracker.completed(entry, status: .failed,
                message: "DJI disconnected before the camera acknowledged the command."))
        }
        writeCandidates.removeAll()
        rSDKWriteCharacteristic = nil
        rSDKNotifyCharacteristic = nil
        rSDKReceiveBuffer.removeAll(keepingCapacity: true)
        postVerificationByteCount = 0
        hasSentRSDKConnectionRequest = false
        hasCompletedRSDKHandshake = false
        hasCompletedLegacyDumlHandshake = false
        hasReportedLegacyDumlReady = false
        hasReportedRSDKReady = false
        rSDKStatusSubscription = nil
        pendingRSDKWrites.removeAll()
        pendingNanoWrites.removeAll()
        isNanoWriteScheduled = false
        lastNanoWriteDate = .distantPast
        hasStartedNanoSession = false
        hasSentNanoConfigSubscriptions = false
        nextNanoConfigSubscriptionID = 0xCBD6
        nanoCaptureSettingUpdates.removeAll()
        lastNanoCaptureMode = nil
        nanoKeepAliveTimer?.invalidate()
        nanoKeepAliveTimer = nil
        nextNanoMetadataAt = 0
        nanoMetadataDeferredUntil = 0
        silentRSDKStatusSubscriptionSequences.removeAll()
        pendingRecordActionsBySequence.removeAll()
        pendingModeUpdatesBySequence.removeAll()
        pendingStatusProbeLabelsBySequence.removeAll()
        pendingRSDKRecordActionsBySequence.removeAll()
        pendingRSDKModeUpdatesBySequence.removeAll()
        clearPendingRSDKModeTransition()
        hasSentInitialStatusProbe = false
        statusProbeTimer?.invalidate()
        statusProbeTimer = nil
        lastVideoRecordTime = nil
        lastRSDKStatusSummaryLabel = nil
        lastRSDKStatusSummaryLogDate = .distantPast
        lastRSDKBufferedFrameLogLabel = nil
#if DEBUG
        gpsWriteAttemptCount = 0
        gpsImmediateWriteCount = 0
        gpsQueuedWriteCount = 0
        gpsFlushedWriteCount = 0
        lastGPSDebugLogDate = .distantPast
        lastGPSNotReadyDebugLogDate = .distantPast
        lastGPSFlushDebugLogDate = .distantPast
        hasLoggedGPSFrame = false
        lastRSDKStatusPayload = nil
        lastDumlCameraStatePayload = nil
#endif
        lastAction6StatusDiagnosticLabel = nil
        compactStoppedProtectionUntil = .distantPast
    }

    func canWriteRSDKStopImmediately(for revision: UInt64) -> Bool {
        guard revision == rSDKStatusRevision, hasCompletedRSDKHandshake, let characteristic = rSDKWriteCharacteristic,
              let peripheral, peripheral.state == .connected else { return false }
        return !characteristic.properties.contains(.writeWithoutResponse) || peripheral.canSendWriteWithoutResponse
    }

    func send(_ command: CameraCommand) -> CameraCommandResult {
        guard let peripheral else {
            return result(for: command, status: .failed, message: "DJI peripheral is unavailable.")
        }

        switch command {
        case .startRecording:
            if canUseRSDKControl {
                return sendRSDKRecordCommand(.start, to: peripheral, label: command)
            }
            guard cameraBehavior.usesLegacyDJIControl else {
                return rSDKNotReadyResult(for: command)
            }
            return sendRecordCommand(.start, to: peripheral, label: command)
        case .capturePhoto:
            if canUseRSDKControl {
                return sendRSDKPhotoCaptureCommand(to: peripheral, label: command)
            }
            guard cameraBehavior.kind == .djiOsmoNano else {
                return rSDKNotReadyResult(for: command)
            }
            return sendNanoPhotoCommand(to: peripheral, label: command)
        case .stopRecording:
            if canUseRSDKControl {
                return sendRSDKRecordCommand(.stop, to: peripheral, label: command)
            }
            guard cameraBehavior.usesLegacyDJIControl else {
                return rSDKNotReadyResult(for: command)
            }
            return sendRecordCommand(.stop, to: peripheral, label: command)
        case .addHighlight:
            guard cameraModel.supportsHighlight else {
                return result(
                    for: command,
                    status: .unsupported,
                    message: "Highlight tags are not available on \(cameraModel.rawValue)."
                )
            }
            guard canUseRSDKControl else {
                return rSDKNotReadyResult(for: command)
            }
            return sendRSDKHighlightCommand(to: peripheral, label: command)
        case .toggleRecording:
            return result(for: command, status: .unsupported, message: "DJI toggle record is not safe without camera state confirmation.")
        case let .setMode(mode):
            if canUseRSDKControl {
                guard let modeValue = mode.djiRSDKValue(for: cameraModel) else {
                    return result(
                        for: command,
                        status: .unsupported,
                        message: "\(mode.rawValue) is not available on \(cameraModel.rawValue)."
                    )
                }
                return sendRSDKModeCommand(
                    mode,
                    modeValue: modeValue,
                    to: peripheral,
                    label: command
                )
            }
            guard cameraBehavior.usesLegacyDJIControl else {
                return rSDKNotReadyResult(for: command)
            }
            guard cameraBehavior.kind == .djiOsmoNano,
                  let modeValue = mode.djiNanoValue else {
                return result(
                    for: command,
                    status: .unsupported,
                    message: "\(mode.rawValue) is not mapped for this DJI camera."
                )
            }
            return sendNanoShootingModeCommand(
                mode,
                modeValue: modeValue,
                to: peripheral,
                label: command
            )
        case .keepAlive:
            if canUseRSDKControl {
                sendRSDKStatusSubscription(to: peripheral, shouldLog: true)
                sendRSDKVersionQuery(to: peripheral)
                return result(for: command, status: .sent, message: "Refreshed DJI R SDK status subscription.")
            } else if cameraBehavior.usesLegacyDJIControl {
                sendStatusProbe(to: peripheral, includeExtendedProbes: true, shouldLog: true)
                return result(for: command, status: .sent, message: "Sent DJI diagnostic status probe.")
            }
            return rSDKNotReadyResult(for: command)
        case .cycleMode, .applySetting, .loadGoProPreset:
            return result(
                for: command,
                status: .unsupported,
                message: "DJI settings control needs a proven BLE mapping."
            )
        }
    }

    @discardableResult
    func sendPhoneGPS(_ fix: DJIGPSFix) -> Bool {
        guard canUseRSDKControl,
              let peripheral,
              cameraBehavior.usesDJIRSDKControl else {
#if DEBUG
            logGPSNotReadyIfNeeded()
#endif
            return false
        }

        let payload = DJIGPSPayloadEncoder.payload(for: fix)
        let packet = DJIRSDKPacket.gpsData(
            sequenceNumber: nextRSDKSequence(),
            payload: payload
        )
        let disposition = writeRSDK(
            packet,
            to: peripheral,
            label: "phone GPS",
            shouldLog: false,
            coalescesPendingWrites: true
        )
#if DEBUG
        logGPSWrite(disposition, fix: fix, payload: payload, packet: packet)
#endif
        return disposition != .skipped
    }
}

extension DJIExperimentalBLEClient {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard !ignoreLateWakeDiscovery else { return }
        if let error {
            discoveryFailed(error)
            return
        }

        let services = peripheral.services ?? []
        onLog("\(cameraName): discovered \(services.count) DJI candidate services.")
        services.forEach { service in
            if requestsExperimentalActionWake, service.uuid != DJIRSDKBLEUUID.service { return }
            onLog("\(cameraName): service \(service.uuid.uuidString)")
            peripheral.discoverCharacteristics(requestsExperimentalActionWake ? Self.actionWakeCharacteristics : nil, for: service)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard !ignoreLateWakeDiscovery else { return }
        if let error {
            discoveryFailed(error)
            return
        }
        if requestsExperimentalActionWake, service.uuid != DJIRSDKBLEUUID.service { return }

        service.characteristics?.forEach { characteristic in
            if requestsExperimentalActionWake, !Self.actionWakeCharacteristics.contains(characteristic.uuid) { return }
            let properties = characteristic.properties.debugLabels.joined(separator: ", ")
            onLog("\(cameraName): \(service.uuid.uuidString) / \(characteristic.uuid.uuidString) [\(properties)]")
            trackRSDKCharacteristic(characteristic, in: service, peripheral: peripheral)

            if characteristic.properties.contains(.read) {
                peripheral.readValue(for: characteristic)
            }

            if characteristic.properties.contains(.write) || characteristic.properties.contains(.writeWithoutResponse) {
                let candidate = DJIWritableCharacteristic(serviceUUID: service.uuid, characteristic: characteristic)
                if shouldTrackLegacyWriteCandidate(candidate), !writeCandidates.contains(candidate) {
                    writeCandidates.append(candidate)
                    writeCandidates.sort()
                    onLog("\(cameraName): DJI legacy write candidate \(candidate.debugLabel)")
                }
            }

            if characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }

        if cameraBehavior.kind == .djiOsmoNano,
           rSDKWriteCharacteristic != nil || !writeTargets.isEmpty {
            onStatus(cameraID, .connecting, "DJI Nano control ready; waiting for camera status.")
            if rSDKWriteCharacteristic != nil {
                if rSDKNotifyCharacteristic?.isNotifying == true {
                    startNanoSessionIfReady(to: peripheral)
                }
            } else if hasConfirmedAwakeNanoAdvertisement {
                onLog("\(cameraName): awake Nano advertisement confirmed; requesting legacy camera status.")
                scheduleInitialStatusProbe(to: peripheral)
            }
        } else if actionWakeActive {
            onStatus(cameraID, .connecting, "Trying experimental DJI Action wake. Accept MCAM if prompted.")
        } else if rSDKWriteCharacteristic != nil {
            onStatus(cameraID, .connecting, "DJI R SDK characteristics ready; waiting for protocol handshake.")
        } else if cameraBehavior.usesDJIRSDKControl {
            onStatus(cameraID, .connecting, "Waiting for DJI R SDK control characteristics.")
        }

        bootstrapRSDKIfReady(to: peripheral)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard actionWakeStage != .cancelled, actionWakeStage != .requested else { return }
        if let error {
            onLog("\(cameraName): DJI notification error: \(error.localizedDescription)")
            return
        }

        guard let value = characteristic.value else { return }
        if actionWakeActive {
            guard characteristic.service?.uuid == DJIRSDKBLEUUID.service else { return }
            let channel: DJIActionWakeProbe.Channel
            switch characteristic.uuid {
            case DJIRSDKBLEUUID.notifyCharacteristic: channel = .fff4
            case DJIRSDKBLEUUID.writeCharacteristic: channel = .fff5
            default: return
            }
            let step = actionWakeProbe.receive(value, on: channel)
            applyExperimentalActionWakeStep(step, to: peripheral)
            return
        }
        // A complete late DUML reply can arrive between two R SDK fragments.
        if actionWakeStage == .handedOff, value.first == 0x55, DJINanoProtocol.isValidFrame(value) { return }
        if handleRSDKNotification(value, from: characteristic) {
            return
        }

        // Do not consume late DUML replies or status hints after the experiment.
        // Only the R SDK control path may authorize this camera.
        if requestsExperimentalActionWake { return }

        let dumlFrames = dumlFrames(in: value)
        if !dumlFrames.isEmpty {
            completeLegacyDumlHandshakeIfNeeded(to: peripheral)
        }
        for frame in dumlFrames {
            onProtocolActivity(cameraID)
            updateDumlRouting(from: frame)
            reportNanoPairingStatus(from: frame, to: peripheral)
            acknowledgeNanoRequestIfNeeded(frame, to: peripheral)
            reportLegacyDumlReadyIfNeeded(from: frame)
            applyDumlRecordingHint(from: frame)
            logDumlAck(from: frame)
            logDumlStatusPush(from: frame)
            applyNanoConfigPush(from: frame)
            logUnhandledDumlPacket(from: frame)
        }

        if dumlFrames.isEmpty || dumlFrames.contains(where: shouldLogRawNotification) {
            onLog("\(cameraName): \(characteristic.uuid.uuidString) \(value.hexString)")
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if actionWakeStage == .initializing, characteristic === rSDKNotifyCharacteristic {
            if let error {
                finishExperimentalActionWake(to: peripheral, reason: "FFF4 initialization failed (\(error.localizedDescription))")
                return
            }
            // The camera needs time after the FFF4 value write before it will
            // accept session-open on FFF5. Keep the original deadline running.
            actionWakeStage = .settling
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self, weak peripheral] in
                guard let self, let peripheral, self.peripheral === peripheral,
                      self.actionWakeStage == .settling, peripheral.state == .connected else { return }
                self.actionWakeStage = .exchanging
                let step = self.actionWakeProbe.begin(pairingIdentifier: DJIActionWakeProbe.pairingIdentifier())
                self.applyExperimentalActionWakeStep(step, to: peripheral)
            }
            return
        }
        if let error {
            onLog("\(cameraName): DJI write to \(characteristic.uuid.uuidString) failed: \(error.localizedDescription)")
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if actionWakeActive {
            if let error {
                onLog("\(cameraName): experimental Action wake notify error: \(error.localizedDescription)")
            }
            bootstrapRSDKIfReady(to: peripheral)
            return
        }
        guard characteristic.uuid == DJIRSDKBLEUUID.notifyCharacteristic else { return }

        if let error {
            let protocolName = cameraBehavior.kind == .djiOsmoNano ? "DJI Nano" : "DJI R SDK"
            onLog("\(cameraName): \(protocolName) notify enable failed: \(error.localizedDescription)")
            return
        }

        if characteristic.isNotifying {
            if cameraBehavior.kind == .djiOsmoNano {
                onLog("\(cameraName): DJI Nano notifications enabled on \(characteristic.debugLabel).")
                startNanoSessionIfReady(to: peripheral)
            } else {
                onLog("\(cameraName): DJI R SDK notifications enabled on \(characteristic.debugLabel).")
                bootstrapRSDKIfReady(to: peripheral)
            }
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard actionWakeStage != .cancelled else { return }
        flushPendingRSDKWrites(to: peripheral)
        drainNanoWrites(to: peripheral)
    }
}

private extension DJIExperimentalBLEClient {
    func discoveryFailed(_ error: Error) {
        cancelExperimentalActionWake()
        onStatus(cameraID, .failed(error.localizedDescription), requestsExperimentalActionWake ? error.localizedDescription : nil)
    }

    enum RecordAction {
        case start
        case stop

        var isStarting: Bool { self == .start }
        var isStopping: Bool { self == .stop }
    }

    enum RSDKCaptureAction {
        case recording(RecordAction)
        case photoCapture
    }

    var canUseRSDKControl: Bool {
        actionWakeStage != .cancelled && hasCompletedRSDKHandshake && rSDKWriteCharacteristic != nil
            && (!requestsExperimentalActionWake || hasReportedRSDKReady)
    }

    func rSDKNotReadyResult(for command: CameraCommand) -> CameraCommandResult {
        result(
            for: command,
            status: .skipped,
            message: "DJI R SDK control is not ready. Wait for the camera to finish connecting."
        )
    }

    func startNanoSessionIfReady(to peripheral: CBPeripheral) {
        guard cameraBehavior.kind == .djiOsmoNano,
              !hasStartedNanoSession,
              rSDKWriteCharacteristic != nil,
              rSDKNotifyCharacteristic != nil else {
            return
        }

        hasStartedNanoSession = true
        onLog("\(cameraName): starting paced Nano session and wake sequence on FFF5.")
        onStatus(
            cameraID,
            .connecting,
            "Connecting to your DJI Nano. If asked, choose Accept for \(DJINanoProtocol.pairingDisplayName). The camera may show \(DJINanoProtocol.pairingToken), short for Multicam."
        )

        for command in DJINanoProtocol.wakeSequence {
            enqueueNanoWrite(
                nanoFrame(for: command),
                label: command.label,
                to: peripheral
            )
        }

        startNanoKeepAlive(to: peripheral)
    }

    func nanoFrame(for command: DJINanoProtocol.Command) -> Data {
        let seq = sequenceNumber
        sequenceNumber &+= 1
        return DJINanoProtocol.frame(
            sequenceNumber: seq,
            destination: command.destination,
            commandSet: command.commandSet,
            commandID: command.commandID,
            payload: command.payload
        )
    }

    func enqueueNanoWrite(
        _ packet: Data,
        label: String,
        to peripheral: CBPeripheral,
        priority: Bool = false
    ) {
        if label == DJINanoProtocol.keepAliveCommand.label || label == "Nano status poll" {
            pendingNanoWrites.removeAll { $0.label == label }
        }

        let write = PendingNanoWrite(packet: packet, label: label)
        if priority {
            pendingNanoWrites.insert(write, at: 0)
        } else {
            pendingNanoWrites.append(write)
        }
        drainNanoWrites(to: peripheral)
    }

    func drainNanoWrites(to peripheral: CBPeripheral) {
        guard (cameraBehavior.kind == .djiOsmoNano || actionWakeActive),
              !isNanoWriteScheduled,
              !pendingNanoWrites.isEmpty,
              let characteristic = rSDKWriteCharacteristic,
              characteristic.properties.contains(.writeWithoutResponse),
              peripheral.canSendWriteWithoutResponse else {
            return
        }

        let elapsed = Date().timeIntervalSince(lastNanoWriteDate)
        let delay = max(0, nanoWriteGap - elapsed)
        isNanoWriteScheduled = true

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak peripheral] in
            guard let self, let peripheral, self.peripheral === peripheral else { return }
            self.isNanoWriteScheduled = false
            guard self.cameraBehavior.kind == .djiOsmoNano || self.actionWakeActive,
                  peripheral.state == .connected,
                  peripheral.canSendWriteWithoutResponse,
                  let characteristic = self.rSDKWriteCharacteristic,
                  !self.pendingNanoWrites.isEmpty else {
                return
            }

            let write = self.pendingNanoWrites.removeFirst()
            guard self.validateWakeWrite(write.packet.count, on: peripheral, type: .withoutResponse, label: "DUML") else { return }
            peripheral.writeValue(write.packet, for: characteristic, type: .withoutResponse)
            if self.actionWakeActive { self.actionWakeProbe.didWrite(write.packet) }
            self.lastNanoWriteDate = Date()
            let isPairing = write.packet.byte(at: 9) == 0x07 && write.packet.byte(at: 10) == 0x45
            let detail = isPairing ? "SetPairingPIN (redacted)" : write.packet.hexString
            self.onLog(
                "\(self.cameraName): DJI \(write.label) -> \(characteristic.debugLabel) (withoutResponse) \(detail)"
            )
            self.drainNanoWrites(to: peripheral)
        }
    }

    func startNanoKeepAlive(to peripheral: CBPeripheral) {
        nanoKeepAliveTimer?.invalidate()
        nanoKeepAliveTimer = commonModeTimer(withTimeInterval: 1, repeats: true) { [weak self, weak peripheral] timer in
            guard let self, let peripheral, self.peripheral === peripheral else {
                timer.invalidate()
                return
            }
            let command = DJINanoProtocol.keepAliveCommand
            self.enqueueNanoWrite(
                self.nanoFrame(for: command),
                label: command.label,
                to: peripheral
            )
        }
    }

    func enqueueNanoConfigSubscriptions(to peripheral: CBPeripheral, forceRefresh: Bool = false) {
        guard cameraBehavior.kind == .djiOsmoNano,
              rSDKWriteCharacteristic != nil,
              forceRefresh || !hasSentNanoConfigSubscriptions else {
            return
        }

        if !hasSentNanoConfigSubscriptions {
            let sessionInfo = DJINanoProtocol.sessionInfoCommand
            enqueueNanoWrite(
                nanoFrame(for: sessionInfo),
                label: sessionInfo.label,
                to: peripheral
            )
        }

        let commands = DJINanoProtocol.configSubscriptionCommands(
            startingAt: nextNanoConfigSubscriptionID
        )
        nextNanoConfigSubscriptionID &+= UInt32(commands.count)
        for command in commands {
            enqueueNanoWrite(
                nanoFrame(for: command),
                label: command.label,
                to: peripheral
            )
        }

        hasSentNanoConfigSubscriptions = true
        onLog("\(cameraName): subscribed to Nano capture-setting updates.")
    }

    func acknowledgeNanoRequestIfNeeded(_ value: Data, to peripheral: CBPeripheral) {
        guard cameraBehavior.kind == .djiOsmoNano,
              let request = DJIDUMLIncomingPacket(data: value),
              !request.isResponse,
              request.flags & 0x40 == 0x40 else {
            return
        }

        let payload = request.commandSet == 0x00 && request.commandID == 0x81
            ? DJINanoProtocol.appDeviceInfo
            : request.payload
        let response = DJINanoProtocol.frame(
            sequenceNumber: request.sequenceNumber,
            source: request.receiver,
            destination: request.sender,
            flags: 0xC0,
            commandSet: request.commandSet,
            commandID: request.commandID,
            payload: payload
        )
        enqueueNanoWrite(
            response,
            label: "Nano ACK \(request.commandSet.hexByte)/\(request.commandID.hexByte)",
            to: peripheral,
            priority: true
        )
    }

    func reportNanoPairingStatus(from value: Data, to peripheral: CBPeripheral) {
        guard cameraBehavior.kind == .djiOsmoNano,
              let packet = DJIDUMLIncomingPacket(data: value),
              packet.commandSet == 0x07 else {
            return
        }

        if packet.isResponse,
           packet.commandID == 0x45,
           let status = DJINanoProtocol.pairingStatus(fromSetPairingResponse: packet.payload) {
            onNanoPairingStatus(cameraID, status)
            if status == .alreadyPaired {
                enqueueNanoConfigSubscriptions(to: peripheral)
            }
        } else if !packet.isResponse, packet.commandID == 0x46 {
            onNanoPairingStatus(cameraID, .approved)
            enqueueNanoConfigSubscriptions(to: peripheral)
        }
    }

#if DEBUG
    func logGPSNotReadyIfNeeded(now: Date = Date()) {
        guard now.timeIntervalSince(lastGPSNotReadyDebugLogDate) >= gpsDebugLogInterval else { return }
        lastGPSNotReadyDebugLogDate = now

        let supportedModel = cameraBehavior.usesDJIRSDKControl
        onLog(
            "\(cameraName): GPS debug: not sent; supportedModel=\(supportedModel), peripheral=\(peripheral != nil), handshake=\(hasCompletedRSDKHandshake), writeCharacteristic=\(rSDKWriteCharacteristic?.debugLabel ?? "none")"
        )
    }

    func logGPSWrite(
        _ disposition: RSDKWriteDisposition,
        fix: DJIGPSFix,
        payload: Data,
        packet: Data,
        now: Date = Date()
    ) {
        gpsWriteAttemptCount += 1

        let dispositionLabel: String
        switch disposition {
        case .sent:
            gpsImmediateWriteCount += 1
            dispositionLabel = "handed to CoreBluetooth"
        case .queued:
            gpsQueuedWriteCount += 1
            dispositionLabel = "queued for BLE buffer"
        case .skipped:
            dispositionLabel = "skipped"
        }

        if !hasLoggedGPSFrame {
            hasLoggedGPSFrame = true
            onLog(
                "\(cameraName): GPS debug frame: command=00/17, payload=\(payload.count)B, packet=\(packet.count)B, expectedSize=\(payload.count == 48 && packet.count == 66), bytes=\(packet.hexString)"
            )
        }

        guard now.timeIntervalSince(lastGPSDebugLogDate) >= gpsDebugLogInterval else { return }
        lastGPSDebugLogDate = now
        let fixAge = now.timeIntervalSince(fix.timestamp)
        onLog(
            String(
                format: "%@: GPS debug write #%d: %@; payload=%dB, packet=%dB, fixAge=%.2fs, lat=%.7f, lon=%.7f, hAcc=%.1fm, satellites=%u, immediate=%d, queued=%d, flushed=%d, pending=%d, characteristic=%@",
                cameraName,
                gpsWriteAttemptCount,
                dispositionLabel,
                payload.count,
                packet.count,
                fixAge,
                fix.latitude,
                fix.longitude,
                fix.horizontalAccuracyMeters,
                fix.satelliteCount,
                gpsImmediateWriteCount,
                gpsQueuedWriteCount,
                gpsFlushedWriteCount,
                pendingRSDKWrites.count,
                rSDKWriteCharacteristic?.debugLabel ?? "none"
            )
        )
    }
#endif

    func completeLegacyDumlHandshakeIfNeeded(to peripheral: CBPeripheral) {
        guard cameraBehavior.kind == .djiOsmoNano,
              !hasCompletedRSDKHandshake,
              !hasCompletedLegacyDumlHandshake,
              rSDKWriteCharacteristic != nil || !writeTargets.isEmpty else {
            return
        }

        hasCompletedLegacyDumlHandshake = true
        onLog("\(cameraName): valid DJI DUML activity received; legacy Nano protocol is ready.")
        onStatus(cameraID, .connecting, "DJI Nano protocol detected; waiting for camera status.")
        scheduleInitialStatusProbe(to: peripheral)
        startStatusPolling(to: peripheral)
    }

    func reportLegacyDumlReadyIfNeeded(from value: Data) {
        guard cameraBehavior.kind == .djiOsmoNano,
              hasCompletedLegacyDumlHandshake,
              !hasCompletedRSDKHandshake,
              !hasReportedLegacyDumlReady,
              let packet = DJIDUMLIncomingPacket(data: value) else {
            return
        }

        let isCameraResponse = packet.isResponse && packet.senderType == dumlRouting.cameraAddress & 0x1F
        let isCameraStatePush = !packet.isResponse && packet.isCameraStatePush
        guard isCameraResponse || isCameraStatePush else { return }

        hasReportedLegacyDumlReady = true
        onLog("\(cameraName): DJI Nano returned camera status; legacy control is ready.")
        onStatus(cameraID, .connected, "DJI Nano protocol ready.")
    }

    func shouldTrackLegacyWriteCandidate(_ candidate: DJIWritableCharacteristic) -> Bool {
        cameraBehavior.usesLegacyDJIControl && !candidate.isRSDKControlTarget
    }

    func trackRSDKCharacteristic(
        _ characteristic: CBCharacteristic,
        in service: CBService,
        peripheral: CBPeripheral
    ) {
        guard service.uuid == DJIRSDKBLEUUID.service else { return }

        switch characteristic.uuid {
        case DJIRSDKBLEUUID.writeCharacteristic:
            rSDKWriteCharacteristic = characteristic
            let protocolLabel = cameraBehavior.kind == .djiOsmoNano ? "Nano DUML" : "R SDK"
            onLog("\(cameraName): DJI \(protocolLabel) write characteristic ready on \(characteristic.debugLabel).")
        case DJIRSDKBLEUUID.notifyCharacteristic:
            rSDKNotifyCharacteristic = characteristic
            let protocolLabel = cameraBehavior.kind == .djiOsmoNano ? "Nano DUML" : "R SDK"
            onLog("\(cameraName): DJI \(protocolLabel) notify characteristic ready on \(characteristic.debugLabel).")
            if !requestsExperimentalActionWake,
               characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: characteristic)
            }
        default:
            break
        }
    }

    func bootstrapRSDKIfReady(to peripheral: CBPeripheral) {
        guard actionWakeStage != .cancelled, actionWakeStage != .requested,
              cameraBehavior.kind != .djiOsmoNano else { return }
        if actionWakeActive {
            startExperimentalActionWakeIfReady(to: peripheral)
            return
        }
        guard rSDKWriteCharacteristic != nil, let notify = rSDKNotifyCharacteristic else { return }
        guard notify.isNotifying else { return }
        guard !hasSentRSDKConnectionRequest else { return }

        hasSentRSDKConnectionRequest = true
        sendRSDKConnectionRequest(to: peripheral)
    }

    func startExperimentalActionWakeIfReady(to peripheral: CBPeripheral) {
        guard actionWakeStage == .discovering,
              let write = rSDKWriteCharacteristic, let notify = rSDKNotifyCharacteristic,
              notify.isNotifying else { return }
        if (write.properties.contains(.notify) || write.properties.contains(.indicate)), !write.isNotifying {
            return
        }
        guard write.properties.contains(.writeWithoutResponse) else {
            finishExperimentalActionWake(to: peripheral, reason: "FFF5 does not support DUML writes")
            return
        }
        guard notify.properties.contains(.write) else {
            finishExperimentalActionWake(to: peripheral, reason: "FFF4 does not support session initialization")
            return
        }
        let initialization = Data([0x01, 0x00])
        guard validateWakeWrite(initialization.count, on: peripheral, type: .withResponse, label: "FFF4 initialization") else { return }
        let limit = peripheral.maximumWriteValueLength(for: .withoutResponse)
        onLog("\(cameraName): experimental Action wake FFF5 write limit is \(limit) bytes.")
        actionWakeStage = .initializing
        peripheral.writeValue(initialization, for: notify, type: .withResponse)
    }

    // The camera's handling of split writes is unverified. Fail setup without
    // sending a partial command or treating it as a camera timeout.
    func validateWakeWrite(_ bytes: Int, on peripheral: CBPeripheral, type: CBCharacteristicWriteType, label: String) -> Bool {
        guard requestsExperimentalActionWake, !hasReportedRSDKReady else { return true }
        guard actionWakeStage != .cancelled else { return false }
        let limit = peripheral.maximumWriteValueLength(for: type)
        if bytes <= limit { return true }
        let reason = "Action wake stopped. \(label) requires \(bytes) bytes but the Bluetooth write limit is \(limit) bytes."
        cancelExperimentalActionWake()
        pendingRSDKWrites.removeAll()
        onStatus(cameraID, .failed(reason), reason)
        return false
    }

    func applyExperimentalActionWakeStep(_ step: DJIActionWakeProbe.Step, to peripheral: CBPeripheral) {
        guard actionWakeActive else { return }
        if step.completion == .pairingRejected {
            // Retire the timer and pending writes before the store closes the link.
            cancelExperimentalActionWake()
            onPairingRejected(cameraID, "MCAM pairing declined on the camera. Tap Try Wake to retry.")
            return
        }
        // Check pairing before starting the session. Check again at delivery
        // because the link may be blocked while these packets are queued.
        if let largest = step.writes.lazy.map(\.count).max(),
           !validateWakeWrite(largest, on: peripheral, type: .withoutResponse, label: "DUML") { return }
        if let log = step.log { onLog("\(cameraName): experimental Action wake: \(log).") }
        for packet in step.writes {
            enqueueNanoWrite(packet, label: "experimental Action DUML wake", to: peripheral)
        }
        if step.completion == .handoff {
            finishExperimentalActionWake(to: peripheral, reason: "DUML exchange ended")
        }
    }

    func finishExperimentalActionWake(to peripheral: CBPeripheral, reason: String) {
        guard actionWakeActive else { return }
        actionWakeStage = .handedOff
        clearExperimentalActionWake()
        onLog("\(cameraName): experimental Action wake: \(reason); returning to normal R SDK handshake. Wake is unconfirmed until an awake R SDK status.")
        bootstrapRSDKIfReady(to: peripheral)
    }

    func sendRSDKConnectionRequest(to peripheral: CBPeripheral) {
        let seq = nextRSDKSequence()
        let packet = DJIRSDKPacket.connectionRequest(sequenceNumber: seq, requiresConfirmation: isInitialPairing)
        writeRSDK(packet, to: peripheral, label: "protocol connect request")
    }

    func trackRSDKCommand(sequence: UInt16, commandID: UInt8, result: CameraCommandResult) {
        expireRSDKCommands()
        commandTracker.register(sequence: sequence, commandID: commandID, result: result,
            at: ProcessInfo.processInfo.systemUptime)
        guard commandDeadlineTimer == nil else { return }
        commandDeadlineTimer = commonModeTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.expireRSDKCommands()
        }
    }

    func trackedRSDKSequence(_ packet: Data) -> UInt16? {
        guard packet.count >= 18, packet[12] == 0x1D, [0x03, 0x04].contains(packet[13]) else { return nil }
        return UInt16(packet[8]) | UInt16(packet[9]) << 8
    }

    func expireRSDKCommands() {
        for entry in commandTracker.expire(at: ProcessInfo.processInfo.systemUptime) {
            pendingRSDKRecordActionsBySequence.removeValue(forKey: entry.sequence)
            pendingRSDKModeUpdatesBySequence.removeValue(forKey: entry.sequence)
            let message = entry.wasSent
                ? "DJI did not acknowledge \(entry.result.command.label); check camera status. The command was not repeated."
                : "DJI command expired before Bluetooth delivery; no delayed capture or mode change was sent."
            onLog("\(cameraName): \(message)")
            onCommandCompleted(commandTracker.completed(entry, status: .failed, message: message))
        }
        if commandTracker.isEmpty {
            commandDeadlineTimer?.invalidate()
            commandDeadlineTimer = nil
        }
    }

    func cancelUnsentRSDKStarts() {
        for entry in commandTracker.cancelUnsentStarts() {
            pendingRSDKRecordActionsBySequence.removeValue(forKey: entry.sequence)
            onCommandCompleted(commandTracker.completed(entry, status: .skipped,
                message: "DJI Stop replaced the unsent capture command."))
        }
    }

    func sendRSDKConnectionResponse(to peripheral: CBPeripheral, sequenceNumber: UInt16, cameraReserved: UInt8) {
        let packet = DJIRSDKPacket.connectionResponse(sequenceNumber: sequenceNumber, cameraReserved: cameraReserved)
        let disposition = writeRSDK(packet, to: peripheral, label: Self.rSDKConnectionResponseLabel)
        // After a wake, status is authoritative only after the first verification
        // response reaches CoreBluetooth. A queued response completes on flush.
        if !requestsExperimentalActionWake || disposition == .sent {
            completeRSDKHandshake(to: peripheral)
        }
    }

    func sendRSDKStatusSubscription(to peripheral: CBPeripheral, shouldLog: Bool) {
        guard hasCompletedRSDKHandshake else { return }
        let seq = nextRSDKSequence()
        let packet = DJIRSDKPacket.statusSubscription(sequenceNumber: seq)
        if !shouldLog {
            silentRSDKStatusSubscriptionSequences.insert(seq)
        }
        let disposition = writeRSDK(packet, to: peripheral, label: "status subscription", shouldLog: shouldLog)
        if disposition != .skipped {
            rSDKStatusSubscription = .awaitingAcknowledgement(seq)
        }
    }

    func sendRSDKVersionQuery(to peripheral: CBPeripheral) {
        guard hasCompletedRSDKHandshake else { return }
        let seq = nextRSDKSequence()
        let packet = DJIRSDKPacket.frame(
            sequenceNumber: seq,
            commandType: DJIRSDKCommandType.waitResult,
            commandSet: 0x00,
            commandID: 0x00,
            payload: Data()
        )
        writeRSDK(packet, to: peripheral, label: "version query")
    }

    func sendRSDKRecordCommand(
        _ action: RecordAction,
        to peripheral: CBPeripheral,
        label command: CameraCommand
    ) -> CameraCommandResult {
        if action.isStarting {
            protectAgainstStaleStoppedStatusAfterStart()
        }

        let seq = nextRSDKSequence()
        let packet = DJIRSDKPacket.recordControl(sequenceNumber: seq, isStarting: action.isStarting)
        let commandResult = result(for: command, status: .sent,
            message: "Queued DJI R SDK \(action.isStarting ? "start" : "stop") recording command.")
        if action.isStopping { cancelUnsentRSDKStarts() }
        trackRSDKCommand(sequence: seq, commandID: 0x03, result: commandResult)
        pendingRSDKRecordActionsBySequence[seq] = .recording(action)
        writeRSDK(packet, to: peripheral, label: "R SDK \(action.isStarting ? "start" : "stop") record")

        return commandResult
    }

    func sendRSDKPhotoCaptureCommand(
        to peripheral: CBPeripheral,
        label command: CameraCommand
    ) -> CameraCommandResult {
        let seq = nextRSDKSequence()
        let packet = DJIRSDKPacket.recordControl(sequenceNumber: seq, isStarting: true)
        let commandResult = result(for: command, status: .sent, message: "Queued DJI R SDK photo capture command.")
        trackRSDKCommand(sequence: seq, commandID: 0x03, result: commandResult)
        pendingRSDKRecordActionsBySequence[seq] = .photoCapture
        writeRSDK(packet, to: peripheral, label: "R SDK capture photo")

        return commandResult
    }

    func sendRSDKHighlightCommand(
        to peripheral: CBPeripheral,
        label command: CameraCommand
    ) -> CameraCommandResult {
        let packet = DJIRSDKPacket.highlight(sequenceNumber: nextRSDKSequence())
        let disposition = writeRSDK(packet, to: peripheral, label: "R SDK highlight tag")
        let status: CameraCommandStatus = disposition == .queued ? .queued : .sent
        return result(for: command, status: status, message: "Sent DJI highlight tag.")
    }

    func sendRSDKModeCommand(
        _ mode: CaptureMode,
        modeValue: UInt8,
        to peripheral: CBPeripheral,
        label command: CameraCommand
    ) -> CameraCommandResult {
        let seq = nextRSDKSequence()
        let packet = DJIRSDKPacket.modeSwitch(sequenceNumber: seq, mode: modeValue)
        let commandResult = result(for: command, status: .sent, message: "Queued DJI R SDK capture mode change.")
        trackRSDKCommand(sequence: seq, commandID: 0x04, result: commandResult)
        pendingRSDKModeUpdatesBySequence[seq] = mode
        clearPendingRSDKModeTransition()
        pendingRSDKModeTransition = mode
        scheduleRSDKModeStatusFallback(after: 2.5)
        let modeName = mode.displayName(for: cameraModel)
        writeRSDK(packet, to: peripheral, label: "R SDK switch to \(modeName)")

        return commandResult
    }

    @discardableResult
    func writeRSDK(
        _ packet: Data,
        to peripheral: CBPeripheral,
        label: String,
        shouldLog: Bool = true,
        coalescesPendingWrites: Bool = false
    ) -> RSDKWriteDisposition {
        guard let characteristic = rSDKWriteCharacteristic else {
            onLog("\(cameraName): DJI R SDK \(label) skipped; write characteristic is not ready.")
            return .skipped
        }

        let writeType: CBCharacteristicWriteType = characteristic.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        guard validateWakeWrite(packet.count, on: peripheral, type: writeType, label: label) else { return .skipped }
        if writeType == .withoutResponse, !peripheral.canSendWriteWithoutResponse {
            if coalescesPendingWrites {
                pendingRSDKWrites.removeAll { $0.label == label }
            }
            pendingRSDKWrites.append(
                PendingRSDKWrite(packet: packet, label: label, shouldLog: shouldLog)
            )
            if shouldLog {
                onLog("\(cameraName): DJI \(label) queued until the BLE write buffer is ready.")
            }
            return .queued
        }

        if let sequence = trackedRSDKSequence(packet) {
            guard commandTracker.canSend(sequence: sequence, at: ProcessInfo.processInfo.systemUptime) else { return .skipped }
            commandTracker.didSend(sequence: sequence, at: ProcessInfo.processInfo.systemUptime)
        }
        peripheral.writeValue(packet, for: characteristic, type: writeType)
        if shouldLog {
            onLog("\(cameraName): DJI \(label) -> \(characteristic.debugLabel) (\(writeType.logLabel)) \(packet.hexString)")
        }
        return .sent
    }

    func flushPendingRSDKWrites(to peripheral: CBPeripheral) {
        guard let characteristic = rSDKWriteCharacteristic else {
            pendingRSDKWrites.removeAll()
            return
        }

        while peripheral.canSendWriteWithoutResponse, !pendingRSDKWrites.isEmpty {
            let write = pendingRSDKWrites.removeFirst()
            guard validateWakeWrite(write.packet.count, on: peripheral, type: .withoutResponse, label: write.label) else { return }
            if let sequence = trackedRSDKSequence(write.packet) {
                guard commandTracker.canSend(sequence: sequence, at: ProcessInfo.processInfo.systemUptime) else { continue }
                commandTracker.didSend(sequence: sequence, at: ProcessInfo.processInfo.systemUptime)
            }
            peripheral.writeValue(write.packet, for: characteristic, type: .withoutResponse)
#if DEBUG
            if write.label == "phone GPS" {
                gpsFlushedWriteCount += 1
                let now = Date()
                if now.timeIntervalSince(lastGPSFlushDebugLogDate) >= gpsDebugLogInterval {
                    lastGPSFlushDebugLogDate = now
                    onLog(
                        "\(cameraName): GPS debug: queued packet handed to CoreBluetooth; flushed=\(gpsFlushedWriteCount), pending=\(pendingRSDKWrites.count)"
                    )
                }
            }
#endif
            if write.shouldLog {
                onLog("\(cameraName): DJI \(write.label) -> \(characteristic.debugLabel) (withoutResponse) \(write.packet.hexString)")
            }
            if requestsExperimentalActionWake, !hasCompletedRSDKHandshake,
               write.label == Self.rSDKConnectionResponseLabel {
                completeRSDKHandshake(to: peripheral)
            }
        }
    }

    func nextRSDKSequence() -> UInt16 {
        let sequence = rSDKSequenceNumber
        rSDKSequenceNumber &+= 1
        return sequence
    }

    func handleRSDKNotification(_ value: Data, from characteristic: CBCharacteristic) -> Bool {
        guard cameraBehavior.kind != .djiOsmoNano else { return false }
        let isRSDKCharacteristic = characteristic.service?.uuid == DJIRSDKBLEUUID.service
            && characteristic.uuid == DJIRSDKBLEUUID.notifyCharacteristic
        guard isRSDKCharacteristic else { return false }
        guard !rSDKReceiveBuffer.isEmpty || value.first == DJIRSDKPacket.startOfFrame else { return false }
        if rSDKReceiveBuffer.isEmpty,
           value.count >= DJIRSDKPacket.headerLength,
           !DJIRSDKPacket.hasValidHeader(in: value) {
            return false
        }

        // A verification request and the next status can share a notification.
        // Count only the suffix received after the response reached CoreBluetooth,
        // even when the first status spans multiple notifications.
        if actionWakeStage == .handedOff, hasCompletedRSDKHandshake {
            postVerificationByteCount += value.count
        }
        rSDKReceiveBuffer.append(value)
        drainRSDKReceiveBuffer()
        postVerificationByteCount = min(postVerificationByteCount, rSDKReceiveBuffer.count)
        return true
    }

    func drainRSDKReceiveBuffer() {
        while actionWakeStage != .cancelled, !rSDKReceiveBuffer.isEmpty {
            if rSDKReceiveBuffer.first != DJIRSDKPacket.startOfFrame {
                guard let startIndex = rSDKReceiveBuffer.firstIndex(of: DJIRSDKPacket.startOfFrame) else {
                    onLog("\(cameraName): discarded \(rSDKReceiveBuffer.count) non-R SDK notification bytes.")
                    rSDKReceiveBuffer.removeAll(keepingCapacity: true)
                    lastRSDKBufferedFrameLogLabel = nil
                    return
                }

                let droppedByteCount = rSDKReceiveBuffer.distance(from: rSDKReceiveBuffer.startIndex, to: startIndex)
                if droppedByteCount > 0 {
                    onLog("\(cameraName): discarded \(droppedByteCount) bytes before DJI R SDK frame.")
                    rSDKReceiveBuffer.removeSubrange(rSDKReceiveBuffer.startIndex ..< startIndex)
                    lastRSDKBufferedFrameLogLabel = nil
                }
            }

            guard rSDKReceiveBuffer.count >= 3 else { return }
            guard let declaredLength = DJIRSDKPacket.declaredLength(in: rSDKReceiveBuffer),
                  declaredLength >= DJIRSDKPacket.minimumFrameLength,
                  declaredLength <= DJIRSDKPacket.maximumFrameLength else {
                onLog("\(cameraName): DJI R SDK frame length was invalid; resyncing from \(rSDKReceiveBuffer.hexString).")
                rSDKReceiveBuffer.removeFirst()
                lastRSDKBufferedFrameLogLabel = nil
                continue
            }

            if rSDKReceiveBuffer.count >= DJIRSDKPacket.headerLength,
               !DJIRSDKPacket.hasValidHeader(in: rSDKReceiveBuffer) {
                onLog("\(cameraName): DJI R SDK frame header checksum was invalid; resyncing.")
                rSDKReceiveBuffer.removeFirst()
                lastRSDKBufferedFrameLogLabel = nil
                continue
            }

            guard rSDKReceiveBuffer.count >= declaredLength else {
                let logLabel = "\(rSDKReceiveBuffer.count)/\(declaredLength)"
                if logLabel != lastRSDKBufferedFrameLogLabel {
                    onLog("\(cameraName): buffering DJI R SDK frame \(logLabel) bytes.")
                    lastRSDKBufferedFrameLogLabel = logLabel
                }
                return
            }

            let beganAfterVerification = rSDKReceiveBuffer.count <= postVerificationByteCount
            let frameData = Data(rSDKReceiveBuffer.prefix(declaredLength))
            rSDKReceiveBuffer.removeFirst(declaredLength)
            lastRSDKBufferedFrameLogLabel = nil

            guard let frame = DJIRSDKIncomingFrame(data: frameData) else {
                onLog("\(cameraName): invalid complete DJI R SDK frame \(frameData.hexString)")
                continue
            }

            handleRSDKFrame(frame, beganAfterVerification: beganAfterVerification)
        }
    }

    func dumlFrames(in value: Data) -> [Data] {
        var remaining = value
        var frames: [Data] = []

        while let startIndex = remaining.firstIndex(of: 0x55) {
            if startIndex != remaining.startIndex {
                remaining.removeSubrange(remaining.startIndex ..< startIndex)
            }

            guard remaining.count >= 3,
                  let versionAndLength = remaining.littleEndianUInt16(at: 1) else {
                break
            }

            let frameLength = Int(versionAndLength & 0x03FF)
            guard frameLength >= 13 else {
                remaining.removeFirst()
                continue
            }
            guard remaining.count >= frameLength else { break }

            let frame = Data(remaining.prefix(frameLength))
            if DJIDUMLIncomingPacket(data: frame) != nil {
                frames.append(frame)
            }
            remaining.removeFirst(frameLength)
        }

        return frames
    }

    func handleRSDKFrame(_ frame: DJIRSDKIncomingFrame, beganAfterVerification: Bool) {
        onProtocolActivity(cameraID)
        expireRSDKCommands()
        if frame.isResponse, frame.cmdSet == 0x1D, let code = frame.payload.first,
           let result = commandTracker.acknowledge(sequence: frame.sequenceNumber, commandID: frame.cmdID, returnCode: code,
               at: ProcessInfo.processInfo.systemUptime) {
            onCommandCompleted(result)
        }

        switch (frame.cmdSet, frame.cmdID, frame.isResponse) {
        case (0x00, 0x19, true):
            let responseCode = frame.payload.byte(at: 4)
            if responseCode == 0x00 {
                onLog("\(cameraName): DJI R SDK connection request accepted; waiting for camera verification request.")
            } else {
                onLog("\(cameraName): DJI R SDK connection request returned \(responseCode.map { "0x\($0.hexByte)" } ?? "missing code").")
            }

        case (0x00, 0x19, false):
            guard let request = DJIRSDKConnectionRequest(payload: frame.payload) else {
                onLog(
                    "\(cameraName): DJI R SDK camera verification request was malformed (\(frame.payload.count) bytes): \(frame.payload.hexString)"
                )
                return
            }
            onLog("\(cameraName): DJI R SDK camera verification request \(request.debugLabel).")
            if let identifiedModel = request.cameraModel, identifiedModel != cameraModel {
                cameraModel = identifiedModel
                onCameraStatus(cameraID, CameraStatusUpdate(model: identifiedModel))
                onLog("\(cameraName): DJI R SDK identified \(identifiedModel.rawValue).")
            }

            if request.verifyMode == 0x02, request.verifyData == 0 {
                if let peripheral {
                    sendRSDKConnectionResponse(
                        to: peripheral,
                        sequenceNumber: frame.sequenceNumber,
                        cameraReserved: request.cameraReserved
                    )
                }
            } else if request.verifyMode == 0x02, request.verifyData == 1 {
                // One terminal event owns rejection status and teardown. A
                // separate Failed callback could be discarded by that teardown.
                onPairingRejected(cameraID, "Connection declined on the DJI camera. Tap Pair to try again.")
            } else {
                onLog(
                    "\(cameraName): DJI R SDK camera verification rejected: mode 0x\(request.verifyMode.hexByte), data 0x\(request.verifyData.hexWord)."
                )
            }

        case (0x1D, 0x02, false):
            if requestsExperimentalActionWake, !beganAfterVerification {
                onLog("\(cameraName): ignoring R SDK status received before the post-wake handshake.")
                return
            }
            applyRSDKStatusPush(frame.payload)

        case (0x1D, 0x06, false):
            if let details = DJIRSDKModeDetails(payload: frame.payload) {
                onLog("\(cameraName): DJI R SDK mode detail \(details.debugLabel).")
                if pendingRSDKModeTransition == nil {
                    onCameraStatus(cameraID, CameraStatusUpdate(telemetry: details.telemetry))
                }
            }

        case (0x1D, 0x03, true):
            let resultCode = frame.payload.first
            let resultLabel = resultCode == 0x00 ? "success" : "error \(resultCode.map { "0x\($0.hexByte)" } ?? "missing code")"
            onLog("\(cameraName): DJI R SDK record ACK \(resultLabel).")
            if let action = pendingRSDKRecordActionsBySequence.removeValue(forKey: frame.sequenceNumber),
               resultCode == 0x00, commandTracker.isLatestCapture(sequence: frame.sequenceNumber) {
                switch action {
                case let .recording(recordAction):
                    if recordAction.isStarting {
                        protectAgainstStaleStoppedStatusAfterStart()
                        onCameraStatus(cameraID, CameraStatusUpdate(recordingState: .starting))
                    }
                case .photoCapture:
                    onCameraStatus(cameraID, CameraStatusUpdate(recordingState: .starting))
                }
            }

        case (0x1D, 0x04, true):
            let resultCode = frame.payload.first
            let resultLabel = resultCode == 0x00 ? "success" : "error \(resultCode.map { "0x\($0.hexByte)" } ?? "missing code")"
            onLog("\(cameraName): DJI R SDK mode ACK \(resultLabel).")
            // The ACK only confirms that the command was accepted. Updating the
            // visible mode here briefly pairs the new mode with telemetry from
            // the previous mode. Wait for the next 1D02 status push, which
            // carries the confirmed mode and its capture settings together.
            let requestedMode = pendingRSDKModeUpdatesBySequence.removeValue(forKey: frame.sequenceNumber)
            if resultCode != 0x00, requestedMode == pendingRSDKModeTransition {
                clearPendingRSDKModeTransition()
            }

        case (0x1D, 0x05, true):
            let resultCode = frame.payload.first
            let wasSilentHeartbeat = silentRSDKStatusSubscriptionSequences.remove(frame.sequenceNumber) != nil
            if case let .awaitingAcknowledgement(sequence)? = rSDKStatusSubscription,
               frame.sequenceNumber == sequence, let resultCode {
                rSDKStatusSubscription = .acknowledgementReceived
                if resultCode == 0x00 {
                    // Streaming is active. Drop obsolete replies ahead of capture commands.
                    pendingRSDKWrites.removeAll { $0.label == Self.rSDKConnectionResponseLabel }
                }
            }
            if !wasSilentHeartbeat {
                let resultLabel = resultCode == 0x00 ? "success" : "error \(resultCode.map { "0x\($0.hexByte)" } ?? "missing code")"
                onLog("\(cameraName): DJI R SDK status subscription ACK \(resultLabel).")
            }

        default:
            let payloadLabel = frame.payload.isEmpty ? "empty payload" : "payload \(frame.payload.hexString)"
            onLog(
                "\(cameraName): DJI R SDK unhandled frame seq 0x\(frame.sequenceNumber.hexWord), "
                    + "type 0x\(frame.commandType.hexByte), \(frame.isResponse ? "response" : "push"), "
                    + "cmdset 0x\(frame.cmdSet.hexByte) cmd 0x\(frame.cmdID.hexByte), \(payloadLabel), "
                    + "raw \(frame.rawData.hexString)."
            )
        }
    }

    func completeRSDKHandshake(to peripheral: CBPeripheral) {
        var completedNow = false
        if !hasCompletedRSDKHandshake {
            hasCompletedRSDKHandshake = true
            completedNow = true
            statusProbeTimer?.invalidate()
            statusProbeTimer = nil
            onLog("\(cameraName): DJI R SDK protocol handshake complete via camera verification.")
        }

        if rSDKStatusSubscription == nil {
            sendRSDKStatusSubscription(to: peripheral, shouldLog: true)
        }

        if completedNow {
            onStatus(cameraID, .connecting, "DJI R SDK handshake complete; waiting for camera status.")
        }
    }

    func applyRSDKStatusPush(_ payload: Data) {
#if DEBUG
        logRSDKStatusPayloadChange(payload)
#endif

        guard let status = DJIRSDKStatusPush(payload: payload) else {
            onLog("\(cameraName): DJI R SDK status push could not be parsed: \(payload.hexString)")
            return
        }

        // Store delivery is deferred. Only the latest decoded report may trigger a write.
        rSDKStatusRevision &+= 1
        let isReady = requiresAwakeRSDKStatus ? status.powerState == .awake : status.powerState != .sleeping
        if isReady, !hasReportedRSDKReady {
            hasReportedRSDKReady = true
            if requestsExperimentalActionWake {
                onLog("\(cameraName): experimental Action wake: awake R SDK status confirmed after handoff.")
            }
            onStatus(cameraID, .connected, "DJI R SDK protocol ready.")
        }

        if shouldDeferRSDKStatusDuringModeTransition(status, payload: payload) {
            return
        }

        publishRSDKStatus(status, canResolveStop: canUseRSDKControl && status.powerState == .awake)
    }

    func publishRSDKStatus(_ status: DJIRSDKStatusPush, canResolveStop: Bool) {
        var update = status.cameraStatusUpdate(cameraModel: cameraModel)
        if canResolveStop { update.verifiedDJIStatusRevision = rSDKStatusRevision }
        onCameraStatus(cameraID, update)
        let now = Date()
        if status.debugLabel != lastRSDKStatusSummaryLabel
            || now.timeIntervalSince(lastRSDKStatusSummaryLogDate) >= 5 {
            onLog("\(cameraName): DJI R SDK status \(status.debugLabel).")
            lastRSDKStatusSummaryLabel = status.debugLabel
            lastRSDKStatusSummaryLogDate = now
        }
    }

    func shouldDeferRSDKStatusDuringModeTransition(
        _ status: DJIRSDKStatusPush,
        payload: Data
    ) -> Bool {
        guard let requestedMode = pendingRSDKModeTransition else { return false }

        guard status.captureMode(cameraModel: cameraModel) == requestedMode else {
            return true
        }

        let captureSettingsFingerprint = status.captureSettingsFingerprint
        let previousCaptureSettingsFingerprint = pendingRSDKModeCaptureSettingsFingerprint
        pendingRSDKModeStatusPayload = payload
        pendingRSDKModeCaptureSettingsFingerprint = captureSettingsFingerprint

        if previousCaptureSettingsFingerprint == nil {
            onLog(
                "\(cameraName): DJI R SDK \(requestedMode.displayName(for: cameraModel)) mode arrived; waiting for capture settings to settle."
            )
        }

        if let previousCaptureSettingsFingerprint,
           previousCaptureSettingsFingerprint != captureSettingsFingerprint,
           status.hasCoherentCaptureSettings(cameraModel: cameraModel) {
            onLog(
                "\(cameraName): DJI R SDK \(requestedMode.displayName(for: cameraModel)) capture settings settled."
            )
            clearPendingRSDKModeTransition()
            return false
        }

        if previousCaptureSettingsFingerprint != captureSettingsFingerprint
            || rSDKModeStatusSettleTimer == nil {
            scheduleRSDKModeStatusFallback(after: 0.75)
        }

        return true
    }

    func scheduleRSDKModeStatusFallback(after interval: TimeInterval) {
        rSDKModeStatusSettleTimer?.invalidate()
        rSDKModeStatusSettleTimer = commonModeTimer(
            withTimeInterval: interval,
            repeats: false
        ) { [weak self] _ in
            guard let self else { return }
            guard let deferredPayload = self.pendingRSDKModeStatusPayload,
                  let deferredStatus = DJIRSDKStatusPush(payload: deferredPayload) else {
                self.clearPendingRSDKModeTransition()
                return
            }

            if let requestedMode = self.pendingRSDKModeTransition {
                self.onLog(
                    "\(self.cameraName): DJI R SDK \(requestedMode.displayName(for: self.cameraModel)) settings settle timeout; applying the latest status."
                )
            }
            self.clearPendingRSDKModeTransition()
            self.publishRSDKStatus(deferredStatus, canResolveStop: false)
        }
    }

    func clearPendingRSDKModeTransition() {
        pendingRSDKModeTransition = nil
        pendingRSDKModeStatusPayload = nil
        pendingRSDKModeCaptureSettingsFingerprint = nil
        rSDKModeStatusSettleTimer?.invalidate()
        rSDKModeStatusSettleTimer = nil
    }

#if DEBUG
    func logRSDKStatusPayloadChange(_ payload: Data) {
        defer { lastRSDKStatusPayload = payload }

        guard let previousPayload = lastRSDKStatusPayload else {
            onLog("\(cameraName): DJI R SDK status raw baseline (\(payload.count) bytes): \(payload.hexString)")
            return
        }

        guard previousPayload != payload else { return }

        let byteCount = max(previousPayload.count, payload.count)
        let changes = (0 ..< byteCount).compactMap { offset -> String? in
            let previousByte = previousPayload.byte(at: offset)
            let currentByte = payload.byte(at: offset)
            guard previousByte != currentByte else { return nil }

            let previousLabel = previousByte.map(\.hexByte) ?? "--"
            let currentLabel = currentByte.map(\.hexByte) ?? "--"
            return "\(offset):\(previousLabel)->\(currentLabel)"
        }

        onLog(
            "\(cameraName): DJI R SDK status raw changed [\(changes.joined(separator: ", "))] "
                + "(\(payload.count) bytes): \(payload.hexString)"
        )
    }
#endif

    var writeTargets: [DJIWritableCharacteristic] {
        let candidates = writeCandidates.filter { !$0.isRSDKControlTarget }
        let privateTargets = candidates.filter { !$0.isStandardBLETarget && !$0.isClearlyGenericBLETarget }
        let selectedTargets = privateTargets.isEmpty ? candidates : privateTargets

        return Array(selectedTargets.prefix(4))
    }

    func sendRecordCommand(
        _ action: RecordAction,
        to peripheral: CBPeripheral,
        label command: CameraCommand
    ) -> CameraCommandResult {
        guard cameraBehavior.usesLegacyDJIControl else {
            return rSDKNotReadyResult(for: command)
        }

        if cameraBehavior.kind == .djiOsmoNano { deferNanoMetadata(for: 15) }
        let burstCount = action.isStopping ? stopCommandBurstCount : 1
        var packetCount = 0
        if action.isStarting {
            protectAgainstStaleStoppedStatusAfterStart()
        } else if cameraBehavior.kind == .djiOsmoNano,
                  rSDKWriteCharacteristic != nil || !writeTargets.isEmpty {
            // An explicit Stop supersedes the Start guard. Camera status can
            // now confirm Stop even when the preceding recording was short.
            compactStoppedProtectionUntil = .distantPast
        }

        if cameraBehavior.kind == .djiOsmoNano,
           rSDKWriteCharacteristic != nil {
            for burstIndex in 0 ..< burstCount {
                let packets = djiRecordPackets(for: action)
                packetCount += packets.count
                let burstLabel = burstCount > 1 ? " \(burstIndex + 1)/\(burstCount)" : ""
                for packet in packets {
                    pendingRecordActionsBySequence[packet.sequenceNumber] = action
                    enqueueNanoWrite(
                        packet.data,
                        label: "\(packet.label)\(burstLabel)",
                        to: peripheral
                    )
                }
            }

            return result(
                for: command,
                status: .sent,
                message: "Queued \(packetCount) paced DJI Nano \(action.isStarting ? "start" : "stop") record packets."
            )
        }

        let targets = writeTargets
        guard !targets.isEmpty else {
            return result(
                for: command,
                status: .skipped,
                message: "DJI control characteristics are not ready yet. Reconnect the camera or keep the manage sheet open until discovery finishes."
            )
        }

        for burstIndex in 0 ..< burstCount {
            let packets = djiRecordPackets(for: action)
            packetCount += packets.count
            let burstLabel = burstCount > 1 ? " \(burstIndex + 1)/\(burstCount)" : ""
            for packet in packets {
                pendingRecordActionsBySequence[packet.sequenceNumber] = action
                for target in targets {
                    for writeType in target.commandWriteTypes {
                        peripheral.writeValue(packet.data, for: target.characteristic, type: writeType)
                        onLog("\(cameraName): DJI \(packet.label)\(burstLabel) -> \(target.debugLabel) (\(writeType.logLabel)) \(packet.data.hexString)")
                    }
                }
            }
        }

        return result(
            for: command,
            status: .sent,
            message: "Sent \(packetCount) experimental DJI \(action.isStarting ? "start" : "stop") record packets to \(targets.count) BLE targets."
        )
    }

    func djiRecordPackets(for action: RecordAction) -> [DJICommandPacket] {
        var packets = [
            DJICommandPacket(
                label: action.isStarting ? "special start video" : "special stop video",
                command: nextDumlPacket(
                    commandSet: 0x01,
                    commandID: action.isStarting ? 0x21 : 0x22,
                    payload: Data()
                )
            ),
            DJICommandPacket(
                label: "camera do record \(action.isStarting ? "on" : "off")",
                command: nextDumlPacket(
                    commandSet: 0x02,
                    commandID: 0x02,
                    payload: Data([action.isStarting ? 0x01 : 0x00])
                )
            )
        ]

        if action.isStopping {
            packets.append(
                DJICommandPacket(
                    label: "camera shutter \(action.isStarting ? "on" : "off")",
                    command: nextDumlPacket(
                        commandSet: 0x02,
                        commandID: 0x7C,
                        payload: Data([action.isStarting ? 0x01 : 0x00])
                    )
                )
            )
        }

        return packets
    }

    func sendNanoPhotoCommand(
        to peripheral: CBPeripheral,
        label command: CameraCommand
    ) -> CameraCommandResult {
        guard cameraBehavior.kind == .djiOsmoNano,
              rSDKWriteCharacteristic != nil else {
            return rSDKNotReadyResult(for: command)
        }

        let packet = nextDumlPacket(
            commandSet: 0x02,
            commandID: 0x01,
            payload: Data([0x01])
        )
        deferNanoMetadata(for: 5)
        enqueueNanoWrite(packet.data, label: "Nano capture photo", to: peripheral)
        return result(for: command, status: .sent, message: "Queued DJI Nano photo capture command.")
    }

    func sendNanoShootingModeCommand(
        _ mode: CaptureMode,
        modeValue: UInt8,
        to peripheral: CBPeripheral,
        label command: CameraCommand
    ) -> CameraCommandResult {
        guard cameraBehavior.kind == .djiOsmoNano,
              rSDKWriteCharacteristic != nil else {
            return rSDKNotReadyResult(for: command)
        }

        let packet = nextDumlPacket(
            commandSet: 0x02,
            commandID: 0xE1,
            payload: Data([modeValue])
        )
        pendingModeUpdatesBySequence[packet.sequenceNumber] = mode
        deferNanoMetadata(for: 5)
        nanoCaptureSettingUpdates.removeAll()
        let modeName = mode.displayName(for: cameraModel)
        enqueueNanoWrite(packet.data, label: "Nano switch to \(modeName)", to: peripheral)
        enqueueNanoConfigSubscriptions(to: peripheral, forceRefresh: true)
        return result(
            for: command,
            status: .sent,
            message: "Queued DJI Nano \(modeName) shooting-mode command."
        )
    }

    func scheduleInitialStatusProbe(to peripheral: CBPeripheral) {
        guard !hasSentInitialStatusProbe else { return }
        hasSentInitialStatusProbe = true

        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(350)) { [weak self, weak peripheral] in
            guard let self, let peripheral, self.peripheral === peripheral else { return }
            self.sendStatusProbe(to: peripheral)
        }
    }

    func sendStatusProbe(to peripheral: CBPeripheral) {
        sendStatusProbe(to: peripheral, includeExtendedProbes: true, shouldLog: true)
    }

    func sendStatusProbe(
        to peripheral: CBPeripheral,
        includeExtendedProbes: Bool,
        shouldLog: Bool
    ) {
        if cameraBehavior.kind == .djiOsmoNano {
            guard metadataTime() >= nanoMetadataDeferredUntil else { return }
            if !shouldLog, hasReportedLegacyDumlReady {
                // Before readiness, retain startup retries if the first probe
                // or response was lost. Only optional steady polling slows.
                guard metadataTime() >= nextNanoMetadataAt else { return }
                nextNanoMetadataAt = metadataTime() + 30
            }
        }
        let packets = djiStatusProbePackets(includeExtendedProbes: includeExtendedProbes)
        if cameraBehavior.kind == .djiOsmoNano,
           rSDKWriteCharacteristic != nil {
            for packet in packets {
                if shouldLog {
                    pendingStatusProbeLabelsBySequence[packet.sequenceNumber] = packet.label
                }
                enqueueNanoWrite(
                    packet.data,
                    label: shouldLog ? "status probe \(packet.label)" : "Nano status poll",
                    to: peripheral
                )
            }
            return
        }

        let targets = writeTargets
        guard !targets.isEmpty else {
            onLog("\(cameraName): DJI status probe skipped; no write targets are ready.")
            return
        }

        for packet in packets {
            if shouldLog {
                pendingStatusProbeLabelsBySequence[packet.sequenceNumber] = packet.label
            }
            for target in targets {
                for writeType in target.statusProbeWriteTypes {
                    peripheral.writeValue(packet.data, for: target.characteristic, type: writeType)
                    if shouldLog {
                        onLog("\(cameraName): DJI status probe \(packet.label) -> \(target.debugLabel) (\(writeType.logLabel)) \(packet.data.hexString)")
                    }
                }
            }
        }
    }

    func deferNanoMetadata(for interval: TimeInterval) {
        nanoMetadataDeferredUntil = max(nanoMetadataDeferredUntil, metadataTime() + interval)
        pendingNanoWrites.removeAll {
            $0.label == "Nano status poll" || $0.label.hasPrefix("status probe ")
        }
    }

    func startStatusPolling(to peripheral: CBPeripheral) {
        statusProbeTimer?.invalidate()
        statusProbeTimer = commonModeTimer(withTimeInterval: 2.5, repeats: true) { [weak self, weak peripheral] timer in
            guard let self, let peripheral, self.peripheral === peripheral else {
                timer.invalidate()
                return
            }

            self.sendStatusProbe(to: peripheral, includeExtendedProbes: false, shouldLog: false)
        }
    }

    func commonModeTimer(
        withTimeInterval interval: TimeInterval,
        repeats: Bool,
        block: @escaping (Timer) -> Void
    ) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats, block: block)
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    func djiStatusProbePackets(includeExtendedProbes: Bool) -> [DJICommandPacket] {
        var packets: [DJICommandPacket] = []
        for routing in statusProbeRoutings {
            packets.append(
                DJICommandPacket(
                    label: "system state get \(routing.debugLabel)",
                    command: nextDumlPacket(
                        routing: routing,
                        commandSet: 0x02,
                        commandID: 0x70,
                        payload: Data()
                    )
                )
            )

            if cameraBehavior.kind != .djiOsmoNano || includeExtendedProbes {
                packets.append(
                    DJICommandPacket(
                        label: "camera work mode get \(routing.debugLabel)",
                        command: nextDumlPacket(
                            routing: routing,
                            commandSet: 0x02,
                            commandID: 0x11,
                            payload: Data()
                        )
                    )
                )
            }

            if includeExtendedProbes {
                packets.append(
                    DJICommandPacket(
                        label: "camera power info get \(routing.debugLabel)",
                        command: nextDumlPacket(
                            routing: routing,
                            commandSet: 0x02,
                            commandID: 0x76,
                            payload: Data()
                        )
                    )
                )
            }
        }

        return packets
    }

    var statusProbeRoutings: [DJIDUMLRouting] {
        [dumlRouting]
    }

    func djiVideoModePackets(routing: DJIDUMLRouting? = nil) -> [DJICommandPacket] {
        [
            DJICommandPacket(
                label: routing.map { "route \($0.debugLabel) camera work mode video" } ?? "camera work mode video",
                command: nextDumlPacket(
                    routing: routing,
                    commandSet: 0x02,
                    commandID: 0x10,
                    payload: Data([0x01])
                )
            )
        ]
    }

    var shouldUseNanoStopFallbacks: Bool {
        cameraBehavior.kind == .djiOsmoNano
    }

    var stopCommandBurstCount: Int {
        shouldUseNanoStopFallbacks ? 3 : 2
    }

    var cameraBehavior: CameraBehaviorProfile {
        CameraBehaviorProfile.resolve(brand: .dji, model: cameraModel, name: cameraName)
    }

    static func defaultDumlRouting(cameraModel: CameraModel, cameraName: String) -> DJIDUMLRouting {
        let profile = CameraBehaviorProfile.resolve(
            brand: .dji,
            model: cameraModel,
            name: cameraName
        )

        if profile.kind == .djiOsmoPocket3 {
            return DJIDUMLRouting(appAddress: 0x02, cameraAddress: 0x04)
        }

        return .default
    }

    func updateDumlRouting(from value: Data) {
        guard let packet = DJIDUMLIncomingPacket(data: value) else { return }

        if cameraBehavior.kind == .djiOsmoPocket3
            || cameraBehavior.kind == .djiOsmoNano {
            // Nano control uses the verified app 0x02 -> camera 0x01 route. Its
            // display can emit unrelated packets addressed to 0x1C while the
            // camera wakes, which must not replace that control route.
            return
        }

        var learnedRouting = dumlRouting
        if packet.receiver != 0x01, packet.receiver != 0x05, packet.receiver != learnedRouting.appAddress {
            learnedRouting.appAddress = packet.receiver
        }

        if packet.isResponse, packet.senderType == 0x01, packet.sender != learnedRouting.cameraAddress {
            learnedRouting.cameraAddress = packet.sender
        }

        guard learnedRouting != dumlRouting else { return }

        dumlRouting = learnedRouting
        onLog("\(cameraName): learned DJI DUML route \(dumlRouting.debugLabel).")
    }

    func logDumlAck(from value: Data) {
        guard let packet = DJIDUMLIncomingPacket(data: value), packet.isResponse, let resultCode = packet.resultCode else {
            return
        }

        let resultLabel = resultCode == 0x00 ? "success" : "error 0x\(resultCode.hexByte)"
        let payloadLabel = packet.payload.isEmpty ? "empty payload" : "payload \(packet.payload.hexString)"
        onLog(
            "\(cameraName): DJI ACK cmdset 0x\(packet.commandSet.hexByte) cmd 0x\(packet.commandID.hexByte) \(resultLabel), \(payloadLabel)."
        )

        let statusPayload = packet.payloadWithoutResultCode
        let summary = resultCode == 0x00 ? applyStatusPayload(for: packet, statusPayload: statusPayload) : nil

        if let probeLabel = pendingStatusProbeLabelsBySequence.removeValue(forKey: packet.sequenceNumber) {
            logStatusProbeResult(
                label: probeLabel,
                packet: packet,
                resultLabel: resultLabel,
                statusPayload: statusPayload,
                summary: summary
            )
        }

        if let action = pendingRecordActionsBySequence.removeValue(forKey: packet.sequenceNumber),
           resultCode == 0x00 {
            if action.isStarting {
                // Nano's guard starts when Start is sent. A delayed Start ACK
                // must not restore it after a newer explicit Stop.
                if cameraBehavior.kind != .djiOsmoNano {
                    protectAgainstStaleStoppedStatusAfterStart()
                }
                onLog("\(cameraName): DJI start command accepted; waiting for recording status confirmation.")
                return
            }
            if cameraBehavior.kind == .djiOsmoNano {
                onLog("\(cameraName): DJI Nano stop command accepted; waiting for stopped status confirmation.")
                return
            }
            onCameraStatus(
                cameraID,
                CameraStatusUpdate(
                    recordingState: .stopped
                )
            )
        }

        if pendingModeUpdatesBySequence.removeValue(forKey: packet.sequenceNumber) != nil,
           resultCode == 0x00 {
            onLog("\(cameraName): DJI mode command accepted; waiting for camera state to confirm mode.")
        }
    }

    func logStatusProbeResult(
        label: String,
        packet: DJIDUMLIncomingPacket,
        resultLabel: String,
        statusPayload: Data,
        summary: String?
    ) {
        var message = "\(cameraName): DJI status probe \(label) returned \(resultLabel)"

        if statusPayload.isEmpty {
            message += ", empty status payload"
        } else {
            message += ", status payload \(statusPayload.hexString)"
        }

        if let summary {
            message += " (\(summary))"
        }

        onLog(message + ".")
    }

    func applyStatusPayload(for packet: DJIDUMLIncomingPacket, statusPayload: Data) -> String? {
        guard packet.commandSet == 0x01 || packet.commandSet == 0x02 else { return nil }

        switch packet.commandID {
        case 0x11:
            guard let mode = statusPayload.first else { return nil }
            if cameraBehavior.kind != .djiOsmoNano,
               let captureMode = Self.captureMode(forDJIModeByte: mode) {
                onCameraStatus(cameraID, CameraStatusUpdate(currentMode: captureMode))
            }
            let authority = cameraBehavior.kind == .djiOsmoNano ? ", ignored as Nano shooting mode" : ""
            return "mode \(Self.cameraStateModeLabel(mode))\(authority)"
        case 0x70:
            if let state = DJICameraStateSummary(payload: statusPayload) {
                if cameraBehavior.kind == .djiOsmoNano {
                    // Poll replies can refresh optional metadata, but only live
                    // state pushes can confirm Nano capture state or mode.
                    guard packet.commandSet == 0x02,
                          packet.senderType == 0x01,
                          packet.receiver == dumlRouting.appAddress else { return nil }
                    onCameraStatus(cameraID, CameraStatusUpdate(telemetry: cameraTelemetry(from: state)))
                } else if shouldApplyLegacyDumlRecordingStatus {
                    onCameraStatus(cameraID, cameraStatusUpdate(from: state))
                }
                return state.debugLabel
            }

            if let shortState = DJIAction6ShortState(payload: statusPayload),
               cameraBehavior.kind == .djiOsmoAction6,
               cameraBehavior.trustsDJICompactRecordingStatus {
                if shouldApplyLegacyDumlRecordingStatus {
                    onCameraStatus(
                        cameraID,
                        CameraStatusUpdate(
                            recordingState: shortState.recordingState,
                            canClearActiveRecording: true
                        )
                    )
                }
                return shortState.debugLabel
            }

            return statusPayload.isEmpty ? nil : "unparsed state bytes \(statusPayload.hexString)"
        case 0x76:
            return statusPayload.isEmpty ? nil : "power bytes \(statusPayload.hexString)"
        default:
            return nil
        }
    }

    func logDumlStatusPush(from value: Data) {
        guard let packet = DJIDUMLIncomingPacket(data: value),
              !packet.isResponse,
              packet.isCameraStatePush else {
            return
        }

#if DEBUG
        logDumlCameraStatePayloadChange(packet.payload)
#endif

        guard let state = DJICameraStateSummary(payload: packet.payload) else { return }

        let isAuthoritativeNanoModeReadback = cameraBehavior.kind == .djiOsmoNano
            && DJINanoProtocol.isAuthoritativeShootingModeReadback(
                commandSet: packet.commandSet,
                commandID: packet.commandID,
                isResponse: packet.isResponse
            )

        if isAuthoritativeNanoModeReadback,
           let mode = state.captureMode,
           mode != lastNanoCaptureMode {
            lastNanoCaptureMode = mode
            publishNanoCaptureSettingsIfAvailable()
        }

        let now = Date()
        if state.debugLabel != lastCameraStateSummaryLabel
            || now.timeIntervalSince(lastCameraStateSummaryLogDate) >= 5 {
            onLog("\(cameraName): DJI camera state push (\(state.debugLabel)).")
            lastCameraStateSummaryLabel = state.debugLabel
            lastCameraStateSummaryLogDate = now
        }

        let telemetry = cameraTelemetry(from: state)
        if shouldApplyLegacyDumlRecordingStatus {
            var update = cameraStatusUpdate(from: state)
            if cameraBehavior.kind == .djiOsmoNano, !isAuthoritativeNanoModeReadback {
                update.currentMode = nil
            }
            update.telemetry = telemetry
            onCameraStatus(cameraID, update)
        } else if let telemetry {
            // R SDK is authoritative for recording, but its documented status frame
            // does not include external power. Continue merging compact DUML telemetry.
            onCameraStatus(cameraID, CameraStatusUpdate(telemetry: telemetry))
        }
    }

    func applyNanoConfigPush(from value: Data) {
        guard cameraBehavior.kind == .djiOsmoNano,
              let packet = DJIDUMLIncomingPacket(data: value),
              packet.isNanoConfigPush,
              let item = DJINanoProtocol.configItem(from: packet.payload),
              let update = DJINanoProtocol.captureSettingUpdate(from: item) else {
            return
        }

        nanoCaptureSettingUpdates[item.name] = update
        publishNanoCaptureSettingsIfAvailable()
    }

    func publishNanoCaptureSettingsIfAvailable() {
        guard let mode = lastNanoCaptureMode else { return }

        var telemetry = CameraTelemetry()
        switch mode {
        case .photo:
            if case let .photo(size, aspectRatio)? = nanoCaptureSettingUpdates["cam_photo_param_new"] {
                telemetry.videoResolution = DJIRSDKStatusPush.photoFormatLabel(size, cameraModel: cameraModel)
                telemetry.photoAspectRatio = DJIRSDKStatusPush.photoAspectRatioLabel(aspectRatio)
            }
        case .slowMotion, .video, .timelapse, .hyperlapse, .superNight:
            if case let .video(resolution, frameRate)? = nanoCaptureSettingUpdates["cam_video_param_v2"] {
                telemetry.videoResolution = DJIRSDKStatusPush.videoResolutionLabel(resolution)
                telemetry.frameRate = DJIRSDKStatusPush.frameRateLabel(frameRate)
            }
            if case let .fieldOfView(fieldOfView)? = nanoCaptureSettingUpdates["cam_fov"] {
                telemetry.fieldOfViewType = fieldOfView
                telemetry.framing = switch fieldOfView {
                case 0x01: "Wide"
                case 0x05: "Natural Wide"
                default: nil
                }
            }
        case .cameraVideo, .selfie, .boostVideo, .vortex, .panoramicSuperNight, .singleLensSuperNight:
            break
        }

        guard !telemetry.isEmpty else { return }
        let now = Date()
        telemetry.captureSettingsUpdatedAt = now
        telemetry.lastUpdated = now
        onCameraStatus(cameraID, CameraStatusUpdate(telemetry: telemetry))
        onLog("\(cameraName): Nano capture settings updated for \(mode.displayName(for: cameraModel)).")
    }

#if DEBUG
    func logDumlCameraStatePayloadChange(_ payload: Data) {
        defer { lastDumlCameraStatePayload = payload }

        guard let previousPayload = lastDumlCameraStatePayload else {
            onLog("\(cameraName): DJI legacy camera-state raw baseline (\(payload.count) bytes): \(payload.hexString)")
            return
        }

        guard previousPayload != payload else { return }

        let byteCount = max(previousPayload.count, payload.count)
        let changes = (0 ..< byteCount).compactMap { offset -> String? in
            let previousByte = previousPayload.byte(at: offset)
            let currentByte = payload.byte(at: offset)
            guard previousByte != currentByte else { return nil }

            let previousLabel = previousByte.map(\.hexByte) ?? "--"
            let currentLabel = currentByte.map(\.hexByte) ?? "--"
            return "\(offset):\(previousLabel)->\(currentLabel)"
        }

        onLog(
            "\(cameraName): DJI legacy camera-state raw changed [\(changes.joined(separator: ", "))] "
                + "(\(payload.count) bytes): \(payload.hexString)"
        )
    }
#endif

    var shouldApplyLegacyDumlRecordingStatus: Bool {
        // Action cameras can emit legacy DUML state alongside the newer R SDK
        // stream. Once R SDK is ready, mixing both sources lets stale DUML
        // "stopped" packets overwrite a current R SDK "recording" state.
        !hasCompletedRSDKHandshake
    }

    func cameraTelemetry(from state: DJICameraStateSummary) -> CameraTelemetry? {
        var telemetry = state.telemetry ?? CameraTelemetry()
        if cameraBehavior.kind == .djiOsmoNano, case .full = state.format {
            // Nano records internally; its dock's SD card is for export.
            telemetry.storageVolumes = []
            if let free = telemetry.storageFreeMB, let total = telemetry.storageTotalMB {
                telemetry.storageVolumes = [.init(location: .internalStorage, freeMB: free, totalMB: total)]
            }
        }

        switch cameraBehavior.kind {
        case .djiOsmoAction4, .djiOsmoAction5Pro, .djiOsmoAction6, .djiOsmo360:
            telemetry.isExternalPowerConnected = state.compactExternalPowerConnected
        case .djiOsmoNano:
            telemetry.isExternalPowerConnected = state.compactNanoExternalPowerConnected
        case .djiOsmoPocket3, .djiRSDKCamera, .genericDJI, .goProOpen, .insta360Remote, .insta360Direct, .unknown:
            telemetry.isExternalPowerConnected = nil
        }

        return telemetry.isEmpty ? nil : telemetry
    }

    func cameraStatusUpdate(from state: DJICameraStateSummary) -> CameraStatusUpdate {
        let previousVideoRecordTime = lastVideoRecordTime
        let recordingTimerSignal = recordingTimerIsAdvancing(in: state)
        let recordingState: CameraRecordingState?

        switch state.format {
        case .full:
            if !cameraBehavior.trustsDJIFullRecordingStatus {
                recordingState = nil
            } else if recordingTimerSignal {
                recordingState = .recording
            } else {
                recordingState = state.recordingState
            }
        case .compact:
            // Action-family compact pushes can carry stale record-time and mode bytes.
            // Keep recording detection model-specific, and do not use compact mode as mode truth.
            if (cameraBehavior.trustsDJICompactRecordingStatus && state.isCompactRecordingSignal)
                || recordingTimerSignal {
                recordingState = .recording
            } else if shouldTrustCompactStoppedStatus && state.isCompactStoppedSignal {
                recordingState = .stopped
            } else {
                recordingState = nil
            }
        }

        logAction6StatusDecode(
            state,
            previousVideoRecordTime: previousVideoRecordTime,
            recordingTimerSignal: recordingTimerSignal,
            recordingState: recordingState
        )

        let currentMode: CaptureMode?
        if cameraBehavior.kind == .djiOsmoNano, case .full = state.format {
            currentMode = state.captureMode
        } else {
            currentMode = nil
        }

        return CameraStatusUpdate(
            recordingState: recordingState,
            currentMode: currentMode,
            telemetry: state.telemetry,
            canClearActiveRecording: canClearActiveRecording(with: recordingState)
        )
    }

    func recordingTimerIsAdvancing(in state: DJICameraStateSummary) -> Bool {
        defer {
            lastVideoRecordTime = state.videoRecordTime
        }

        guard cameraBehavior.trustsDJIRecordingTimerStatus,
              state.videoRecordTime > 0,
              let lastVideoRecordTime else {
            return false
        }

        return state.videoRecordTime > lastVideoRecordTime
    }

    var shouldTrustCompactStoppedStatus: Bool {
        cameraBehavior.kind != .djiOsmoPocket3
    }

    func logAction6StatusDecode(
        _ state: DJICameraStateSummary,
        previousVideoRecordTime: UInt32?,
        recordingTimerSignal: Bool,
        recordingState: CameraRecordingState?
    ) {
        guard cameraBehavior.kind == .djiOsmoAction6 else { return }

        let previousTimerLabel = previousVideoRecordTime.map { "\($0)s" } ?? "none"
        let recordingLabel = recordingState?.rawValue ?? "nil"
        let diagnosticLabel = "decoded \(recordingLabel), timerAdvancing \(recordingTimerSignal ? "yes" : "no"), previousTimer \(previousTimerLabel), \(state.debugLabel)"
        guard diagnosticLabel != lastAction6StatusDiagnosticLabel else { return }

        lastAction6StatusDiagnosticLabel = diagnosticLabel
        onLog("\(cameraName): Action 6 status \(diagnosticLabel).")
    }

    func canClearActiveRecording(with recordingState: CameraRecordingState?) -> Bool {
        if recordingState == .recording {
            return true
        }

        if recordingState == .stopped {
            if Date() < compactStoppedProtectionUntil {
                return false
            }
            return cameraBehavior.trustsDJIStoppedStatusToClearActiveRecording
        }

        return false
    }

    func protectAgainstStaleStoppedStatusAfterStart() {
        compactStoppedProtectionUntil = Date().addingTimeInterval(staleStoppedProtectionIntervalAfterStart)
    }

    var staleStoppedProtectionIntervalAfterStart: TimeInterval {
        cameraBehavior.kind == .djiOsmoNano ? 15 : 4
    }

    func applyDumlRecordingHint(from value: Data) {
        guard let packet = DJIDUMLIncomingPacket(data: value),
              !packet.isResponse,
              let recordingState = packet.recordingStateHint else {
            return
        }

        guard shouldApplyLegacyDumlRecordingStatus else { return }

        if recordingState == .recording, !cameraBehavior.trustsDJIRecordingHints {
            onLog(
                "\(cameraName): ignored DJI recording hint cmdset 0x\(packet.commandSet.hexByte) cmd 0x\(packet.commandID.hexByte) for this camera profile."
            )
            return
        }

        onLog(
            "\(cameraName): DJI status hint cmdset 0x\(packet.commandSet.hexByte) cmd 0x\(packet.commandID.hexByte) -> \(recordingState.rawValue)."
        )
        onCameraStatus(
            cameraID,
            CameraStatusUpdate(
                recordingState: recordingState,
                canClearActiveRecording: canClearActiveRecording(with: recordingState)
            )
        )
    }

    func logUnhandledDumlPacket(from value: Data) {
        guard let packet = DJIDUMLIncomingPacket(data: value),
              !packet.isResponse,
              !packet.isCameraStatePush,
              packet.recordingStateHint == nil,
              packet.sender == dumlRouting.cameraAddress else {
            return
        }

        let payloadLabel = packet.payload.isEmpty ? "empty payload" : "payload \(packet.payload.hexString)"
        let label = "cmdset 0x\(packet.commandSet.hexByte) cmd 0x\(packet.commandID.hexByte), \(payloadLabel), flags 0x\(packet.flags.hexByte)"
        guard label != lastUnhandledDumlPacketLabel else { return }

        lastUnhandledDumlPacketLabel = label
        onLog("\(cameraName): DJI unhandled camera packet \(label).")
    }

    static func cameraStateModeLabel(_ value: UInt8) -> String {
        switch value {
        case 0x00:
            "takephoto (0x00)"
        case 0x01:
            "record/video (0x01)"
        case 0x02:
            "playback (0x02)"
        case 0x03:
            "transcode (0x03)"
        case 0x04:
            "tuning (0x04)"
        case 0x05:
            "savepower (0x05)"
        case 0x06:
            "download (0x06)"
        case 0x07:
            "new playback (0x07)"
        case 0x64:
            "other (0x64)"
        default:
            "unknown 0x\(value.hexByte)"
        }
    }

    static func captureMode(forDJIModeByte value: UInt8) -> CaptureMode? {
        switch value {
        case 0x00:
            .photo
        case 0x01:
            .video
        default:
            nil
        }
    }

    func shouldLogRawNotification(_ value: Data) -> Bool {
        guard let packet = DJIDUMLIncomingPacket(data: value) else { return true }
        if cameraBehavior.kind == .djiOsmoPocket3,
           !packet.isResponse,
           packet.isPocket3NoisyStatePacket {
            return false
        }
        return !packet.isHighFrequencyStatePush && !packet.isNanoConfigPush
    }

    func nextDumlPacket(
        routing: DJIDUMLRouting? = nil,
        commandSet: UInt8,
        commandID: UInt8,
        payload: Data,
        flags: UInt8 = 0x40
    ) -> DJISequencedCommand {
        let currentSequenceNumber = sequenceNumber
        defer { sequenceNumber &+= 1 }
        return DJISequencedCommand(
            sequenceNumber: currentSequenceNumber,
            data: DJIDUMLPacket.recordControl(
                sequenceNumber: currentSequenceNumber,
                routing: routing ?? dumlRouting,
                commandSet: commandSet,
                commandID: commandID,
                payload: payload,
                flags: flags
            )
        )
    }
}

private struct DJIDUMLRouting: Equatable {
    static let `default` = DJIDUMLRouting(appAddress: 0x02, cameraAddress: 0x01)

    var appAddress: UInt8
    var cameraAddress: UInt8

    var debugLabel: String {
        "app 0x\(appAddress.hexByte) -> camera 0x\(cameraAddress.hexByte)"
    }

}

private struct DJIDUMLIncomingPacket {
    var sender: UInt8
    var receiver: UInt8
    var sequenceNumber: UInt16
    var flags: UInt8
    var commandSet: UInt8
    var commandID: UInt8
    var payload: Data
    var resultCode: UInt8?

    var isResponse: Bool {
        flags & 0x80 == 0x80
    }

    var senderType: UInt8 {
        sender & 0x1F
    }

    var isHighFrequencyStatePush: Bool {
        !isResponse && isCameraStatePush
    }

    var isCameraStatePush: Bool {
        (commandSet == 0x02 && commandID == 0x80)
            || (commandSet == 0x0D && commandID == 0x02)
    }

    var isNanoConfigPush: Bool {
        !isResponse && commandSet == 0x00 && commandID == 0x99
    }

    var isPocket3NoisyStatePacket: Bool {
        (commandSet == 0x04 && commandID == 0x05)
            || (commandSet == 0x04 && commandID == 0x27)
    }

    var payloadWithoutResultCode: Data {
        guard resultCode != nil, !payload.isEmpty else { return payload }
        return Data(payload.dropFirst())
    }

    init?(data: Data) {
        guard data.count >= 13, data[data.startIndex] == 0x55 else { return nil }

        let sender = data[data.index(data.startIndex, offsetBy: 4)]
        let receiver = data[data.index(data.startIndex, offsetBy: 5)]
        guard sender != 0, receiver != 0 else { return nil }

        self.sender = sender
        self.receiver = receiver
        self.sequenceNumber = UInt16(data[data.index(data.startIndex, offsetBy: 6)]) << 8
            | UInt16(data[data.index(data.startIndex, offsetBy: 7)])
        self.flags = data[data.index(data.startIndex, offsetBy: 8)]
        self.commandSet = data[data.index(data.startIndex, offsetBy: 9)]
        self.commandID = data[data.index(data.startIndex, offsetBy: 10)]

        let payloadStart = data.index(data.startIndex, offsetBy: 11)
        let payloadEnd = data.index(data.endIndex, offsetBy: -2)
        if payloadStart < payloadEnd {
            self.payload = Data(data[payloadStart ..< payloadEnd])
            self.resultCode = payload.first
        } else {
            self.payload = Data()
            self.resultCode = nil
        }
    }

    var recordingStateHint: CameraRecordingState? {
        if commandSet == 0x01, commandID == 0x21 {
            return .recording
        }

        if commandSet == 0x01, commandID == 0x22 {
            return .stopped
        }

        if commandSet == 0x02,
           commandID == 0x02 || commandID == 0x7C,
           let first = payload.first {
            if first == 0x00 {
                return .stopped
            }
            if first == 0x01 {
                return .recording
            }
        }

        return nil
    }
}

private struct DJICameraStateSummary {
    enum Format {
        case full
        case compact
    }

    var format: Format
    var flags: UInt32
    var mode: UInt8
    var sdCardTotalSize: UInt32
    var sdCardFreeSize: UInt32
    var remainedTime: UInt32
    var videoRecordTime: UInt32
    var cameraType: UInt8
    var version: UInt8
    var batteryPercent: UInt8?
    var compactStateByte: UInt8?
    var nanoShootingMode: UInt8?

    init?(payload: Data) {
        if payload.count >= 37,
           let flags = payload.littleEndianUInt32(at: 0),
           let mode = payload.byte(at: 4),
           let sdCardTotalSize = payload.littleEndianUInt32(at: 5),
           let sdCardFreeSize = payload.littleEndianUInt32(at: 9),
           let remainedTime = payload.littleEndianUInt32(at: 17),
           let videoRecordTime = payload.littleEndianUInt16(at: 29),
           let cameraType = payload.byte(at: 33),
           let version = payload.byte(at: 36) {
            self.format = .full
            self.flags = flags
            self.mode = mode
            self.sdCardTotalSize = sdCardTotalSize
            self.sdCardFreeSize = sdCardFreeSize
            self.remainedTime = remainedTime
            self.videoRecordTime = UInt32(videoRecordTime)
            self.cameraType = cameraType
            self.version = version
            self.batteryPercent = nil
            self.compactStateByte = nil
            self.nanoShootingMode = DJINanoProtocol.shootingModeByte(from: payload)
            return
        }

        guard payload.count >= 34,
              let remainedTime = payload.littleEndianUInt32(at: 1),
              let flags = payload.littleEndianUInt16(at: 27),
              let videoRecordTime = payload.bigEndianUInt32(at: 29),
              let mode = payload.byte(at: 33) else {
            return nil
        }

        self.format = .compact
        self.flags = UInt32(flags)
        self.mode = mode
        self.sdCardTotalSize = 0
        self.sdCardFreeSize = 0
        self.remainedTime = remainedTime
        self.videoRecordTime = videoRecordTime
        self.cameraType = 0
        self.version = 0
        self.batteryPercent = payload.byte(at: 20)
        self.compactStateByte = payload.byte(at: 2)
        self.nanoShootingMode = nil
    }

    var captureMode: CaptureMode? {
        if let nanoShootingMode,
           let mode = CaptureMode.djiNanoMode(for: nanoShootingMode) {
            return mode
        }
        return DJIExperimentalBLEClient.captureMode(forDJIModeByte: mode)
    }

    var recordingState: CameraRecordingState? {
        guard mode == 0x01 else {
            return captureMode == nil ? nil : .stopped
        }
        switch format {
        case .full:
            return recordBits == 0 ? .stopped : .recording
        case .compact:
            return isCompactStoppedSignal ? .stopped : nil
        }
    }

    var canClearActiveRecording: Bool {
        true
    }

    var recordBits: UInt32 {
        (flags & 0x00C0) >> 6
    }

    var isCompactStoppedSignal: Bool {
        format == .compact && recordBits == 0 && videoRecordTime == 0
    }

    var isCompactRecordingSignal: Bool {
        format == .compact && mode == 0x01 && recordBits != 0
    }

    var compactExternalPowerConnected: Bool? {
        guard format == .compact else { return nil }
        return (flags & 0x0040) != 0
    }

    var compactNanoExternalPowerConnected: Bool? {
        guard format == .compact else { return nil }

        // Nano's camera and screen have separate batteries. The screen attachment
        // settles with both this flag and the trailing state value set. Once attached,
        // the screen battery is an external power source for the camera regardless of
        // whether the screen itself is connected to wall power.
        return (flags & 0x0040) != 0 && videoRecordTime == 1
    }

    var debugLabel: String {
        let sdCardBits = (flags & 0x3C00) >> 10
        switch format {
        case .full:
            let shootingMode = nanoShootingMode
                .map { "shootingMode \(DJIExperimentalBLEClient.cameraStateModeLabel($0))" }
                ?? "shootingMode unknown"
            return "workMode \(DJIExperimentalBLEClient.cameraStateModeLabel(mode)), \(shootingMode), recordBits \(recordBits), sdBits \(sdCardBits), remainingTime \(remainedTime)s, videoRecordTime \(videoRecordTime)s, sdFree \(sdCardFreeSize)/\(sdCardTotalSize), cameraType 0x\(cameraType.hexByte), version \(version), flags 0x\(flags.hexWord)"
        case .compact:
            let batteryByte = batteryPercent.map(String.init) ?? "unknown"
            let stateByte = compactStateByte.map(\.hexByte) ?? "unknown"
            return "compact mode byte \(DJIExperimentalBLEClient.cameraStateModeLabel(mode)), recordBits \(recordBits), videoRecordTime \(videoRecordTime)s, remainingTime \(remainedTime)s, batteryByte \(batteryByte), stateByte2 0x\(stateByte), flags 0x\(flags.hexWord)"
        }
    }

    var telemetry: CameraTelemetry? {
        var telemetry = CameraTelemetry()

        if let batteryPercent, batteryPercent <= 100 {
            telemetry.batteryPercent = Int(batteryPercent)
        }

        if sdCardTotalSize > 0, sdCardTotalSize != .max,
           sdCardFreeSize != .max, sdCardFreeSize <= sdCardTotalSize {
            telemetry.storageTotalMB = sdCardTotalSize
            telemetry.storageFreeMB = sdCardFreeSize
        }

        telemetry.lastUpdated = Date()
        return telemetry.isEmpty ? nil : telemetry
    }
}

private struct DJIAction6ShortState {
    var statusByte: UInt8
    var payload: Data

    init?(payload: Data) {
        guard payload.count >= 5, let statusByte = payload.byte(at: 0) else { return nil }
        guard statusByte == 0x01 || statusByte == 0x81 else { return nil }

        self.statusByte = statusByte
        self.payload = payload
    }

    var recordingState: CameraRecordingState {
        (statusByte & 0x80) != 0 ? .recording : .stopped
    }

    var debugLabel: String {
        "Action 6 short state \(recordingState.rawValue), statusByte 0x\(statusByte.hexByte), payload \(payload.hexString)"
    }
}

private struct DJICommandPacket {
    var label: String
    var command: DJISequencedCommand

    var sequenceNumber: UInt16 {
        command.sequenceNumber
    }

    var data: Data {
        command.data
    }
}

private struct DJISequencedCommand {
    var sequenceNumber: UInt16
    var data: Data
}

private enum DJIRSDKCommandType {
    static let noResponse: UInt8 = 0x00
    static let responseOrNot: UInt8 = 0x01
    static let waitResult: UInt8 = 0x02
    static let ackNoResponse: UInt8 = 0x20
}

private struct DJIRSDKIncomingFrame {
    var commandType: UInt8
    var sequenceNumber: UInt16
    var cmdSet: UInt8
    var cmdID: UInt8
    var payload: Data
    var rawData: Data

    var isResponse: Bool {
        commandType & 0x20 == 0x20
    }

    init?(data: Data) {
        guard data.count >= DJIRSDKPacket.minimumFrameLength,
              data[data.startIndex] == DJIRSDKPacket.startOfFrame,
              let declaredLength = DJIRSDKPacket.declaredLength(in: data) else {
            return nil
        }

        guard declaredLength == data.count,
              let embeddedHeaderChecksum = data.littleEndianUInt16(at: 10),
              let embeddedPacketChecksum = data.littleEndianUInt32(at: data.count - 4) else {
            return nil
        }

        let headerChecksum = DJIRSDKChecksum.crc16(Data(data.prefix(10)))
        let packetChecksum = DJIRSDKChecksum.crc32(Data(data.prefix(data.count - 4)))
        guard headerChecksum == embeddedHeaderChecksum,
              packetChecksum == embeddedPacketChecksum else {
            return nil
        }

        self.commandType = data[data.index(data.startIndex, offsetBy: 3)]
        self.sequenceNumber = UInt16(data[data.index(data.startIndex, offsetBy: 8)])
            | UInt16(data[data.index(data.startIndex, offsetBy: 9)]) << 8
        self.cmdSet = data[data.index(data.startIndex, offsetBy: 12)]
        self.cmdID = data[data.index(data.startIndex, offsetBy: 13)]

        let payloadStart = data.index(data.startIndex, offsetBy: 14)
        let payloadEnd = data.index(data.endIndex, offsetBy: -4)
        self.payload = payloadStart < payloadEnd ? Data(data[payloadStart ..< payloadEnd]) : Data()
        self.rawData = data
    }
}

private struct DJIRSDKConnectionRequest {
    var deviceID: UInt32
    var verifyMode: UInt8
    var verifyData: UInt16
    var cameraReserved: UInt8
    var payloadLength: Int
    var layoutLabel: String

    init?(payload: Data) {
        guard let deviceID = payload.littleEndianUInt32(at: 0) else { return nil }
        let candidates: [(label: String, verifyModeOffset: Int, verifyDataOffset: Int, cameraReservedOffset: Int)] = [
            ("standard", 26, 27, 29),
            ("compact", 25, 26, 28)
        ]
        let parsedCandidates = candidates.compactMap { candidate
            -> (label: String, verifyMode: UInt8, verifyData: UInt16, cameraReserved: UInt8)? in
            guard let verifyMode = payload.byte(at: candidate.verifyModeOffset),
                  let verifyData = payload.littleEndianUInt16(at: candidate.verifyDataOffset),
                  let cameraReserved = payload.byte(at: candidate.cameraReservedOffset) else {
                return nil
            }

            return (candidate.label, verifyMode, verifyData, cameraReserved)
        }

        guard let selected = parsedCandidates.first(where: { $0.verifyMode == 0x02 }) ?? parsedCandidates.first else {
            return nil
        }

        self.deviceID = deviceID
        self.verifyMode = selected.verifyMode
        self.verifyData = selected.verifyData
        self.cameraReserved = selected.cameraReserved
        self.payloadLength = payload.count
        self.layoutLabel = selected.label
    }

    var debugLabel: String {
        "\(layoutLabel) payload \(payloadLength) bytes, device 0x\(deviceID.hexWord), mode 0x\(verifyMode.hexByte), data 0x\(verifyData.hexWord), reserved 0x\(cameraReserved.hexByte)"
    }

    var cameraModel: CameraModel? {
        DJICameraAdvertisementClassifier.model(forEncodedRSDKDeviceID: deviceID)
    }
}

private struct DJIRSDKStatusPush {
    var cameraMode: UInt8
    var cameraStatus: UInt8
    var videoResolution: UInt8
    var frameRateIndex: UInt8
    var stabilizationMode: UInt8
    var recordTime: UInt16
    var fieldOfViewType: UInt8
    var photoRatio: UInt8
    var countdownRemainingSeconds: UInt16
    var timelapseIntervalTenths: UInt16
    var timelapseDurationSeconds: UInt16
    var remainingCapacityMB: UInt32
    var remainingPhotos: UInt32
    var remainingRecordTime: UInt32
    var userMode: UInt8
    var powerMode: UInt8
    var temperatureState: UInt8
    var photoCountdownMilliseconds: UInt32
    var loopRecordingSeconds: UInt16
    var batteryPercent: UInt8?

    init?(payload: Data) {
        guard payload.count >= 38,
              let cameraMode = payload.byte(at: 0),
              let cameraStatus = payload.byte(at: 1),
              let videoResolution = payload.byte(at: 2),
              let frameRateIndex = payload.byte(at: 3),
              let stabilizationMode = payload.byte(at: 4),
              let recordTime = payload.littleEndianUInt16(at: 5),
              let fieldOfViewType = payload.byte(at: 7),
              let photoRatio = payload.byte(at: 8),
              let countdownRemainingSeconds = payload.littleEndianUInt16(at: 9),
              let timelapseIntervalTenths = payload.littleEndianUInt16(at: 11),
              let timelapseDurationSeconds = payload.littleEndianUInt16(at: 13),
              let remainingCapacityMB = payload.littleEndianUInt32(at: 15),
              let remainingPhotos = payload.littleEndianUInt32(at: 19),
              let remainingRecordTime = payload.littleEndianUInt32(at: 23),
              let userMode = payload.byte(at: 27),
              let powerMode = payload.byte(at: 28),
              let temperatureState = payload.byte(at: 30),
              let photoCountdownMilliseconds = payload.littleEndianUInt32(at: 31),
              let loopRecordingSeconds = payload.littleEndianUInt16(at: 35) else {
            return nil
        }

        self.cameraMode = cameraMode
        self.cameraStatus = cameraStatus
        self.videoResolution = videoResolution
        self.frameRateIndex = frameRateIndex
        self.stabilizationMode = stabilizationMode
        self.recordTime = recordTime
        self.fieldOfViewType = fieldOfViewType
        self.photoRatio = photoRatio
        self.countdownRemainingSeconds = countdownRemainingSeconds
        self.timelapseIntervalTenths = timelapseIntervalTenths
        self.timelapseDurationSeconds = timelapseDurationSeconds
        self.remainingCapacityMB = remainingCapacityMB
        self.remainingPhotos = remainingPhotos
        self.remainingRecordTime = remainingRecordTime
        self.userMode = userMode
        self.powerMode = powerMode
        self.temperatureState = temperatureState
        self.photoCountdownMilliseconds = photoCountdownMilliseconds
        self.loopRecordingSeconds = loopRecordingSeconds
        self.batteryPercent = payload.byte(at: 37)
    }

    func cameraStatusUpdate(cameraModel: CameraModel) -> CameraStatusUpdate {
        CameraStatusUpdate(
            recordingState: recordingState,
            currentMode: captureMode(cameraModel: cameraModel),
            telemetry: telemetry(cameraModel: cameraModel),
            powerState: powerState,
            canClearActiveRecording: recordingState != .stopped || powerMode != 0x03,
            replacesDJIRSDKStatus: true
        )
    }

    var powerState: CameraPowerState? {
        switch powerMode {
        case 0x00:
            .awake
        case 0x03:
            .sleeping
        default:
            nil
        }
    }

    var recordingState: CameraRecordingState? {
        switch cameraStatus {
        case 0x03, 0x05:
            .recording
        case 0x00, 0x01, 0x02:
            .stopped
        default:
            nil
        }
    }

    func captureMode(cameraModel: CameraModel) -> CaptureMode? {
        CaptureMode.djiRSDKMode(for: cameraMode, model: cameraModel)
    }

    func hasCoherentCaptureSettings(cameraModel: CameraModel) -> Bool {
        guard let mode = captureMode(cameraModel: cameraModel) else { return false }

        switch mode {
        case .cameraVideo:
            return false
        case .photo:
            return Self.photoFormatLabel(videoResolution, cameraModel: cameraModel) != nil
                && Self.photoAspectRatioLabel(photoRatio) != nil
        case .selfie:
            return Self.videoResolutionLabel(videoResolution) != nil
        case .slowMotion, .video, .timelapse, .hyperlapse, .superNight,
             .boostVideo, .vortex, .panoramicSuperNight, .singleLensSuperNight:
            return Self.videoResolutionLabel(videoResolution) != nil
                && Self.frameRateLabel(frameRateIndex) != nil
        }
    }

    var captureSettingsFingerprint: [UInt32] {
        [
            UInt32(cameraMode),
            UInt32(videoResolution),
            UInt32(frameRateIndex),
            UInt32(stabilizationMode),
            UInt32(fieldOfViewType),
            UInt32(photoRatio),
            UInt32(timelapseIntervalTenths),
            UInt32(timelapseDurationSeconds),
            photoCountdownMilliseconds,
            UInt32(loopRecordingSeconds),
        ]
    }

    func telemetry(cameraModel: CameraModel) -> CameraTelemetry? {
        var telemetry = CameraTelemetry()
        let mode = captureMode(cameraModel: cameraModel)

        if let batteryPercent, batteryPercent <= 100 {
            telemetry.batteryPercent = Int(batteryPercent)
        }
        telemetry.cameraStatus = cameraStatusLabel
        telemetry.recordingElapsedSeconds = UInt32(recordTime)
        telemetry.countdownRemainingSeconds = countdownRemainingSeconds
        telemetry.temperatureStatus = temperatureStatusLabel
        telemetry.userMode = userModeLabel
        telemetry.fieldOfViewType = fieldOfViewType

        telemetry.storageFreeMB = remainingCapacityMB == .max ? nil : remainingCapacityMB
        if remainingRecordTime > 0 {
            telemetry.remainingVideoSeconds = remainingRecordTime
        }
        if remainingPhotos > 0 {
            telemetry.remainingPhotos = remainingPhotos
        }

        switch mode {
        case .photo:
            telemetry.videoResolution = Self.photoFormatLabel(videoResolution, cameraModel: cameraModel)
            telemetry.photoAspectRatio = Self.photoAspectRatioLabel(photoRatio)
            if frameRateIndex > 1 {
                telemetry.photoBurstCount = Int(frameRateIndex)
            }
            telemetry.photoCountdownMilliseconds = photoCountdownMilliseconds
        case .timelapse:
            telemetry.timelapseIntervalTenths = timelapseIntervalTenths
            telemetry.timelapseDurationSeconds = timelapseDurationSeconds
            telemetry.videoResolution = Self.videoResolutionLabel(videoResolution)
            telemetry.frameRate = Self.frameRateLabel(frameRateIndex)
        case .hyperlapse:
            telemetry.timelapseIntervalTenths = timelapseIntervalTenths
            telemetry.timelapseDurationSeconds = timelapseDurationSeconds
            telemetry.videoResolution = Self.videoResolutionLabel(videoResolution)
            telemetry.frameRate = Self.frameRateLabel(frameRateIndex)
            telemetry.hypersmooth = Self.stabilizationLabel(stabilizationMode)
        case .slowMotion, .video, .superNight, .boostVideo, .vortex,
             .panoramicSuperNight, .singleLensSuperNight:
            telemetry.videoResolution = Self.videoResolutionLabel(videoResolution)
            telemetry.frameRate = Self.frameRateLabel(frameRateIndex)
            telemetry.hypersmooth = Self.stabilizationLabel(stabilizationMode)
            telemetry.loopRecordingSeconds = loopRecordingSeconds
        case .selfie:
            telemetry.videoResolution = Self.videoResolutionLabel(videoResolution)
        case .cameraVideo, nil:
            break
        }

        let now = Date()
        telemetry.captureSettingsUpdatedAt = now
        telemetry.lastUpdated = now
        return telemetry.isEmpty ? nil : telemetry
    }

    var debugLabel: String {
        let mode = "mode 0x\(cameraMode.hexByte)"
        let state = recordingState?.rawValue ?? "status 0x\(cameraStatus.hexByte)"
        let battery = batteryPercent.map { "\($0)%" } ?? "unknown"
        return "\(mode), \(state), recordTime \(recordTime)s, remaining \(remainingRecordTime)s, storage \(remainingCapacityMB)MB, fovType \(fieldOfViewType), temperature \(temperatureStatusLabel), battery \(battery)"
    }

    var cameraStatusLabel: String {
        switch cameraStatus {
        case 0x00:
            "Screen Off"
        case 0x01:
            "Ready"
        case 0x02:
            "Playback"
        case 0x03:
            "Capturing"
        case 0x05:
            "Pre-recording"
        default:
            "Unknown (0x\(cameraStatus.hexByte))"
        }
    }

    var temperatureStatusLabel: String {
        switch temperatureState {
        case 0:
            "Normal"
        case 1:
            "Warning"
        case 2:
            "Too Hot to Record"
        case 3:
            "Shutting Down"
        default:
            "Unknown"
        }
    }

    var userModeLabel: String {
        guard (1 ... 5).contains(userMode) else { return "General" }
        return "Custom \(userMode)"
    }

    static func photoAspectRatioLabel(_ value: UInt8) -> String? {
        switch value {
        case 0:
            "4:3"
        case 1:
            "16:9"
        default:
            nil
        }
    }

    static func photoFormatLabel(_ value: UInt8, cameraModel: CameraModel) -> String? {
        if cameraModel == .djiOsmo360 {
            switch value {
            case 4:
                return "Ultra Wide 30MP"
            case 3:
                return "Wide 20MP"
            case 2:
                return "Standard 12MP"
            default:
                return nil
            }
        }

        switch value {
        case 4:
            return "Large"
        case 3:
            return "Medium"
        default:
            return nil
        }
    }

    static func videoResolutionLabel(_ value: UInt8) -> String? {
        switch value {
        case 10:
            "1080p"
        case 16:
            "4K 16:9"
        case 45:
            "2.7K 16:9"
        case 66:
            "1080p 9:16"
        case 67:
            "2.7K 9:16"
        case 95:
            "2.7K 4:3"
        case 103:
            "4K 4:3"
        case 109:
            "4K 9:16"
        default:
            nil
        }
    }

    static func frameRateLabel(_ value: UInt8) -> String? {
        switch value {
        case 1:
            "24fps"
        case 2:
            "25fps"
        case 3:
            "30fps"
        case 4:
            "48fps"
        case 5:
            "50fps"
        case 6:
            "60fps"
        case 7:
            "120fps"
        case 8:
            "240fps"
        case 10:
            "100fps"
        case 19:
            "200fps"
        default:
            nil
        }
    }

    static func stabilizationLabel(_ value: UInt8) -> String? {
        switch value {
        case 0:
            "Off"
        case 1:
            "RS"
        case 2:
            "HS"
        case 3:
            "RS+"
        case 4:
            "HB"
        default:
            nil
        }
    }
}

private struct DJIRSDKModeDetails {
    var modeName: String?
    var modeParameters: String?

    init?(payload: Data) {
        guard payload.count >= 25 else { return nil }

        let nameLength = min(Int(payload.byte(at: 1) ?? 0), 20)
        if nameLength > 0, payload.count >= 2 + nameLength {
            let start = payload.index(payload.startIndex, offsetBy: 2)
            let end = payload.index(start, offsetBy: nameLength)
            modeName = String(data: Data(payload[start ..< end]), encoding: .ascii)
        }

        guard let paramMarker = payload.byte(at: 23), paramMarker == 0x02 else { return }
        let parameterLength = min(Int(payload.byte(at: 24) ?? 0), 20)
        if parameterLength > 0, payload.count >= 25 + parameterLength {
            let start = payload.index(payload.startIndex, offsetBy: 25)
            let end = payload.index(start, offsetBy: parameterLength)
            modeParameters = String(data: Data(payload[start ..< end]), encoding: .ascii)
        }
    }

    var debugLabel: String {
        [modeName, modeParameters]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: " ")
    }

    var telemetry: CameraTelemetry? {
        var telemetry = CameraTelemetry()
        telemetry.modeName = modeName.flatMap { $0.isEmpty ? nil : $0 }
        telemetry.modeParameters = modeParameters.flatMap { $0.isEmpty ? nil : $0 }
        telemetry.lastUpdated = Date()
        return telemetry.isEmpty ? nil : telemetry
    }
}

private enum DJIRSDKPacket {
    static let startOfFrame: UInt8 = 0xAA
    static let minimumFrameLength = 18
    static let maximumFrameLength = 0x03FF
    static let headerLength = 12

    static func declaredLength(in data: Data) -> Int? {
        guard data.count >= 3,
              data[data.startIndex] == startOfFrame,
              let versionAndLength = data.littleEndianUInt16(at: 1) else {
            return nil
        }

        return Int(versionAndLength & 0x03FF)
    }

    static func hasValidHeader(in data: Data) -> Bool {
        guard data.count >= headerLength,
              data[data.startIndex] == startOfFrame,
              let embeddedChecksum = data.littleEndianUInt16(at: 10) else {
            return false
        }

        return DJIRSDKChecksum.crc16(Data(data.prefix(10))) == embeddedChecksum
    }

    static func connectionRequest(sequenceNumber: UInt16, requiresConfirmation: Bool = false) -> Data {
        var payload = Data()
        payload.appendLittleEndian(controllerDeviceID)
        payload.append(0x10)
        payload.append(contentsOf: controllerIdentifier)
        payload.appendLittleEndian(UInt32(0))
        payload.append(0x00)
        payload.append(requiresConfirmation ? 0x01 : 0x00)
        payload.appendLittleEndian(UInt16(0))
        payload.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        return frame(
            sequenceNumber: sequenceNumber,
            commandType: DJIRSDKCommandType.waitResult,
            commandSet: 0x00,
            commandID: 0x19,
            payload: payload
        )
    }

    static func connectionResponse(sequenceNumber: UInt16, cameraReserved: UInt8) -> Data {
        var payload = Data()
        payload.appendLittleEndian(controllerDeviceID)
        payload.append(0x00)
        payload.append(contentsOf: [cameraReserved, 0x00, 0x00, 0x00])

        return frame(
            sequenceNumber: sequenceNumber,
            commandType: DJIRSDKCommandType.ackNoResponse,
            commandSet: 0x00,
            commandID: 0x19,
            payload: payload
        )
    }

    static func recordControl(sequenceNumber: UInt16, isStarting: Bool) -> Data {
        var payload = Data()
        payload.appendLittleEndian(UInt32(0x33FF0000))
        payload.append(isStarting ? 0x00 : 0x01)
        payload.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        return frame(
            sequenceNumber: sequenceNumber,
            commandType: DJIRSDKCommandType.waitResult,
            commandSet: 0x1D,
            commandID: 0x03,
            payload: payload
        )
    }

    static func modeSwitch(sequenceNumber: UInt16, mode: UInt8) -> Data {
        var payload = Data()
        payload.appendLittleEndian(UInt32(0xFF330000))
        payload.append(mode)
        payload.append(contentsOf: [0x01, 0x47, 0x39, 0x36])

        return frame(
            sequenceNumber: sequenceNumber,
            commandType: DJIRSDKCommandType.waitResult,
            commandSet: 0x1D,
            commandID: 0x04,
            payload: payload
        )
    }

    static func highlight(sequenceNumber: UInt16) -> Data {
        frame(
            sequenceNumber: sequenceNumber,
            commandType: DJIRSDKCommandType.noResponse,
            commandSet: 0x00,
            commandID: 0x11,
            payload: Data([0x02, 0x01, 0x00, 0x00])
        )
    }

    static func statusSubscription(sequenceNumber: UInt16) -> Data {
        var payload = Data()
        payload.append(0x03)
        payload.append(0x14)
        payload.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        return frame(
            sequenceNumber: sequenceNumber,
            commandType: DJIRSDKCommandType.noResponse,
            commandSet: 0x1D,
            commandID: 0x05,
            payload: payload
        )
    }

    static func gpsData(sequenceNumber: UInt16, fix: DJIGPSFix) -> Data {
        gpsData(
            sequenceNumber: sequenceNumber,
            payload: DJIGPSPayloadEncoder.payload(for: fix)
        )
    }

    static func gpsData(sequenceNumber: UInt16, payload: Data) -> Data {
        return frame(
            sequenceNumber: sequenceNumber,
            commandType: DJIRSDKCommandType.noResponse,
            commandSet: 0x00,
            commandID: 0x17,
            payload: payload
        )
    }

    static func frame(
        sequenceNumber: UInt16,
        commandType: UInt8,
        commandSet: UInt8,
        commandID: UInt8,
        payload: Data
    ) -> Data {
        let totalLength = UInt16(minimumFrameLength + payload.count)
        let versionAndLength = totalLength
        var bytes = Data()

        bytes.append(startOfFrame)
        bytes.appendLittleEndian(versionAndLength)
        bytes.append(commandType)
        bytes.append(0x00)
        bytes.append(contentsOf: [0x00, 0x00, 0x00])
        bytes.appendLittleEndian(sequenceNumber)
        bytes.appendLittleEndian(DJIRSDKChecksum.crc16(bytes))
        bytes.append(commandSet)
        bytes.append(commandID)
        bytes.append(payload)
        bytes.appendLittleEndian(DJIRSDKChecksum.crc32(bytes))
        return bytes
    }

    private static let controllerIdentifier: Data = {
        let storageKey = "djiRSDKControllerIdentifier.v1"
        if let saved = UserDefaults.standard.data(forKey: storageKey), saved.count == 16 {
            return saved
        }

        var bytes = Data()
        let uuid = UUID().uuid
        withUnsafeBytes(of: uuid) { rawBuffer in
            bytes.append(contentsOf: rawBuffer)
        }
        let identifier = Data(bytes.prefix(16))
        UserDefaults.standard.set(identifier, forKey: storageKey)
        return identifier
    }()

    private static let controllerDeviceID: UInt32 = 0x00000001
}

private enum DJIRSDKChecksum {
    static func crc16(_ data: Data) -> UInt16 {
        var checksum: UInt16 = 0x3AA3
        for byte in data {
            checksum ^= UInt16(byte)
            for _ in 0 ..< 8 {
                if checksum & 0x0001 == 0x0001 {
                    checksum = (checksum >> 1) ^ 0xA001
                } else {
                    checksum >>= 1
                }
            }
        }
        return checksum
    }

    static func crc32(_ data: Data) -> UInt32 {
        var checksum: UInt32 = 0x00003AA3
        for byte in data {
            checksum ^= UInt32(byte)
            for _ in 0 ..< 8 {
                if checksum & 0x00000001 == 0x00000001 {
                    checksum = (checksum >> 1) ^ 0xEDB88320
                } else {
                    checksum >>= 1
                }
            }
        }
        return checksum
    }
}

private struct DJIWritableCharacteristic: Comparable {
    var serviceUUID: CBUUID
    var characteristic: CBCharacteristic

    var debugLabel: String {
        "\(serviceUUID.uuidString) / \(characteristic.uuid.uuidString)"
    }

    var isStandardBLETarget: Bool {
        DJIStandardBLEUUIDs.contains(serviceUUID.uuidString.uppercased())
            || DJIStandardBLEUUIDs.contains(characteristic.uuid.uuidString.uppercased())
    }

    var isClearlyGenericBLETarget: Bool {
        DJIClearlyGenericBLEUUIDs.contains(serviceUUID.uuidString.uppercased())
            || DJIClearlyGenericBLEUUIDs.contains(characteristic.uuid.uuidString.uppercased())
    }

    var isRSDKControlTarget: Bool {
        serviceUUID == DJIRSDKBLEUUID.service
            && characteristic.uuid == DJIRSDKBLEUUID.writeCharacteristic
    }

    var commandWriteTypes: [CBCharacteristicWriteType] {
        let canWriteWithResponse = characteristic.properties.contains(.write)
        let canWriteWithoutResponse = characteristic.properties.contains(.writeWithoutResponse)

        if canWriteWithoutResponse {
            return [.withoutResponse]
        }

        return canWriteWithResponse ? [.withResponse] : []
    }

    var statusProbeWriteTypes: [CBCharacteristicWriteType] {
        if characteristic.properties.contains(.write) {
            return [.withResponse]
        }

        if characteristic.properties.contains(.writeWithoutResponse) {
            return [.withoutResponse]
        }

        return []
    }

    private var priority: Int {
        let service = serviceUUID.uuidString.uppercased()
        let characteristicID = characteristic.uuid.uuidString.uppercased()
        var score = 0

        if characteristic.properties.contains(.write) { score += 100 }
        if characteristic.properties.contains(.writeWithoutResponse) { score += 60 }
        if characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) { score += 10 }
        if service.count > 8 { score += 8 }
        if characteristicID.count > 8 { score += 4 }
        if DJIStandardBLEUUIDs.contains(service) { score -= 80 }
        if DJIStandardBLEUUIDs.contains(characteristicID) { score -= 40 }

        return score
    }

    static func < (lhs: DJIWritableCharacteristic, rhs: DJIWritableCharacteristic) -> Bool {
        lhs.priority > rhs.priority
    }

    static func == (lhs: DJIWritableCharacteristic, rhs: DJIWritableCharacteristic) -> Bool {
        lhs.serviceUUID == rhs.serviceUUID && lhs.characteristic.uuid == rhs.characteristic.uuid
    }
}

private extension CBCharacteristicWriteType {
    var logLabel: String {
        switch self {
        case .withResponse:
            "withResponse"
        case .withoutResponse:
            "withoutResponse"
        @unknown default:
            "unknownWriteType"
        }
    }
}

private extension CBCharacteristic {
    var debugLabel: String {
        let serviceID = service?.uuid.uuidString ?? "unknown service"
        return "\(serviceID) / \(uuid.uuidString)"
    }
}

private extension Array where Element: Equatable {
    func uniqued() -> [Element] {
        reduce(into: []) { result, element in
            if !result.contains(element) {
                result.append(element)
            }
        }
    }
}

private let DJIStandardBLEUUIDs: Set<String> = [
    "1800", "1801", "180A", "180F", "1812",
    "2A00", "2A01", "2A04", "2A05", "2A19", "2A29", "2A4D", "2A4E", "2A4F"
]

private let DJIClearlyGenericBLEUUIDs: Set<String> = [
    "1800", "1801", "180A", "180F",
    "2A00", "2A01", "2A04", "2A05", "2A19", "2A29"
]

private enum DJIDUMLPacket {
    static func recordControl(
        sequenceNumber: UInt16,
        routing: DJIDUMLRouting,
        commandSet: UInt8,
        commandID: UInt8,
        payload: Data,
        flags: UInt8 = 0x40
    ) -> Data {
        DJINanoProtocol.frame(
            sequenceNumber: sequenceNumber,
            source: routing.appAddress,
            destination: routing.cameraAddress,
            flags: flags,
            commandSet: commandSet,
            commandID: commandID,
            payload: payload
        )
    }
}

private extension UInt8 {
    var hexByte: String {
        String(format: "%02X", self)
    }
}

private extension UInt16 {
    var hexWord: String {
        String(format: "%04X", self)
    }
}

private extension UInt32 {
    var hexWord: String {
        String(format: "%08X", self)
    }
}

private extension CBCharacteristicProperties {
    var debugLabels: [String] {
        var labels: [String] = []
        if contains(.broadcast) { labels.append("broadcast") }
        if contains(.read) { labels.append("read") }
        if contains(.writeWithoutResponse) { labels.append("writeWithoutResponse") }
        if contains(.write) { labels.append("write") }
        if contains(.notify) { labels.append("notify") }
        if contains(.indicate) { labels.append("indicate") }
        if contains(.authenticatedSignedWrites) { labels.append("signedWrites") }
        if contains(.extendedProperties) { labels.append("extended") }
        if contains(.notifyEncryptionRequired) { labels.append("notifyEncryption") }
        if contains(.indicateEncryptionRequired) { labels.append("indicateEncryption") }
        return labels.isEmpty ? ["unknown"] : labels
    }
}

private extension Data {
    var hexString: String {
        map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    mutating func appendLittleEndian(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }

    func byte(at offset: Int) -> UInt8? {
        guard offset >= 0, offset < count else { return nil }
        return self[index(startIndex, offsetBy: offset)]
    }

    func littleEndianUInt16(at offset: Int) -> UInt16? {
        guard let b0 = byte(at: offset),
              let b1 = byte(at: offset + 1) else {
            return nil
        }

        return UInt16(b0) | UInt16(b1) << 8
    }

    func littleEndianUInt32(at offset: Int) -> UInt32? {
        guard let b0 = byte(at: offset),
              let b1 = byte(at: offset + 1),
              let b2 = byte(at: offset + 2),
              let b3 = byte(at: offset + 3) else {
            return nil
        }

        return UInt32(b0)
            | UInt32(b1) << 8
            | UInt32(b2) << 16
            | UInt32(b3) << 24
    }

    func bigEndianUInt32(at offset: Int) -> UInt32? {
        guard let b0 = byte(at: offset),
              let b1 = byte(at: offset + 1),
              let b2 = byte(at: offset + 2),
              let b3 = byte(at: offset + 3) else {
            return nil
        }

        return UInt32(b0) << 24
            | UInt32(b1) << 16
            | UInt32(b2) << 8
            | UInt32(b3)
    }
}
