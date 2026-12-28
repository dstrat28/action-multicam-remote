import Foundation

@main
enum Insta360SDKSessionRegression {
    static func main() {
        checkOneRFeedback()
        let first = Insta360SDKSession(cameraID: UUID(), cameraName: "X5")
        let second = Insta360SDKSession(cameraID: UUID(), cameraName: "X6")
        var results: [CameraCommandResult] = []
        first.onCompletion = { results.append($0) }

        precondition(first.send(.startRecording, at: 0).status == .skipped)
        first.observe(state: .stopped, mode: .photo, at: 0, queryCommandID: nil, queryToken: first.observationToken)
        precondition(first.send(.startRecording, at: 0).status == .skipped)
        precondition(first.send(.setMode(.timelapse), at: 0).status == .skipped)
        precondition(first.send(.toggleRecording, at: 0).status == .skipped)
        precondition(first.send(.addHighlight, at: 0).status == .skipped)

        let mode = first.send(.setMode(.video), at: 1)
        precondition(mode.status == .queued)
        precondition(!first.needsOneRModeProbe(state: .stopped, mode: nil))
        first.accepted(mode.id, error: nil, at: 1)
        precondition(first.needsOneRModeProbe(state: .stopped, mode: .photo))
        precondition(!first.needsOneRModeProbe(state: .stopped, mode: .video))
        precondition(results.isEmpty) // SDK acceptance does not confirm a mode change.
        first.observe(state: .stopped, mode: .video, at: 1, queryCommandID: nil, queryToken: first.observationToken)
        precondition(first.currentMode == .photo && results.isEmpty) // Pre-command reply ignored.
        first.observe(state: .stopped, mode: .video, at: 2, queryCommandID: mode.id, queryToken: first.observationToken)
        precondition(results.last?.id == mode.id && results.last?.status == .sent)

        let start = first.send(.startRecording, at: 3)
        precondition(start.status == .queued)
        precondition(!first.needsOneRModeProbe(state: .recording, mode: nil))
        precondition(first.send(.startRecording, at: 3).status == .skipped)
        first.observe(state: .recording, mode: .video, at: 3, queryCommandID: start.id, queryToken: first.observationToken)
        precondition(results.count == 1) // No confirmation until SDK accepts the command.
        first.accepted(start.id, error: nil, at: 3)
        precondition(first.needsOneRModeProbe(state: .recording, mode: nil))
        precondition(!first.needsOneRModeProbe(state: .stopped, mode: nil))
        precondition(!first.needsOneRModeProbe(state: .recording, mode: .cameraVideo))
        first.observe(state: .recording, mode: nil, at: 3.5, queryCommandID: start.id, queryToken: first.observationToken)
        precondition(first.pendingID == start.id, "An incomplete mode response cannot confirm video Start")
        first.observe(state: .recording, mode: .video, at: 2.5, queryCommandID: start.id, queryToken: first.observationToken)
        precondition(results.count == 1) // A reply observed before acceptance cannot confirm it.
        first.observe(state: .recording, mode: .video, at: 4, queryCommandID: start.id, queryToken: first.observationToken)
        precondition(results.last?.id == start.id && results.last?.status == .sent)
        precondition(second.recordingState == .unknown && second.pendingID == nil)
        precondition(first.send(.capturePhoto, at: 4).status == .skipped)
        precondition(first.send(.setMode(.photo), at: 4).status == .skipped)

        first.tick(at: 10)
        precondition(first.recordingState == .unknown && first.currentMode == nil)
        precondition(first.send(.startRecording, at: 10).status == .skipped)
        let stop = first.send(.stopRecording, at: 10)
        precondition(stop.status == .queued) // Explicit Stop remains safe with unknown status.
        precondition(first.send(.stopRecording, at: 10).status == .skipped)
        precondition(first.pendingID == stop.id, "A duplicate Stop must preserve the first request's confirmation")
        first.accepted(stop.id, error: nil, at: 10)
        precondition(!first.needsOneRModeProbe(state: .recording, mode: nil))
        first.observe(state: .unknown, mode: .video, at: 11, queryCommandID: stop.id, queryToken: first.observationToken)
        precondition(first.pendingID == stop.id)
        first.observe(state: .stopped, mode: .video, at: 12, queryCommandID: stop.id, queryToken: first.observationToken)
        precondition(results.last?.id == stop.id && results.last?.status == .sent)

        let pendingStart = first.send(.startRecording, at: 13)
        let supersedingStop = first.send(.stopRecording, at: 14)
        precondition(results.last?.id == pendingStart.id && results.last?.status == .failed)
        precondition(supersedingStop.status == .queued)
        first.accepted(pendingStart.id, error: nil, at: 14)
        first.observe(state: .stopped, mode: .video, at: 14, queryCommandID: pendingStart.id, queryToken: first.observationToken)
        precondition(first.pendingID == supersedingStop.id)
        first.accepted(supersedingStop.id, error: nil, at: 14)
        first.observe(state: .stopped, mode: .video, at: 15, queryCommandID: supersedingStop.id, queryToken: first.observationToken)
        precondition(results.last?.id == supersedingStop.id && results.last?.status == .sent)

        let pendingMode = first.send(.setMode(.video), at: 15.1)
        first.accepted(pendingMode.id, error: nil, at: 15.1)
        first.observe(state: .recording, mode: .video, at: 15.2, queryCommandID: pendingMode.id,
            queryToken: first.observationToken)
        let stopDuringMode = first.send(.stopRecording, at: 15.3)
        precondition(stopDuringMode.status == .queued && first.pendingID == stopDuringMode.id)
        precondition(results.last?.id == pendingMode.id && results.last?.status == .failed)
        first.accepted(pendingMode.id, error: nil, at: 15.4)
        precondition(first.pendingID == stopDuringMode.id, "A late mode callback cannot consume explicit Stop")
        first.accepted(stopDuringMode.id, error: nil, at: 15.4)
        first.observe(state: .stopped, mode: .video, at: 15.5, queryCommandID: stopDuringMode.id,
            queryToken: first.observationToken)
        precondition(results.last?.id == stopDuringMode.id && results.last?.status == .sent)

        let timeout = first.send(.startRecording, at: 16)
        first.accepted(timeout.id, error: nil, at: 16)
        first.tick(at: 41)
        precondition(results.last?.id == timeout.id && results.last?.status == .failed)
        let completedCount = results.count
        first.accepted(timeout.id, error: nil, at: 42)
        first.observe(state: .recording, mode: .video, at: 42, queryCommandID: timeout.id, queryToken: first.observationToken)
        precondition(first.recordingState == .unknown && results.count == completedCount)

        first.observe(state: .stopped, mode: .photo, at: 43, queryCommandID: nil, queryToken: first.observationToken)
        let photo = first.send(.capturePhoto, at: 43)
        first.accepted(photo.id, error: nil, at: 43)
        precondition(results.last?.status == .sent && first.recordingState == .stopped)
        let failedPhoto = first.send(.capturePhoto, at: 44)
        first.accepted(failedPhoto.id, error: NSError(domain: "Camera", code: 1), at: 44)
        precondition(results.last?.id == failedPhoto.id && results.last?.status == .failed)
        precondition(first.recordingState == .unknown && first.statusAt == nil,
                     "A capture error must not preserve a fresh stopped state that could authorize another capture")

        let disconnected = first.send(.stopRecording, at: 45)
        first.end()
        precondition(results.last?.id == disconnected.id && results.last?.status == .failed)
        first.accepted(disconnected.id, error: nil, at: 45)
        precondition(first.pendingID == nil && first.recordingState == .unknown)

        precondition(Insta360SDKSession.mode(photoSubMode: 0, videoSubMode: 100) == .photo)
        precondition(Insta360SDKSession.mode(photoSubMode: 100, videoSubMode: 0) == .video)
        // The vendor's example resolves Photo before consulting Video. These
        // are documented precedence cases, including the reported X3 (0, 0).
        for videoSubMode: UInt32 in [0, 7, 100, .max] {
            precondition(Insta360SDKSession.mode(photoSubMode: 0, videoSubMode: videoSubMode) == .photo,
                "Normal Photo takes precedence over the Video field")
        }
        precondition(Insta360SDKSession.mode(photoSubMode: 100, videoSubMode: 100) == nil)
        precondition(Insta360SDKSession.mode(photoSubMode: nil, videoSubMode: 0) == nil)
        precondition(Insta360SDKSession.mode(photoSubMode: 0, videoSubMode: nil) == nil)
        for submode: UInt32 in 1...15 {
            precondition(Insta360SDKSession.mode(photoSubMode: 100, videoSubMode: submode) == .cameraVideo)
        }
        for submode: UInt32 in [16, 99, 100, 101, .max] {
            precondition(Insta360SDKSession.mode(photoSubMode: 100, videoSubMode: submode) == nil,
                "An undefined video submode must remain unknown")
        }
        precondition(Insta360SDKSession.mode(photoSubMode: 1, videoSubMode: 100) == nil)
        precondition(Insta360SDKSession.mode(photoSubMode: 1, videoSubMode: 0) == nil,
            "An unsupported active Photo submode must not fall through to Video")

        let x3Photo = Insta360SDKSession(cameraID: UUID(), cameraName: "X3 Photo priority")
        var x3PhotoResults: [CameraCommandResult] = []
        x3Photo.onCompletion = { x3PhotoResults.append($0) }
        let reportedPhoto = Insta360SDKSession.mode(photoSubMode: 0, videoSubMode: 0)
        x3Photo.observe(state: .stopped, mode: reportedPhoto, at: 0,
            queryCommandID: nil, queryToken: x3Photo.observationToken)
        precondition(x3Photo.currentMode == .photo)
        precondition(x3Photo.send(.startRecording, at: 0).status == .skipped,
            "The X3 zero pair must never authorize video Start")
        let selectPhoto = x3Photo.send(.setMode(.photo), at: 0)
        precondition(selectPhoto.status == .queued)
        x3Photo.accepted(selectPhoto.id, error: nil, at: 0)
        precondition(x3PhotoResults.isEmpty, "SDK acceptance alone must not confirm Photo")
        x3Photo.observe(state: .stopped, mode: reportedPhoto, at: 1,
            queryCommandID: selectPhoto.id, queryToken: x3Photo.observationToken)
        precondition(x3PhotoResults.last?.id == selectPhoto.id && x3PhotoResults.last?.status == .sent)
        let selectVideo = x3Photo.send(.setMode(.video), at: 1)
        x3Photo.accepted(selectVideo.id, error: nil, at: 1)
        x3Photo.observe(state: .stopped, mode: reportedPhoto, at: 2,
            queryCommandID: selectVideo.id, queryToken: x3Photo.observationToken)
        precondition(x3Photo.pendingID == selectVideo.id,
            "A Photo-priority response cannot confirm Video")
        x3Photo.observe(state: .stopped, mode: .video, at: 3,
            queryCommandID: selectVideo.id, queryToken: x3Photo.observationToken)
        precondition(x3PhotoResults.last?.id == selectVideo.id && x3PhotoResults.last?.status == .sent)
        x3Photo.observe(state: .stopped, mode: reportedPhoto, at: 4,
            queryCommandID: nil, queryToken: x3Photo.observationToken)
        precondition(x3Photo.send(.capturePhoto, at: 10).status == .skipped,
            "Photo priority must not weaken the freshness gate")

        x3Photo.observe(state: .recording, mode: reportedPhoto, at: 11,
            queryCommandID: nil, queryToken: x3Photo.observationToken)
        precondition(x3Photo.recordingState == .recording && x3Photo.currentMode == nil,
            "Active video status must not be presented as a Photo capture when mode readback conflicts")
        let x3Stop = x3Photo.send(.stopRecording, at: 11)
        precondition(x3Stop.status == .queued)
        x3Photo.accepted(x3Stop.id, error: nil, at: 11)
        x3Photo.observe(state: .stopped, mode: reportedPhoto, at: 12,
            queryCommandID: x3Stop.id, queryToken: x3Photo.observationToken)
        precondition(x3PhotoResults.last?.id == x3Stop.id && x3PhotoResults.last?.status == .sent)
        precondition(x3Photo.currentMode == .photo,
            "Stopped readback must retain the vendor's Photo-first interpretation")

        let cameraVideo = Insta360SDKSession(cameraID: UUID(), cameraName: "Camera-selected video")
        var videoResults: [CameraCommandResult] = []
        cameraVideo.onCompletion = { videoResults.append($0) }
        cameraVideo.observe(state: .stopped, mode: .cameraVideo, at: 0,
            queryCommandID: nil, queryToken: cameraVideo.observationToken)
        precondition(cameraVideo.send(.setMode(.cameraVideo), at: 0).status == .skipped,
            "Camera Video is readback only, not an invented selectable vendor mode")
        let videoStart = cameraVideo.send(.startRecording, at: 0)
        precondition(videoStart.status == .queued)
        cameraVideo.accepted(videoStart.id, error: nil, at: 0)
        cameraVideo.observe(state: .recording, mode: .cameraVideo, at: 1,
            queryCommandID: videoStart.id, queryToken: cameraVideo.observationToken)
        precondition(videoResults.last?.id == videoStart.id && videoResults.last?.status == .sent)
        cameraVideo.observe(state: .stopped, mode: .cameraVideo, at: 2,
            queryCommandID: nil, queryToken: cameraVideo.observationToken)
        let normalVideo = cameraVideo.send(.setMode(.video), at: 2)
        cameraVideo.accepted(normalVideo.id, error: nil, at: 2)
        cameraVideo.observe(state: .stopped, mode: .cameraVideo, at: 3,
            queryCommandID: normalVideo.id, queryToken: cameraVideo.observationToken)
        precondition(cameraVideo.pendingID == normalVideo.id,
            "Explicit normal Video selection must not confirm from another video submode")
        cameraVideo.observe(state: .stopped, mode: .video, at: 4,
            queryCommandID: normalVideo.id, queryToken: cameraVideo.observationToken)
        precondition(videoResults.last?.id == normalVideo.id && videoResults.last?.status == .sent)
        precondition(Insta360SDKSession.recordingState(rawValue: 0) == .stopped)
        precondition(Insta360SDKSession.recordingState(rawValue: 1) == .recording)
        for state: UInt in [23, 24, 29, 30] {
            precondition(Insta360SDKSession.recordingState(rawValue: state) == .recording,
                "Documented active video state \(state) must confirm recording")
        }
        for state: UInt in [3, 4, 5, 6, 8, 10, 14, 15, 16, 19, 25, 27, 28, 31, 32] {
            precondition(Insta360SDKSession.recordingState(rawValue: state) == .unknown,
                "Photo, preparation, and unrecognized states must not confirm video recording")
        }
        precondition(Insta360SDKSession.recordingState(rawValue: 4) == .unknown)
        precondition(Insta360SDKSession.recordingState(rawValue: 999) == .unknown)
        let sdkModels: [CameraModel] = [.insta360X6, .insta360X5, .insta360X4Air, .insta360X4,
            .insta360X3, .insta360X2, .insta360OneX, .insta360OneR, .insta360OneRS, .insta360OneRS1Inch]
        for model in sdkModels {
            precondition(model.supportsInsta360SDK)
            precondition(model.brand == .insta360)
            precondition(!model.isOpenGoProCompatible && !model.supportsHighlight)
            var camera = DiscoveredCamera(id: UUID(), name: model.rawValue + " ABC123", brand: .insta360,
                model: model, rssi: -50, capabilities: [.record, .mode, .status], connectionState: .discovered,
                recordingState: .stopped, isPaired: true, isSelected: true, lastSeen: Date())
            precondition(camera.resolvedInsta360SDKSelection() == FeatureAvailability.insta360SDK,
                "Documented models must select the SDK automatically when this build includes it")
            precondition(camera.resolvedInsta360SDKSelection(sdkAvailable: true))
            precondition(!camera.resolvedInsta360SDKSelection(sdkAvailable: false))
            if model.requiresInsta360SDK && !FeatureAvailability.insta360SDK {
                precondition(!camera.isSupportedByApp)
                precondition(!camera.usesInsta360GPSRemote,
                    "SDK-only models must never prepare GPS Remote restoration in SDK-free builds")
            }
            for state: CameraConnectionState in [.connected, .connecting] {
                camera.connectionState = state
                for existingBackend in [false, true] {
                    camera.insta360UsesSDK = existingBackend
                    for available in [false, true] {
                        precondition(camera.resolvedInsta360SDKSelection(sdkAvailable: available) == existingBackend,
                            "Active links and in-flight handshakes must keep their backend")
                    }
                }
            }
            camera.insta360UsesSDK = true
            camera.connectionState = .disconnected
            precondition(camera.resolvedInsta360SDKSelection() == FeatureAvailability.insta360SDK)
            precondition(!camera.resolvedInsta360SDKSelection(sdkAvailable: false))
            camera.connectionState = .connected
            precondition(camera.behavior.kind == .insta360Direct)
            precondition(!camera.usesInsta360GPSRemote)
            precondition(camera.availableCaptureModes == [.video, .photo])
            precondition(camera.isSupportedByApp == (!model.requiresInsta360SDK || FeatureAvailability.insta360SDK))
            for mode: CaptureMode? in [.video, .cameraVideo, .photo, nil] {
                camera.currentMode = mode
                precondition(!camera.shouldSwitchToVideoBeforeRecording)
                let videoReady = mode == .video || mode == .cameraVideo
                precondition(camera.canStartRecordingInCurrentMode == videoReady)
                if camera.isSupportedByApp {
                    precondition(camera.isReadyForMulticamStart == videoReady)
                    precondition(camera.canSwitchCaptureMode, "Explicit mode selection must remain available")
                    precondition(camera.canSwitchToVideoMode == (mode != .video))
                }
            }
        }
        for model: CameraModel in [.insta360Ace, .insta360AcePro, .insta360AcePro2,
                                   .insta360Go3, .insta360Go3S, .insta360GoUltra,
                                   .goproHero13Black, .djiOsmoAction6, .djiOsmoNano, .unknown] {
            let camera = DiscoveredCamera(id: UUID(), name: model.rawValue + " ABC123", brand: model.brand,
                model: model, rssi: -50, capabilities: [.record, .status], connectionState: .discovered,
                recordingState: .unknown, isPaired: true, isSelected: false, lastSeen: Date())
            precondition(!model.supportsInsta360SDK)
            precondition(!camera.resolvedInsta360SDKSelection(sdkAvailable: true))
            if model.brand == .insta360 {
                precondition(camera.usesInsta360GPSRemote, "Ace and GO models must retain GPS Remote control")
            } else if model == .unknown {
                precondition(!camera.isSupportedByApp)
            }
        }

        for model: CameraModel in [.goproHero13Black, .djiOsmoAction6] {
            let camera = DiscoveredCamera(id: UUID(), name: model.rawValue, brand: model.brand,
                model: model, rssi: -50, capabilities: [.record, .mode, .status], connectionState: .connected,
                recordingState: .stopped, currentMode: .photo, isPaired: true, isSelected: true, lastSeen: Date())
            precondition(camera.shouldSwitchToVideoBeforeRecording && camera.isReadyForMulticamStart,
                "Preserve GoPro/DJI's existing automatic Video preparation")
        }

        let ordered = Insta360SDKSession(cameraID: UUID(), cameraName: "X3")
        let beforeCommand = ordered.observationToken
        let orderedStop = ordered.send(.stopRecording, at: 0)
        let beforeAcceptance = ordered.observationToken
        ordered.accepted(orderedStop.id, error: nil, at: 1)
        precondition(!ordered.observe(state: .stopped, mode: .video, at: 2,
            queryCommandID: orderedStop.id, queryToken: beforeAcceptance))
        ordered.tick(at: 26)
        precondition(!ordered.observe(state: .stopped, mode: .video, at: 27,
            queryCommandID: nil, queryToken: beforeCommand))
        precondition(ordered.recordingState == .unknown)

        var legacy = DiscoveredCamera(id: UUID(), name: "X5 ABC123", brand: .insta360,
            model: .insta360X5, rssi: -50, capabilities: [.record, .status], connectionState: .connected,
            recordingState: .recording, isPaired: true, isSelected: true, lastSeen: Date(),
            insta360UsesGPSRemoteFallback: true, insta360UsesSDK: false)
        precondition(!legacy.resolvedInsta360SDKSelection(sdkAvailable: true))
        legacy.connectionState = .disconnected
        legacy.insta360UsesSDK = legacy.resolvedInsta360SDKSelection(sdkAvailable: true)
        precondition(legacy.insta360UsesSDK == true && !legacy.usesInsta360GPSRemote,
            "A remembered legacy backend must not prevent automatic SDK selection on reconnect")
        legacy.connectionState = .failed("SDK capture or connection outcome is unknown")
        precondition(legacy.resolvedInsta360SDKSelection(sdkAvailable: true),
            "SDK failure must not trigger a GPS Remote fallback, even with a remembered X5 fallback")
        legacy.insta360UsesSDK = legacy.resolvedInsta360SDKSelection(sdkAvailable: false)
        precondition(legacy.usesInsta360GPSRemote && legacy.insta360UsesGPSRemoteFallback == true)

        let slowMode = Insta360SDKSession(cameraID: UUID(), cameraName: "X4")
        slowMode.observe(state: .stopped, mode: .video, at: 0, queryCommandID: nil, queryToken: slowMode.observationToken)
        slowMode.tick(at: 6) // A delayed mode callback preserves the capture observation's age.
        precondition(slowMode.send(.startRecording, at: 6).status == .skipped)
        print("Insta360 SDK session regressions passed (synthetic; no camera validation).")
    }

    private static func checkOneRFeedback() {
        var feedback = Insta360OneRModeFeedback()
        let name = "ONE R ABC123"
        let serial = Data([0xfe, 0xef, 0xfe, 7, 0, 6]) + Data("ABC123".utf8)
        let header = Data([0xfe, 0xef, 0xfe, 2, 0, 5, 0, 0x28, 0x17])
        let video = header + Data([1, 0x60])
        let videoDisplay = Data([0xfe, 0xef, 0xfe, 0x10, 0x81, 15, 0, 0x18, 0x5e, 0]) + Data("5.7K 2:1|30".utf8)
        let photoDisplay = Data([0xfe, 0xef, 0xfe, 0x10, 0x81, 18, 0, 8, 0x5e, 0]) + Data("18MP 6K2:1|OFF".utf8)
        precondition(feedback.modeForZeroPair(at: 0) == nil)
        var selected = feedback
        precondition(selected.resolveSeparateMode(photoSubMode: 0, videoSubMode: 0, selection: .video) == nil)
        precondition(selected.modeForZeroPair(at: 0) == .video)
        selected.receive(header + Data([1, 0x70]), cameraName: name, at: 1)
        precondition(selected.modeForZeroPair(at: 1) == nil, "A selector must revoke an app-only choice")
        precondition(selected.resolveSeparateMode(photoSubMode: 0, videoSubMode: 0, selection: .video) == nil)
        precondition(selected.modeForZeroPair(at: 1) == nil, "A selector requires fresh camera confirmation")
        var standalone = feedback
        precondition(standalone.resolveSeparateMode(photoSubMode: 0, videoSubMode: 100) == .photo)
        precondition(standalone.modeForZeroPair(at: 0) == nil)
        var inactive = standalone
        precondition(inactive.resolveSeparateMode(photoSubMode: 100, videoSubMode: 100) == nil)
        precondition(inactive.modeForZeroPair(at: 0) == nil, "Both inactive rules out standalone Photo")
        var advanced = standalone
        advanced.discardEvidenceIncompatible(with: .cameraVideo)
        precondition(advanced.modeForZeroPair(at: 0) == nil, "Advanced Video rules out standalone Photo")
        precondition(standalone.resolveSeparateMode(photoSubMode: 1, videoSubMode: 100) == nil)
        precondition(standalone.modeForZeroPair(at: 0) == nil, "HDR Photo cannot authorize the normal Photo shutter")
        precondition(feedback.resolveSeparateMode(photoSubMode: 100, videoSubMode: 1) == .cameraVideo)
        precondition(feedback.modeForZeroPair(at: 0) == nil)
        feedback.receive(video, cameraName: name, at: 0)
        feedback.receive(videoDisplay, cameraName: name, at: 0.1)
        precondition(feedback.modeForZeroPair(at: 0) == nil)
        feedback.receive(serial, cameraName: name, at: 1)
        precondition(feedback.modeForZeroPair(at: 1) == .video)
        var switched = feedback
        precondition(switched.resolveSeparateMode(photoSubMode: 0, videoSubMode: 100) == .photo)
        precondition(switched.modeForZeroPair(at: 2) == nil)
        precondition(feedback.modeForZeroPair(at: 5.01) == nil)
        feedback.receive(header + Data([1, 0x70]), cameraName: name, at: 6)
        feedback.receive(videoDisplay, cameraName: name, at: 6)
        precondition(feedback.modeForZeroPair(at: 6) == nil)
        feedback.receive(photoDisplay, cameraName: name, at: 6)
        precondition(feedback.modeForZeroPair(at: 6) == .photo)
        feedback.discardEvidenceIncompatible(with: .photo)
        precondition(feedback.resolveSeparateMode(photoSubMode: 0, videoSubMode: 0) == nil)
        precondition(feedback.modeForZeroPair(at: 6) == .photo, "A zero pair can still use matching display evidence")
        for (photo, video): (UInt32, UInt32) in [(100, 100), (1, 0), (0, 7)] {
            var conflict = feedback
            precondition(conflict.resolveSeparateMode(photoSubMode: photo, videoSubMode: video) == nil)
            precondition(conflict.modeForZeroPair(at: 6) == nil, "Conflicting fields must retire older display evidence")
        }
        feedback.receive(header + Data([3, 0x60]), cameraName: name, at: 7)
        precondition(feedback.modeForZeroPair(at: 7) == nil)
        feedback.receive(video, cameraName: name, at: 8)
        feedback.receive(videoDisplay, cameraName: name, at: 8)
        feedback.receive(serial, cameraName: "ONE R DEF456", at: 9)
        precondition(feedback.modeForZeroPair(at: 9) == nil)
        feedback.receive(serial, cameraName: name, at: 10)
        feedback.receive(video.dropLast(), cameraName: name, at: 10)
        feedback.receive(Data([0xfe, 0xef, 0xfe, 2, 0x81, 5, 0, 0, 0x48, 0xa, 0x60]), cameraName: name, at: 10)
        precondition(feedback.modeForZeroPair(at: 10) == nil)
    }
}
