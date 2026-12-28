import CoreFoundation
import Foundation
import INSCameraServiceSDK

private final class Events {
    var logs: [String] = []
    var connections: [CameraConnectionState] = []
    var updates: [CameraStatusUpdate] = []
    var results: [CameraCommandResult] = []
}

@main
enum Insta360SDKAdapterRegression {
    static func spin(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: min(end, Date().addingTimeInterval(0.01))) }
    }

    static func waitUntil(line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline { spin(0.01) }
        precondition(condition(), "SDK adapter did not reach the expected state", line: line)
    }

    private static func make(_ name: String, model: CameraModel = .insta360X5) -> (Insta360SDKClient, Events) {
        let events = Events()
        let client = Insta360SDKClient(cameraID: UUID(), cameraName: name, cameraModel: model,
            onStatus: { _, state, _ in events.connections.append(state) },
            onCameraStatus: { _, update in events.updates.append(update) }, onLog: { events.logs.append($0) },
            onCommandCompleted: { events.results.append($0) })
        return (client, events)
    }

    private static let video = Data([0xfe, 0xef, 0xfe, 2, 0, 5, 0, 0x28, 0x17, 1, 0x60])
    private static let display = Data([0xfe, 0xef, 0xfe, 0x10, 0x81, 15, 0, 0x18, 0x5e, 0]) + Data("5.7K 2:1|30".utf8)
    private static let photoSelector = Data([0xfe, 0xef, 0xfe, 2, 0, 5, 0, 0x28, 0x17, 1, 0x70])
    private static let photoDisplay = Data([0xfe, 0xef, 0xfe, 0x10, 0x81, 18, 0, 8, 0x5e, 0]) + Data("18MP 6K2:1|OFF".utf8)
    private static let serial = Data([0xfe, 0xef, 0xfe, 7, 0, 6]) + Data("ABC123".utf8)

    private static func checkOneRModeConfirmation() {
        let (client, events) = make("ONE R ABC123", model: .insta360OneR)
        client.didConnect()
        let commands = INSBluetoothManager.instances.last!.commands
        commands.appliesModeChanges = false
        commands.options.photoSubMode = 0
        commands.options.videoSubMode = 0
        waitUntil { events.connections.last == .connected }
        precondition(commands.modeReadTimeout == 10 && commands.optionRequests.first == [41, 40])
        precondition(events.updates.last?.currentMode == nil && client.send(.startRecording).status == .skipped)
        client.observeOneRStatus(video)
        precondition(client.send(.capturePhoto).status == .skipped, "A selector alone cannot enable a shutter")
        waitUntil { events.updates.last?.currentMode == nil }
        client.observeOneRStatus(display)
        client.observeOneRStatus(serial)
        let setVideo = client.send(.setMode(.video))
        precondition(events.updates.last?.pendingSDKMode == .video && events.updates.last?.currentMode == nil)
        spin(1.7)
        precondition(events.results.isEmpty, "Pre-acceptance display data cannot confirm a mode switch")
        precondition(events.logs.contains { $0.contains("photoSubMode=0, videoSubMode=0") })
        client.observeOneRStatus(video)
        spin(1.6)
        precondition(events.results.isEmpty, "A mode preview alone cannot confirm Video")
        client.observeOneRStatus(display)
        waitUntil { events.results.contains { $0.id == setVideo.id && $0.status == .sent } }
        precondition(events.updates.last?.currentMode == .video && events.updates.last?.pendingSDKMode == nil)
        precondition(commands.modeChanges == 1 && commands.starts == 0 && commands.photos == 0)
        commands.optionsError = NSError(domain: "Partial", code: 206)
        commands.successTypesOverride = [41]
        waitUntil { events.updates.last?.currentMode == nil }
        precondition(client.send(.startRecording).status == .skipped, "Both SDK fields are required")
        commands.optionsError = nil
        commands.successTypesOverride = nil
        commands.options.videoSubMode = 100
        client.observeOneRStatus(video)
        client.observeOneRStatus(display)
        waitUntil { events.updates.last?.currentMode == .photo }
        precondition(client.send(.startRecording).status == .skipped)
        client.disconnectManagedConnection()
        client.didConnect()
        let replacement = INSBluetoothManager.instances.last!.commands
        replacement.options.photoSubMode = 0
        replacement.options.videoSubMode = 0
        client.observeOneRStatus(video)
        client.observeOneRStatus(display)
        waitUntil { events.connections.filter { $0 == .connected }.count == 2 }
        precondition(events.updates.last?.currentMode == nil, "A new session needs its own serial")
        replacement.holdOptions = true
        let delayed = client.send(.setMode(.video))
        waitUntil { replacement.heldOptions.contains { $0.0.contains(41) } }
        spin(5.2) // The SDK mode request can outlive the five-second capture status.
        replacement.releaseOptions()
        spin(0.1)
        precondition(!events.results.contains { $0.id == delayed.id },
            "A delayed mode response cannot confirm against an expired stopped observation")
        replacement.holdOptions = false
        replacement.releaseOptions()
        waitUntil { events.results.contains { $0.id == delayed.id && $0.status == .sent } }
        precondition(replacement.modeChanges == 1)
        client.disconnectManagedConnection()

        // A new, standalone SDK connection must retain normal Photo capture.
        client.didConnect()
        let standalone = INSBluetoothManager.instances.last!.commands
        standalone.options.photoSubMode = 0
        standalone.options.videoSubMode = 100
        waitUntil { events.connections.filter { $0 == .connected }.count == 3 }
        precondition(events.updates.last?.currentMode == .photo)
        let photo = client.send(.capturePhoto)
        precondition(photo.status == .queued && standalone.photos == 1 && standalone.starts == 0)
        waitUntil { events.results.contains { $0.id == photo.id && $0.status == .sent } }
        client.disconnectManagedConnection()
    }

    private static func makeOneRWithZeroPair() -> (Insta360SDKClient, Events, SDKTestCommands, INSCameraOptions) {
        let (client, events) = make("ONE R ABC123", model: .insta360OneR)
        client.didConnect()
        let commands = INSBluetoothManager.instances.last!.commands
        commands.appliesModeChanges = false
        commands.includeSuccessTypes = true
        commands.options.photoSubMode = 0
        commands.options.videoSubMode = 0
        let separate = INSCameraOptions()
        separate.photoSubMode = 100
        separate.videoSubMode = 0
        commands.separateModeReadOptions = separate
        waitUntil { events.connections.last == .connected }
        precondition(client.send(.startRecording).status == .skipped)
        return (client, events, commands, separate)
    }

    private static func makeOneRInVideo() -> (Insta360SDKClient, Events, SDKTestCommands, INSCameraOptions) {
        let (client, events, commands, separate) = makeOneRWithZeroPair()
        let setVideo = client.send(.setMode(.video))
        waitUntil { events.results.contains { $0.id == setVideo.id && $0.status == .sent } }
        precondition(commands.modeChanges == 1 && commands.starts == 0)
        precondition(commands.optionRequests.contains([41]) && commands.optionRequests.contains([40]))
        return (client, events, commands, separate)
    }

    private static func checkOneRStandaloneSelection() {
        // Build 149: [41, 40], [41] and [40] all succeed but always return zero.
        let (client, events, commands, separate) = makeOneRWithZeroPair()
        separate.photoSubMode = 0
        precondition(events.updates.last?.currentMode == nil && client.send(.capturePhoto).status == .skipped)
        let video = client.send(.setMode(.video))
        waitUntil { events.results.contains { $0.id == video.id && $0.status == .sent && $0.message.contains("selected in Multicam") } }
        precondition(events.updates.last?.currentMode == .video && events.updates.last?.pendingSDKMode == nil)
        precondition(commands.modeChanges == 1 && commands.starts == 0 && commands.photos == 0)
        precondition(commands.optionRequests.suffix(2) == [[41], [40]])
        waitForNextOneRStatus(client, commands, events)
        precondition(client.send(.capturePhoto).status == .skipped)
        let start = client.send(.startRecording)
        precondition(start.status == .queued && commands.starts == 0)
        waitUntil { commands.starts == 1 }
        precondition(commands.optionRequests.suffix(3) == [[41, 40], [41], [40]])
        waitForNextOneRStatus(client, commands, events)
        precondition(!events.results.contains { $0.id == start.id }, "Stopped status cannot confirm Start")
        commands.status.state = .normalCapture
        waitUntil { events.results.contains { $0.id == start.id && $0.status == .sent } }
        let stop = client.send(.stopRecording)
        commands.status.state = .notCapture
        waitUntil { events.results.contains { $0.id == stop.id && $0.status == .sent } }
        precondition(commands.starts == 1 && commands.stops == 1 && commands.photos == 0)

        let photo = client.send(.setMode(.photo))
        waitUntil { events.results.contains { $0.id == photo.id && $0.status == .sent } }
        precondition(events.updates.last?.currentMode == .photo && client.send(.startRecording).status == .skipped)
        precondition(commands.photos == 0 && commands.modeChanges == 2)
        let capture = client.send(.capturePhoto)
        waitUntil { events.results.contains { $0.id == capture.id && $0.status == .sent } }
        precondition(commands.photos == 1 && commands.starts == 1)
        // A manual clip contradicts the local Photo choice, even with two zeroes.
        commands.status.state = .normalCapture
        waitUntil { events.updates.last?.recordingState == .recording }
        commands.status.state = .notCapture
        waitUntil { events.updates.last?.recordingState == .stopped }
        precondition(events.updates.last?.currentMode == nil && client.send(.capturePhoto).status == .skipped)
        let reselect = client.send(.setMode(.photo))
        waitUntil { events.results.contains { $0.id == reselect.id && $0.status == .sent } }
        client.didConnect()
        let replacement = INSBluetoothManager.instances.last!.commands
        replacement.options.photoSubMode = 0
        replacement.options.videoSubMode = 0
        replacement.includeSuccessTypes = true
        waitUntil { events.connections.filter { $0 == .connected }.count == 2 }
        precondition(events.updates.last?.currentMode == nil && client.send(.capturePhoto).status == .skipped)
        client.disconnectManagedConnection()
    }

    private static func checkOneRLocalShutter() {
        for fromPhoto in [false, true] {
            let (client, events, commands, separate) = makeOneRWithZeroPair()
            separate.photoSubMode = 0
            let select = client.send(.setMode(fromPhoto ? .photo : .video))
            waitUntil { events.results.contains { $0.id == select.id && $0.status == .sent } }
            if fromPhoto {
                commands.holdStatus = true
                waitUntil { commands.heldStatus != nil }
            }
            // The combined reply stays at zero. Only individual reads show the switch.
            separate.photoSubMode = fromPhoto ? 100 : 0
            separate.videoSubMode = fromPhoto ? 0 : 100
            let tap = client.send(fromPhoto ? .capturePhoto : .startRecording)
            commands.holdStatus = false
            commands.heldStatus?(nil, commands.status)
            waitUntil { events.results.contains { $0.id == tap.id && $0.status == .failed } }
            precondition(events.updates.last?.currentMode == (fromPhoto ? .video : .photo))
            precondition(commands.starts == 0 && commands.photos == 0)
            client.disconnectManagedConnection()
        }
    }

    private static func checkOneRSecondClip() {
        let (client, events, commands, separate) = makeOneRWithZeroPair()
        separate.photoSubMode = 0
        for clip in 1...2 {
            let select = client.send(.setMode(.video))
            waitUntil { events.results.contains { $0.id == select.id && $0.status == .sent } }
            let start = client.send(.startRecording)
            waitUntil { commands.starts == clip }
            commands.options.photoSubMode = 100 // Only active capture reports Video.
            commands.status.state = .normalCapture
            waitUntil { events.results.contains { $0.id == start.id && $0.status == .sent } }
            let stop = client.send(.stopRecording)
            commands.options.photoSubMode = 0
            commands.status.state = .notCapture
            waitUntil { events.results.contains { $0.id == stop.id && $0.status == .sent } }
            precondition(commands.stops == clip && commands.modeChanges == clip && commands.photos == 0)
        }
        client.disconnectManagedConnection()
    }

    private static func checkOneRIncompleteSelection() {
        for missingWriteAck in [true, false] {
            let (client, events, commands, separate) = makeOneRWithZeroPair()
            separate.photoSubMode = 0
            commands.includeSuccessTypes = !missingWriteAck
            commands.holdOptions = true
            let request = client.send(.setMode(.video))
            waitUntil { commands.heldOptions.contains { $0.0 == [41, 40] } }
            commands.includeSuccessTypes = true
            commands.releaseOptions()
            waitUntil { commands.heldOptions.contains { $0.0 == [41] } }
            commands.releaseOptions()
            waitUntil { commands.heldOptions.contains { $0.0 == [40] } }
            if !missingWriteAck { commands.optionsError = NSError(domain: "SDKTest", code: 206) }
            commands.holdOptions = false
            commands.releaseOptions()
            commands.optionsError = nil
            waitForNextOneRStatus(client, commands, events)
            precondition(!events.results.contains { $0.id == request.id })
            precondition(events.updates.last?.currentMode == nil && client.send(.startRecording).status == .skipped)
            precondition(commands.modeChanges == 1 && commands.starts == 0 && commands.photos == 0)
            client.disconnectManagedConnection()
        }
    }

    private static func checkOneRSeparateModeReads() {
        let (client, events, commands, separate) = makeOneRInVideo()
        waitUntil { commands.optionRequests.filter { $0 == [40] }.count >= 2 }
        precondition(events.updates.last?.currentMode == .video, "An independently confirmed mode must survive a later poll")
        separate.photoSubMode = 0
        waitUntil { events.updates.last?.currentMode != .video }
        precondition(client.send(.startRecording).status == .skipped, "A later ambiguous pair cannot authorize Video")
        let ambiguous = client.send(.setMode(.video))
        spin(2.1)
        precondition(!events.results.contains { $0.id == ambiguous.id && $0.status == .sent })
        precondition(client.send(.startRecording).status == .skipped && commands.modeChanges == 2 && commands.starts == 0)
        client.disconnectManagedConnection()
    }

    private static func checkOneRStartDuringPoll() {
        let (client, events, commands, _) = makeOneRInVideo()
        commands.holdStatus = true
        waitUntil { commands.heldStatus != nil }
        let start = client.send(.startRecording)
        precondition(start.status == .queued && commands.starts == 0)
        commands.holdOptions = true
        commands.holdStatus = false
        commands.heldStatus?(nil, commands.status)
        commands.heldStatus = nil
        waitUntil { commands.heldOptions.contains { $0.0 == [41] } }
        precondition(commands.starts == 0)
        commands.holdOptions = false
        commands.releaseOptions()
        waitUntil { commands.starts == 1 }
        precondition(!events.results.contains { $0.id == start.id })
        commands.status.state = .normalCapture
        waitUntil { events.results.contains { $0.id == start.id && $0.status == .sent } }
        precondition(events.updates.last?.recordingState == .recording && events.updates.last?.currentMode == .video)
        let stop = client.send(.stopRecording)
        commands.status.state = .notCapture
        waitUntil { events.results.contains { $0.id == stop.id && $0.status == .sent } }
        precondition(commands.modeChanges == 1 && commands.starts == 1 && commands.stops == 1)
        client.disconnectManagedConnection()
    }

    private static func checkOneRPendingCaptureStatus() {
        enum Outcome { case switchedToPhoto, statusFailed, stopped }
        for outcome in [Outcome.switchedToPhoto, .statusFailed, .stopped] {
            let (client, events, commands, separate) = makeOneRInVideo()
            commands.holdStatus = true
            waitUntil { commands.heldStatus != nil }
            let start = client.send(.startRecording)
            precondition(start.status == .queued && commands.starts == 0)
            if outcome == .switchedToPhoto {
                separate.videoSubMode = 100
                separate.photoSubMode = 0
            } else if outcome == .stopped {
                precondition(client.send(.stopRecording).status == .queued && commands.stops == 1)
            }
            commands.holdStatus = false
            if outcome == .statusFailed {
                commands.heldStatus?(NSError(domain: "SDKTest", code: -1001), nil)
            } else {
                commands.heldStatus?(nil, commands.status)
            }
            commands.heldStatus = nil
            waitUntil { events.results.contains { $0.id == start.id && $0.status == .failed } }
            waitForNextOneRStatus(client, commands, events)
            precondition(commands.starts == 0 && commands.photos == 0 && commands.modeChanges == 1)
            client.disconnectManagedConnection()
        }
    }

    private static func checkOneRShutterWhileSwitching() {
        // The camera changes modes without sending any remote display packets.
        for fromPhoto in [false, true] {
            let (client, events, commands, separate) = makeOneRInVideo()
            if fromPhoto {
                separate.videoSubMode = 100
                separate.photoSubMode = 0
                waitUntil { events.updates.last?.currentMode == .photo }
            }
            commands.holdOptions = true
            waitUntil { commands.heldOptions.contains { $0.0 == [41] } }
            separate.videoSubMode = fromPhoto ? 0 : 100
            separate.photoSubMode = fromPhoto ? 100 : 0
            let shutter = client.send(fromPhoto ? .capturePhoto : .startRecording)
            precondition(shutter.status == .queued && commands.starts == 0 && commands.photos == 0)
            commands.holdOptions = false
            commands.releaseOptions()
            waitUntil { events.results.contains { $0.id == shutter.id && $0.status == .failed } }
            waitUntil { events.updates.last?.currentMode == (fromPhoto ? .video : .photo) }
            precondition(commands.starts == 0 && commands.photos == 0 && commands.modeChanges == 1)
            client.disconnectManagedConnection()
        }
    }

    private static func checkOneRShutterCancellation() {
        enum Interruption { case stop, disconnect, expired, display }
        for interruption in [Interruption.stop, .disconnect, .expired, .display] {
            let (client, events, commands, _) = makeOneRInVideo()
            commands.holdOptions = true
            waitUntil { commands.heldOptions.contains { $0.0 == [41] } }
            let start = client.send(.startRecording)
            precondition(start.status == .queued && client.send(.startRecording).status == .skipped)
            switch interruption {
            case .stop:
                precondition(client.send(.stopRecording).status == .queued && commands.stops == 1)
            case .disconnect:
                client.disconnectManagedConnection()
            case .expired:
                spin(Insta360SDKSession.statusLifetime + 0.6)
            case .display:
                client.observeOneRStatus(serial)
                client.observeOneRStatus(photoSelector)
                client.observeOneRStatus(photoDisplay)
            }
            commands.holdOptions = false
            commands.releaseOptions()
            waitUntil { events.results.contains { $0.id == start.id && $0.status == .failed } }
            spin(0.1)
            precondition(commands.starts == 0 && commands.photos == 0)
            client.disconnectManagedConnection()
        }
    }

    private static func checkOneRIdleReadRecovery() {
        let (client, events, commands, separate) = makeOneRInVideo()
        commands.holdOptions = true
        waitUntil { commands.heldOptions.contains { $0.0 == [41] } }
        let start = client.send(.startRecording)
        commands.optionsError = NSError(domain: "SDKTest", code: -1001)
        commands.releaseOptions()
        commands.holdOptions = false
        commands.optionsError = nil
        waitUntil { events.results.contains { $0.id == start.id && $0.status == .failed } }
        let count = commands.optionRequests.count
        spin(Insta360SDKSession.statusLifetime - 1)
        precondition(events.updates.last?.currentMode == nil && !commands.optionRequests.dropFirst(count).contains([41]))
        waitUntil { events.updates.last?.currentMode == .video }
        precondition(commands.starts == 0 && commands.modeChanges == 1, "Only mode reads may repeat")
        separate.videoSubMode = 100
        separate.photoSubMode = 0
        waitUntil { events.updates.last?.currentMode == .photo }
        commands.holdOptions = true
        waitUntil { commands.heldOptions.contains { $0.0 == [40] || $0.0 == [41] } }
        let photo = client.send(.capturePhoto)
        precondition(photo.status == .queued && commands.photos == 0)
        commands.holdOptions = false
        commands.releaseOptions()
        waitUntil { events.results.contains { $0.id == photo.id && $0.status == .sent } }
        precondition(commands.photos == 1 && commands.starts == 0)
        client.disconnectManagedConnection()
    }

    private static func checkOneRStartAfterFailedRead(recover: Bool) {
        let (client, events, commands, separate) = makeOneRInVideo()
        commands.holdOptions = true
        let start = client.send(.startRecording)
        commands.status.state = .normalCapture
        waitUntil { commands.heldOptions.contains { $0.0 == [41] } }
        // Lose the first individual read after Start. The next combined
        // response still reports two zeroes while the camera is recording.
        let count = commands.optionRequests.count
        commands.optionsError = NSError(domain: "SDKTest", code: 206)
        commands.holdOptions = false
        commands.releaseOptions()
        commands.optionsError = nil
        if !recover { separate.photoSubMode = 0 }
        waitUntil { commands.optionRequests.dropFirst(count).contains([40]) }
        if recover {
            waitUntil { events.results.contains { $0.id == start.id && $0.status == .sent } }
            precondition(events.updates.last?.currentMode == .video)
        } else {
            waitUntil { commands.optionRequests.dropFirst(count).filter { $0 == [41, 40] }.count >= 2 }
            precondition(!events.results.contains { $0.id == start.id } && events.updates.last?.currentMode == nil)
        }
        let reads = commands.optionRequests.dropFirst(count)
        precondition(reads.contains([41, 40]) && reads.filter { $0 == [41] }.count == 1
            && reads.filter { $0 == [40] }.count == 1, "At most one recovery pair per Start")
        precondition(events.updates.last?.recordingState == .recording)
        let stop = client.send(.stopRecording)
        commands.status.state = .notCapture
        waitUntil { events.results.contains { $0.id == stop.id && $0.status == .sent } }
        precondition(commands.modeChanges == 1 && commands.starts == 1 && commands.stops == 1 && commands.photos == 0)
        client.disconnectManagedConnection()
    }

    private static func checkOneRDisplaySupersededByPhoto(submode: UInt32) {
        let (client, events, commands, separate) = makeOneRInVideo()
        commands.holdOptions = true
        waitUntil { commands.heldOptions.contains { $0.0 == [41] } }
        client.observeOneRStatus(serial)
        client.observeOneRStatus(video)
        client.observeOneRStatus(display)
        separate.videoSubMode = 100
        separate.photoSubMode = submode
        commands.holdOptions = false
        commands.releaseOptions()
        if submode == 0 {
            waitUntil { events.updates.last?.currentMode == .photo }
            separate.videoSubMode = 0
        }
        waitUntil { events.updates.last?.currentMode == nil }
        // The next combined zero pair arrives while the older display is still fresh.
        let count = commands.optionRequests.count
        waitForNextOneRStatus(client, commands, events)
        precondition(commands.optionRequests.dropFirst(count).contains([41, 40]))
        precondition(client.send(.startRecording).status == .skipped, "Older Video feedback cannot override Photo")
        precondition(client.send(.capturePhoto).status == .skipped && events.updates.last?.currentMode == nil)
        precondition(commands.starts == 0 && commands.photos == 0)
        client.disconnectManagedConnection()
    }

    private static func waitForNextOneRStatus(_ client: Insta360SDKClient, _ commands: SDKTestCommands, _ events: Events) {
        // Mark the next status so we know the combined zero pair has been processed.
        client.setRecordingElapsedVisible(true)
        commands.status.captureTime += 1
        waitUntil { events.updates.last?.telemetry?.recordingElapsedSeconds == UInt32(commands.status.captureTime) }
    }

    private static func checkOneRCameraModeChange() {
        let (client, events, commands, separate) = makeOneRInVideo()
        commands.holdOptions = true
        waitUntil { commands.heldOptions.contains { $0.0 == [41] } }
        commands.releaseOptions()
        waitUntil { commands.heldOptions.contains { $0.0 == [40] } }

        client.observeOneRStatus(serial)
        client.observeOneRStatus(photoSelector)
        precondition(events.updates.last?.currentMode == .video, "A preview alone cannot revoke an SDK-confirmed mode")
        client.observeOneRStatus(photoDisplay)
        precondition(events.updates.last?.currentMode == nil)
        precondition(client.send(.startRecording).status == .skipped && client.send(.capturePhoto).status == .skipped)

        commands.releaseOptions() // Complete the old Video pair after the camera switched to Photo.
        waitUntil { commands.heldOptions.contains { $0.0 == [41] } }
        precondition(events.updates.last?.currentMode == nil && client.send(.startRecording).status == .skipped,
            "A poll started before the switch cannot restore Start")
        separate.videoSubMode = 100
        separate.photoSubMode = 0
        commands.holdOptions = false
        commands.releaseOptions()
        waitUntil { events.updates.last?.currentMode == .photo }

        // The reverse transition happens between polls. Capture must be blocked immediately.
        client.observeOneRStatus(video)
        client.observeOneRStatus(display)
        precondition(events.updates.last?.currentMode == nil)
        precondition(client.send(.capturePhoto).status == .skipped && client.send(.startRecording).status == .skipped)
        separate.videoSubMode = 0
        separate.photoSubMode = 100
        waitUntil { events.updates.last?.currentMode == .video }
        precondition(commands.starts == 0 && commands.photos == 0 && commands.modeChanges == 1)
        client.disconnectManagedConnection()
    }

    private static func checkOneRFirstProbe(reversed: Bool) {
        let (client, events, commands, _) = makeOneRWithZeroPair()
        client.observeOneRStatus(serial)
        commands.holdOptions = true
        let request = client.send(.setMode(.video))
        waitUntil { commands.heldOptions.contains { $0.0 == [41, 40] } }
        client.observeOneRStatus(photoSelector)
        client.observeOneRStatus(photoDisplay)
        commands.releaseOptions()
        waitUntil { commands.heldOptions.contains { $0.0 == [41] } }
        commands.releaseOptions()
        waitUntil { commands.heldOptions.contains { $0.0 == [40] } }

        if reversed {
            client.observeOneRStatus(video)
            client.observeOneRStatus(display)
            client.observeOneRStatus(photoSelector)
            client.observeOneRStatus(photoDisplay)
            commands.releaseOptions() // The delayed pair still says Video.
            waitUntil { commands.heldOptions.contains { $0.0.contains(41) } }
            precondition(!events.results.contains { $0.id == request.id })
            precondition(client.send(.startRecording).status == .skipped && commands.starts == 0)
            client.observeOneRStatus(video)
            client.observeOneRStatus(display)
        } else {
            // An unrelated packet must not turn the earlier Photo display into a new switch.
            client.observeOneRStatus(Data([0xfe, 0xef, 0xfe, 2, 0x81, 5, 0, 0, 0x48, 10, 0x60]))
        }
        commands.holdOptions = false
        commands.releaseOptions()
        waitUntil { events.results.contains { $0.id == request.id && $0.status == .sent } }
        precondition(commands.modeChanges == 1 && commands.optionRequests.filter { $0 == [41] }.count == 1)
        client.disconnectManagedConnection()
    }

    private static func checkOneRRapidModeChanges(fromPhoto: Bool, intermediateDisplay: Bool) {
        let (client, events, commands, separate) = makeOneRInVideo()
        func sdkMode(photo: Bool) {
            separate.videoSubMode = photo ? 100 : 0
            separate.photoSubMode = photo ? 0 : 100
        }
        func showMode(photo: Bool) {
            client.observeOneRStatus(photo ? photoSelector : video)
            client.observeOneRStatus(photo ? photoDisplay : display)
        }
        let original: CaptureMode = fromPhoto ? .photo : .video
        sdkMode(photo: fromPhoto)
        waitUntil { events.updates.last?.currentMode == original }
        client.observeOneRStatus(serial)
        commands.holdOptions = true
        // Without an intermediate display, the poll starts with the original
        // mode. The first SDK reply is what rules that mode out.
        showMode(photo: intermediateDisplay ? !fromPhoto : fromPhoto)
        waitUntil { commands.heldOptions.contains { $0.0 == [41] } }
        sdkMode(photo: !fromPhoto)
        if !intermediateDisplay {
            client.observeOneRStatus(fromPhoto ? video : photoSelector) // Preview only.
            if fromPhoto { separate.videoSubMode = 7 } // Advanced Video rules out Photo.
        }
        commands.releaseOptions()
        waitUntil { commands.heldOptions.contains { $0.0 == [40] } }

        // Switch back while the second SDK reply is outstanding. Even when
        // this matches the original display, it must supersede the stale pair.
        precondition(events.updates.last?.currentMode == nil)
        let beforeReversal = events.updates.count
        showMode(photo: fromPhoto)
        commands.releaseOptions()
        waitUntil { commands.heldOptions.contains { $0.0 == [41] } }
        precondition(events.updates.dropFirst(beforeReversal).allSatisfy { $0.currentMode == nil })
        precondition(client.send(.capturePhoto).status == .skipped && client.send(.startRecording).status == .skipped)
        precondition(events.updates.last?.currentMode == nil && commands.photos == 0 && commands.starts == 0)

        // Repeating the same display should let the fresh poll finish.
        showMode(photo: fromPhoto)
        sdkMode(photo: fromPhoto)
        commands.releaseOptions()
        waitUntil { commands.heldOptions.contains { $0.0 == [40] } }
        showMode(photo: fromPhoto)
        commands.holdOptions = false
        commands.releaseOptions()
        waitUntil { events.updates.last?.currentMode == original }
        precondition(client.send(fromPhoto ? .capturePhoto : .startRecording).status == .queued)
        precondition(commands.modeChanges == 1 && (fromPhoto ? commands.photos == 1 : commands.starts == 1))
        client.disconnectManagedConnection()
    }

    private static func checkOneRContradictoryVideoRead(fromPhoto: Bool) {
        let (client, events, commands, separate) = makeOneRInVideo()
        let selector = fromPhoto ? photoSelector : video
        let settings = fromPhoto ? photoDisplay : display
        if fromPhoto {
            separate.videoSubMode = 100
            separate.photoSubMode = 0
            waitUntil { events.updates.last?.currentMode == .photo }
        }
        commands.holdOptions = true
        waitUntil { commands.heldOptions.contains { $0.0 == [41] } }
        client.observeOneRStatus(serial)
        client.observeOneRStatus(selector)
        client.observeOneRStatus(settings)
        separate.videoSubMode = fromPhoto ? 7 : 100 // Advanced Video or inactive Video.
        commands.releaseOptions() // Return Video and keep Photo in flight.
        waitUntil { commands.heldOptions.contains { $0.0 == [40] } }
        precondition(events.updates.last?.currentMode == nil)
        precondition(client.send(.startRecording).status == .skipped && client.send(.capturePhoto).status == .skipped)

        commands.optionsError = NSError(domain: "SDKTest", code: 206)
        commands.holdOptions = false
        commands.releaseOptions()
        commands.optionsError = nil
        waitForNextOneRStatus(client, commands, events)
        precondition(client.send(.startRecording).status == .skipped && client.send(.capturePhoto).status == .skipped)
        precondition(commands.starts == 0 && commands.photos == 0 && events.updates.last?.currentMode == nil)

        client.observeOneRStatus(selector)
        client.observeOneRStatus(settings)
        waitUntil { events.updates.last?.currentMode == (fromPhoto ? .photo : .video) }
        precondition(client.send(fromPhoto ? .capturePhoto : .startRecording).status == .queued)
        precondition(fromPhoto ? commands.photos == 1 : commands.starts == 1)
        client.disconnectManagedConnection()
    }

    private static func checkOneRBothModesInactive() {
        let (client, events, commands, separate) = makeOneRInVideo()
        let count = commands.optionRequests.count
        client.observeOneRStatus(serial)
        client.observeOneRStatus(photoSelector)
        client.observeOneRStatus(photoDisplay)
        separate.videoSubMode = 100
        separate.photoSubMode = 100
        waitUntil { commands.optionRequests.dropFirst(count).contains([40]) }
        waitForNextOneRStatus(client, commands, events)
        precondition(client.send(.capturePhoto).status == .skipped, "Two inactive families must retire older Photo feedback")
        precondition(events.updates.last?.currentMode == nil && commands.photos == 0 && commands.starts == 0)
        client.disconnectManagedConnection()
    }

    private static func checkOneRPhotoAfterFailedRead() {
        let (client, events, commands, separate) = makeOneRInVideo()
        commands.holdOptions = true
        let photo = client.send(.setMode(.photo))
        waitUntil { commands.heldOptions.contains { $0.0 == [41] } }
        // The write was accepted but the camera is still in Video. Lose one
        // individual read and let the combined request return two zeroes.
        let count = commands.optionRequests.count
        commands.optionsError = NSError(domain: "SDKTest", code: 206)
        commands.holdOptions = false
        commands.releaseOptions()
        commands.optionsError = nil
        waitUntil { commands.optionRequests.dropFirst(count).contains([40]) || events.results.contains { $0.id == photo.id } }
        precondition(commands.optionRequests.dropFirst(count).contains([41, 40]))
        precondition(!events.results.contains { $0.id == photo.id } && events.updates.last?.pendingSDKMode == .photo)
        precondition(client.send(.capturePhoto).status == .skipped && commands.photos == 0)
        separate.videoSubMode = 100
        separate.photoSubMode = 0
        waitUntil { events.results.contains { $0.id == photo.id && $0.status == .sent } }
        precondition(commands.modeChanges == 2 && events.updates.last?.currentMode == .photo)
        precondition(client.send(.capturePhoto).status == .queued && commands.photos == 1)
        client.disconnectManagedConnection()
    }

    static func main() {
        let (first, events) = make("X5")
        let (second, otherEvents) = make("X6", model: .insta360X6)
        first.didConnect()
        second.didConnect()
        waitUntil { events.connections.last == .connected && otherEvents.connections.last == .connected }
        let managers = INSBluetoothManager.instances
        precondition(managers.count == 2 && INSCameraManager.usb().setupCount == 1)
        precondition(events.connections.last == .connected && otherEvents.connections.last == .connected)
        precondition(events.updates.last?.recordingState == .stopped && events.updates.last?.currentMode == .video)
        let commands = managers[0].commands
        let internalStorage = INSCameraStorageStatus()
        internalStorage.cardLocation = .inner
        let sdStorage = INSCameraStorageStatus()
        sdStorage.cardLocation = .SD
        managers[1].commands.options.storageStatus = nil
        managers[1].commands.options.cameraStorageStatus = internalStorage
        managers[1].commands.options.storageStateList = NSMutableArray(array: [sdStorage])
        precondition(commands !== managers[1].commands)
        waitUntil { events.updates.last?.telemetry?.batteryPercent == 50
            && otherEvents.updates.last?.telemetry?.storageVolumes?.count == 2 }
        precondition(events.updates.last?.telemetry?.batteryPercent == 50)
        precondition(events.updates.last?.telemetry?.storageFreeMB == 10)
        precondition(otherEvents.updates.last?.telemetry?.storageVolumes?.map(\.location) == [.internalStorage, .sdCard])
        precondition(otherEvents.updates.last?.telemetry?.storageVolumes?.map(\.freeMB) == [10, 10])
        precondition(otherEvents.updates.last?.telemetry?.storageFreeMB == nil)
        precondition(managers[1].commands.optionRequests.contains { $0.contains(NSNumber(value: INSCameraOptionsType.storageStateList.rawValue)) })

        // A status response issued before Stop must not confirm that Stop.
        commands.holdOptions = true
        waitUntil { !commands.heldOptions.isEmpty }
        let stop = first.send(.stopRecording)
        precondition(stop.status == .queued && commands.stops == 1)
        commands.releaseOptions()
        spin(0.05)
        precondition(!events.results.contains { $0.id == stop.id && $0.status == .sent })
        commands.holdOptions = false
        waitUntil { events.results.contains { $0.id == stop.id && $0.status == .sent } }

        commands.acceptCapture = false
        let start = first.send(.startRecording)
        precondition(start.status == .queued && commands.starts == 1)
        precondition(first.send(.startRecording).status == .skipped && commands.starts == 1)
        precondition(managers[1].commands.starts == 0)
        let pendingStartCallback = commands.startCompletion
        let replacingStop = first.send(.stopRecording)
        precondition(replacingStop.status == .queued)
        precondition(events.results.contains { $0.id == start.id && $0.status == .failed })
        pendingStartCallback?(nil)
        waitUntil { events.results.contains { $0.id == replacingStop.id && $0.status == .sent } }
        precondition(commands.starts == 1 && managers[1].commands.stops == 0)

        // The real adapter's timer must continue while UI tracking uses a common mode.
        let tracking = CFRunLoopMode(rawValue: "Insta360SDKTrackingRegression" as CFString)
        CFRunLoopAddCommonMode(CFRunLoopGetMain(), tracking)
        let before = commands.statusRequests
        CFRunLoopRunInMode(tracking, 1.65, false)
        precondition(commands.statusRequests > before)
        precondition(commands.heartbeats == 0, "Do not apply socket heartbeat instructions to Bluetooth")
        first.disconnectManagedConnection()
        second.disconnectManagedConnection()
        precondition(!INSCameraManager.usb().isSetup)
        let afterDisconnect = commands.statusRequests
        spin(0.6)
        precondition(commands.statusRequests == afterDisconnect)

        for scenario in ["both", "no-card", "full", "invalid-card", "invalid-capacity", "duplicate-card",
                         "partial", "sd-only", "battery-scale-zero", "battery-zero", "empty-list", "bad-internal"] {
            let (camera, collected) = make("X6 " + scenario, model: .insta360X6)
            camera.didConnect()
            let c = INSBluetoothManager.instances.last!.commands
            let inner = INSCameraStorageStatus(); inner.cardLocation = .inner
            let sd = INSCameraStorageStatus(); sd.cardLocation = .SD; sd.freeSpace = 5 * 1_048_576
            if scenario == "no-card" { sd.cardState = .noCard }
            if scenario == "full" { sd.cardState = .noSpace; sd.freeSpace = 0 }
            if scenario == "invalid-card" { sd.cardState = .invalidFormat }
            if scenario == "invalid-capacity" { sd.freeSpace = sd.totalSpace + 1 }
            if scenario == "bad-internal" { inner.cardState = .unknownError }
            var list = scenario == "empty-list" ? [] : [sd]
            if scenario == "duplicate-card" { list.append(sd) }
            c.options.cameraStorageStatus = inner
            c.options.storageStateList = NSMutableArray(array: list)
            if scenario == "battery-scale-zero" { c.options.batteryStatus?.batteryScale = 0 }
            if scenario == "battery-zero" { c.options.batteryStatus?.batteryLevel = 0 }
            if scenario == "partial" || scenario == "sd-only" {
                c.optionsError = NSError(domain: "SDKTest", code: 206)
                c.successTypesOverride = [NSNumber(value: INSCameraOptionsType.batteryStatus.rawValue),
                    NSNumber(value: (scenario == "partial" ? INSCameraOptionsType.storageState : .storageStateList).rawValue)]
            }
            waitUntil { collected.updates.last?.telemetry?.storageVolumes != nil }
            let t = collected.updates.last!.telemetry!
            let volumes = t.storageVolumes!
            let hasSD = !["partial", "duplicate-card", "empty-list"].contains(scenario)
            precondition(volumes.count == ((scenario == "sd-only" ? 0 : 1) + (hasSD ? 1 : 0)), scenario)
            if let value = volumes.first(where: { $0.location == .sdCard }) {
                precondition(value.state == (scenario == "no-card" ? .notInserted
                    : ["invalid-card", "invalid-capacity"].contains(scenario) ? .unavailable : .available), scenario)
                if scenario == "full" { precondition(value.freeMB == 0) }
                if scenario == "both" { precondition(value.freeMB == 5) }
            }
            precondition(t.batteryPercent == (scenario == "battery-scale-zero" ? nil : scenario == "battery-zero" ? 0 : 50), scenario)
            precondition(t.storageFreeMB == nil, "Do not aggregate X6 volumes or imply a primary destination")
            camera.disconnectManagedConnection()
        }

        let (singleVolume, singleEvents) = make("ONE X metadata", model: .insta360OneX)
        singleVolume.didConnect()
        let singleCommands = INSBluetoothManager.instances.last!.commands
        singleCommands.options.batteryStatus?.batteryLevel = 0
        singleCommands.options.storageStatus?.cardState = .noSpace
        singleCommands.options.storageStatus?.freeSpace = 0
        waitUntil { singleEvents.updates.last?.telemetry?.storageVolumes != nil }
        let singleTelemetry = singleEvents.updates.last!.telemetry!
        precondition(singleTelemetry.batteryPercent == 0)
        precondition(singleTelemetry.storageVolumes?.map(\.location) == [.sdCard])
        precondition(singleTelemetry.storageFreeMB == 0)
        singleVolume.disconnectManagedConnection()

        // A canceled connection and its delegate belong to their original generation.
        INSBluetoothManager.autoConnect = false
        first.didConnect()
        let canceled = INSBluetoothManager.instances.last!
        let lateConnection = canceled.connectionCompletion
        let lateDelegate = canceled.delegate
        first.disconnectManagedConnection()
        precondition(canceled.cancellations == 1)
        INSBluetoothManager.autoConnect = true
        first.didConnect()
        waitUntil { INSBluetoothManager.instances.last!.commands.statusRequests > 0 }
        let current = INSBluetoothManager.instances.last!
        let failuresBefore = events.connections.filter { if case .failed = $0 { true } else { false } }.count
        lateConnection?(nil, INSBluetoothDevice(id: first.cameraID))
        lateDelegate?.device(INSBluetoothDevice(id: first.cameraID), didDisconnectWithError: nil)
        spin(0.1)
        precondition(events.connections.last == .connected)
        precondition(events.connections.filter { if case .failed = $0 { true } else { false } }.count == failuresBefore)
        precondition(current.disconnections == 0)
        current.state = .bluetoothDisable
        waitUntil { events.connections.contains { if case .failed = $0 { true } else { false } } }
        precondition(current.disconnections == 1 && !INSCameraManager.usb().isSetup)

        let (partial, partialEvents) = make("X4", model: .insta360X4)
        partial.didConnect()
        let partialCommands = INSBluetoothManager.instances.last!.commands
        partialCommands.optionsError = NSError(domain: "SDKTest", code: 206)
        partialCommands.successTypesOverride = [NSNumber(value: INSCameraOptionsType.photoSubMode.rawValue)]
        waitUntil { partialEvents.connections.last == .connected }
        precondition(partialEvents.updates.last?.currentMode == nil)
        precondition(partial.send(.startRecording).status == .skipped)
        partialCommands.optionsError = nil
        partialCommands.successTypesOverride = nil
        let mode = partial.send(.setMode(.video))
        precondition(mode.status == .queued)
        waitUntil { partialEvents.results.contains { $0.id == mode.id && $0.status == .sent } }
        partial.disconnectManagedConnection()

        // Replay the X3 mode pair through the real adapter. The vendor's
        // Photo-first interpretation must not authorize or confirm Video.
        let (zeroPair, zeroEvents) = make("X3 Photo priority", model: .insta360X3)
        zeroPair.didConnect()
        let zeroCommands = INSBluetoothManager.instances.last!.commands
        zeroCommands.options.photoSubMode = 0
        zeroCommands.options.videoSubMode = 0
        waitUntil { zeroEvents.connections.last == .connected }
        precondition(zeroEvents.updates.last?.currentMode == .photo)
        precondition(zeroPair.send(.startRecording).status == .skipped && zeroCommands.starts == 0)
        let zeroPhoto = zeroPair.send(.capturePhoto)
        precondition(zeroPhoto.status == .queued && zeroCommands.photos == 1)
        waitUntil { zeroEvents.results.contains { $0.id == zeroPhoto.id && $0.status == .sent } }
        zeroCommands.appliesModeChanges = false
        let zeroSelectPhoto = zeroPair.send(.setMode(.photo))
        precondition(zeroSelectPhoto.status == .queued)
        precondition(!zeroEvents.results.contains { $0.id == zeroSelectPhoto.id },
            "Photo acceptance alone cannot confirm a mode change")
        waitUntil { zeroEvents.results.contains { $0.id == zeroSelectPhoto.id && $0.status == .sent } }
        let zeroSelectVideo = zeroPair.send(.setMode(.video))
        precondition(zeroSelectVideo.status == .queued)
        spin(1.8)
        precondition(!zeroEvents.results.contains { $0.id == zeroSelectVideo.id },
            "A zero pair must not confirm normal Video")
        precondition(zeroPair.send(.startRecording).status == .skipped && zeroCommands.starts == 0)
        let zeroStop = zeroPair.send(.stopRecording)
        precondition(zeroStop.status == .queued && zeroCommands.stops == 1)
        waitUntil { zeroEvents.results.contains { $0.id == zeroStop.id && $0.status == .sent } }
        zeroCommands.optionsError = NSError(domain: "SDKTest", code: 206)
        zeroCommands.successTypesOverride = [NSNumber(value: INSCameraOptionsType.photoSubMode.rawValue)]
        waitUntil { zeroEvents.updates.last?.currentMode == nil }
        precondition(zeroPair.send(.capturePhoto).status == .skipped && zeroCommands.photos == 1,
            "A partial response cannot authorize Photo from a default Video value")
        zeroPair.disconnectManagedConnection()

        // X3 takes the per-device SDK path, including explicit start/stop. This
        // exercises our adapter, not the vendor Bluetooth stack or X3 firmware.
        let (x3, x3Events) = make("X3 ABC123", model: .insta360X3)
        x3.didConnect()
        let x3Manager = INSBluetoothManager.instances.last!
        let x3Commands = x3Manager.commands
        waitUntil { x3Events.connections.last == .connected }
        precondition(x3Manager.connectedID == x3.cameraID)
        let x3Start = x3.send(.startRecording)
        precondition(x3Start.status == .queued && x3Commands.starts == 1)
        x3Commands.status.state = .normalCapture
        waitUntil { x3Events.results.contains { $0.id == x3Start.id && $0.status == .sent } }
        waitUntil { x3Events.updates.last?.telemetry?.batteryPercent == 50 }
        func modeRequestCount() -> Int {
            x3Commands.optionRequests.filter {
                $0.contains(NSNumber(value: INSCameraOptionsType.photoSubMode.rawValue))
            }.count
        }
        let modeRequests = modeRequestCount()
        let steadyUpdates = x3Events.updates.count
        let statusRequests = x3Commands.statusRequests
        x3Commands.status.captureTime = 42
        spin(6.2) // Cross the five-second capture-status freshness boundary.
        precondition(x3Commands.statusRequests >= statusRequests + 4)
        precondition(modeRequestCount() == modeRequests,
            "Established recording must not repeatedly request mode")
        precondition(x3Events.updates.count == steadyUpdates,
            "Identical state and hidden elapsed time must not republish store updates")
        precondition(x3Events.updates.last?.recordingState == .recording
            && x3Events.connections.last == .connected,
            "Internal freshness must advance even when publication is suppressed")
        x3.setRecordingElapsedVisible(true)
        precondition(x3Events.updates.last?.telemetry?.recordingElapsedSeconds == 42)
        x3Commands.status.captureTime = 43
        waitUntil { x3Events.updates.last?.telemetry?.recordingElapsedSeconds == 43 }
        x3.setRecordingElapsedVisible(false)
        precondition(x3Events.updates.last?.telemetry?.recordingElapsedSeconds == nil)
        x3Commands.holdStatus = true
        waitUntil { x3Commands.heldStatus != nil }
        spin(5.6)
        precondition(x3Events.updates.last?.recordingState == .unknown)
        let x3Stop = x3.send(.stopRecording)
        precondition(x3Stop.status == .queued && x3Commands.stops == 1,
                     "Unknown capture state must still reach explicit SDK Stop")
        x3Commands.status.state = .notCapture
        let oldStatus = INSCameraCaptureStatus()
        oldStatus.state = .normalCapture
        x3Commands.holdStatus = false
        x3Commands.heldStatus?(nil, oldStatus)
        x3Commands.heldStatus = nil
        waitUntil { x3Events.results.contains { $0.id == x3Stop.id && $0.status == .sent } }
        precondition(modeRequestCount() > modeRequests,
            "Stop and subsequent Start must refresh mode")

        // A redundant Stop may change the store's progress while the camera
        // stays stopped. Completion must allow that same status to republish.
        let beforeRedundantStop = x3Events.updates.count
        let redundantStop = x3.send(.stopRecording)
        waitUntil { x3Events.results.contains { $0.id == redundantStop.id && $0.status == .sent } }
        precondition(x3Events.updates.count > beforeRedundantStop
            && x3Events.updates.last?.recordingState == .stopped)

        x3Commands.options.photoSubMode = 0
        x3Commands.options.videoSubMode = 100
        waitUntil { x3Events.updates.last?.currentMode == .photo }
        x3Commands.appliesModeChanges = false
        let x3Mode = x3.send(.setMode(.video))
        precondition(x3Mode.status == .queued && x3Commands.modeChanges == 1)
        spin(1.8)
        precondition(!x3Events.results.contains { $0.id == x3Mode.id }, "Mode acceptance alone cannot confirm Video")
        precondition(x3.send(.startRecording).status == .skipped,
            "An explicit mode change must finish before recording")
        precondition(x3Commands.starts == 1 && x3Commands.modeChanges == 1)
        x3Commands.options.photoSubMode = 100
        x3Commands.options.videoSubMode = 0
        waitUntil { x3Events.results.contains { $0.id == x3Mode.id && $0.status == .sent } }
        precondition(x3Events.updates.last?.currentMode == .video)
        let x3SecondStart = x3.send(.startRecording)
        precondition(x3SecondStart.status == .queued && x3Commands.starts == 2 && x3Commands.modeChanges == 1)
        x3Commands.status.state = .normalCapture
        waitUntil { x3Events.results.contains { $0.id == x3SecondStart.id && $0.status == .sent } }
        x3Commands.status.state = .notCapture
        x3Commands.options.photoSubMode = 0
        x3Commands.options.videoSubMode = 100
        waitUntil { x3Events.updates.last?.recordingState == .stopped
            && x3Events.updates.last?.currentMode == .photo }
        x3Commands.options.photoSubMode = 100
        x3Commands.options.videoSubMode = 10 // SDK Selfie video submode.
        waitUntil { x3Events.updates.last?.currentMode == .cameraVideo }
        let modesBeforeSelfie = x3Commands.modeChanges
        let selfieStart = x3.send(.startRecording)
        precondition(selfieStart.status == .queued)
        x3Commands.status.state = .selfie
        waitUntil { x3Events.results.contains { $0.id == selfieStart.id && $0.status == .sent } }
        precondition(x3Events.updates.last?.recordingState == .recording)
        let selfieStop = x3.send(.stopRecording)
        x3Commands.status.state = .notCapture
        waitUntil { x3Events.results.contains { $0.id == selfieStop.id && $0.status == .sent } }
        precondition(x3Commands.modeChanges == modesBeforeSelfie && x3Commands.options.videoSubMode == 10,
            "Start and Stop must preserve Selfie without requiring normal-capture status")
        x3.disconnectManagedConnection()
        let (optional, optionalEvents) = make("X3 metadata", model: .insta360X3)
        optional.didConnect()
        waitUntil { optionalEvents.connections.last == .connected }
        let optionalCommands = INSBluetoothManager.instances.last!.commands
        let batteryType = NSNumber(value: INSCameraOptionsType.batteryStatus.rawValue)
        optionalCommands.holdTelemetry = true
        waitUntil { optionalCommands.heldOptions.contains { $0.0.contains(batteryType) } }
        let statusBeforeDelay = optionalCommands.statusRequests
        spin(5.6)
        precondition(optionalCommands.statusRequests > statusBeforeDelay)
        precondition(optionalEvents.updates.last?.recordingState == .stopped,
            "Delayed optional metadata must not make capture status unknown")
        let metadataStart = optional.send(.startRecording)
        precondition(metadataStart.status == .queued)
        optionalCommands.status.state = .normalCapture
        waitUntil { optionalEvents.results.contains { $0.id == metadataStart.id && $0.status == .sent } }
        let metadataStop = optional.send(.stopRecording)
        optionalCommands.status.state = .notCapture
        waitUntil { optionalEvents.results.contains { $0.id == metadataStop.id && $0.status == .sent } }
        optionalCommands.options.batteryStatus?.batteryLevel = 17
        optionalCommands.releaseOptions()
        spin(0.1)
        precondition(optionalEvents.updates.last?.telemetry?.batteryPercent == nil,
            "Expired telemetry must not publish a late reading")
        precondition(optionalCommands.optionRequests.filter { $0.contains(batteryType) }.count == 1,
            "Only one optional request may be outstanding; retain the 30-second cadence")
        optional.disconnectManagedConnection()

        checkOneRModeConfirmation()
        checkOneRStandaloneSelection()
        checkOneRLocalShutter()
        checkOneRSecondClip()
        checkOneRIncompleteSelection()
        checkOneRSeparateModeReads()
        checkOneRStartDuringPoll()
        checkOneRPendingCaptureStatus()
        checkOneRShutterWhileSwitching()
        checkOneRShutterCancellation()
        checkOneRIdleReadRecovery()
        checkOneRStartAfterFailedRead(recover: true)
        checkOneRStartAfterFailedRead(recover: false)
        checkOneRDisplaySupersededByPhoto(submode: 0)
        checkOneRDisplaySupersededByPhoto(submode: 1) // HDR Photo
        checkOneRCameraModeChange()
        checkOneRFirstProbe(reversed: false)
        checkOneRFirstProbe(reversed: true)
        for fromPhoto in [false, true] {
            checkOneRRapidModeChanges(fromPhoto: fromPhoto, intermediateDisplay: true)
            checkOneRRapidModeChanges(fromPhoto: fromPhoto, intermediateDisplay: false)
        }
        checkOneRContradictoryVideoRead(fromPhoto: false)
        checkOneRContradictoryVideoRead(fromPhoto: true)
        checkOneRBothModesInactive()
        checkOneRPhotoAfterFailedRead()
        print("Insta360 SDK adapter regressions passed: initialization, per-camera routing, ONE R mode feedback, X3 capture, stale replies/delegates, capture supersession, status polling and cleanup (SDK double).")
    }
}
