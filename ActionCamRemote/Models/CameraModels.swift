import Foundation

enum FeatureAvailability {
    static let djiPhoneGPS = true
    #if INSTA360_SDK && !targetEnvironment(simulator)
    static let insta360SDK = true
    #else
    static let insta360SDK = false
    #endif
}

enum CameraBrand: String, CaseIterable, Identifiable, Codable {
    case gopro = "GoPro"
    case dji = "DJI"
    case insta360 = "Insta360"
    case unknown = "Unknown"

    var id: String { rawValue }
}

enum CameraModel: String, Identifiable, Codable {
    case goproLitHero = "LIT HERO"
    case goproMax2 = "MAX 2"
    case goproHero13Black = "HERO13 Black"
    case goproHero = "HERO"
    case goproHero12Black = "HERO12 Black"
    case goproHero11BlackMini = "HERO11 Black Mini"
    case goproHero11Black = "HERO11 Black"
    case goproHero10Black = "HERO10 Black"
    case goproHero9Black = "HERO9 Black"
    case goproMax = "MAX"
    case goproHero8Black = "HERO8 Black"
    case djiOsmoAction5Pro = "Osmo Action 5 Pro"
    case djiOsmoAction6 = "Osmo Action 6"
    case djiOsmoNano = "Osmo Nano"
    case djiOsmo360 = "Osmo 360"
    case djiOsmoAction4 = "Osmo Action 4"
    case djiOsmoAction3 = "Osmo Action 3"
    case djiAction2 = "DJI Action 2"
    case djiOsmoAction = "Osmo Action"
    case djiOsmoPocket3 = "Osmo Pocket 3"
    case djiRSDKCamera = "DJI Osmo Camera"
    case insta360AcePro2 = "Ace Pro 2"
    case insta360AcePro = "Ace Pro"
    case insta360Ace = "Ace"
    case insta360X6 = "X6"
    case insta360X5 = "X5"
    case insta360X4Air = "X4 Air"
    case insta360X4 = "X4"
    case insta360X3 = "X3"
    case insta360X2 = "X2"
    case insta360OneX = "ONE X"
    case insta360OneR = "ONE R"
    case insta360OneRS1Inch = "ONE RS 1-Inch"
    case insta360OneRS = "ONE RS"
    case insta360GoUltra = "GO Ultra"
    case insta360Go3S = "GO 3S"
    case insta360Go3 = "GO 3"
    case unknown = "Unknown Camera"

    var id: String { rawValue }

    var supportsInsta360SDK: Bool {
        switch self {
        case .insta360X6, .insta360X5, .insta360X4Air, .insta360X4, .insta360X3,
             .insta360X2, .insta360OneX, .insta360OneR, .insta360OneRS, .insta360OneRS1Inch:
            true
        default:
            false
        }
    }

    var requiresInsta360SDK: Bool {
        switch self {
        case .insta360X2, .insta360OneX, .insta360OneR, .insta360OneRS1Inch:
            true
        default:
            false
        }
    }

    var brand: CameraBrand {
        return switch self {
        case .goproLitHero,
             .goproMax2,
             .goproHero13Black,
             .goproHero,
             .goproHero12Black,
             .goproHero11BlackMini,
             .goproHero11Black,
             .goproHero10Black,
             .goproHero9Black,
             .goproMax,
             .goproHero8Black:
            .gopro
        case .djiOsmoAction5Pro,
             .djiOsmoAction6,
             .djiOsmoNano,
             .djiOsmo360,
             .djiOsmoAction4,
             .djiOsmoAction3,
             .djiAction2,
             .djiOsmoAction,
             .djiOsmoPocket3,
             .djiRSDKCamera:
            .dji
        case .insta360AcePro2,
             .insta360AcePro,
             .insta360Ace,
             .insta360X6,
             .insta360X5,
             .insta360X4Air,
             .insta360X4,
             .insta360X3,
             .insta360X2,
             .insta360OneX,
             .insta360OneR,
             .insta360OneRS1Inch,
             .insta360OneRS,
             .insta360GoUltra,
             .insta360Go3S,
             .insta360Go3:
            .insta360
        case .unknown:
            .unknown
        }
    }
}

struct DJICameraNameClassifier {
    static func isCredibleCameraName(_ name: String) -> Bool {
        let signature = Signature(name)
        return signature.hasDJIBrand || model(for: name) != .unknown
    }

    static func model(for name: String) -> CameraModel {
        let signature = Signature(name)

        if signature.matches(["action5pro", "action5", "oa5"]) {
            return .djiOsmoAction5Pro
        }
        if signature.matches(["action6", "oa6"]) {
            return .djiOsmoAction6
        }
        if signature.words.contains("nano")
            || signature.normalized.contains("osmonano")
            || (signature.hasDJIBrand && signature.normalized.contains("nano")) {
            return .djiOsmoNano
        }
        if signature.matches(["osmo360", "dji360"]) {
            return .djiOsmo360
        }
        if signature.matches(["action4", "oa4"]) {
            return .djiOsmoAction4
        }
        if signature.matches(["action3", "oa3"]) {
            return .djiOsmoAction3
        }
        if signature.matches(["action2", "oa2"]) {
            return .djiAction2
        }
        if signature.matches(["pocket3", "op3"]) {
            return .djiOsmoPocket3
        }
        if signature.normalized == "action"
            || signature.normalized == "osmoaction"
            || signature.normalized == "djiosmoaction"
            || signature.normalized == "oa1" {
            return .djiOsmoAction
        }

        return .unknown
    }

    private struct Signature {
        var normalized: String
        var words: Set<String>

        init(_ name: String) {
            let lowercasedName = name.lowercased()
            normalized = lowercasedName.filter { $0.isLetter || $0.isNumber }
            words = Set(
                lowercasedName
                    .split { !$0.isLetter && !$0.isNumber }
                    .map(String.init)
            )
        }

        var hasDJIBrand: Bool {
            words.contains("dji") || normalized.hasPrefix("dji")
        }

        var hasCameraBrand: Bool {
            hasDJIBrand
                || words.contains("osmo")
                || normalized.hasPrefix("osmoaction")
                || normalized.hasPrefix("osmonano")
                || normalized.hasPrefix("osmo360")
                || normalized.hasPrefix("osmopocket")
        }

        func matches(_ aliases: [String]) -> Bool {
            if hasCameraBrand, aliases.contains(where: normalized.contains) {
                return true
            }
            return aliases.contains(where: normalized.hasPrefix)
        }
    }
}

struct DJICameraAdvertisementClassifier {
    static func isRSDKCamera(_ manufacturerData: Data?) -> Bool {
        guard let manufacturerData, manufacturerData.count >= 5 else { return false }
        // DJI's R SDK BLE sample uses this manufacturer-data signature instead of the local name.
        return manufacturerData[manufacturerData.startIndex] == 0xAA
            && manufacturerData[manufacturerData.index(manufacturerData.startIndex, offsetBy: 1)] == 0x08
            && manufacturerData[manufacturerData.index(manufacturerData.startIndex, offsetBy: 4)] == 0xFA
    }

    static func isNanoCamera(_ manufacturerData: Data?) -> Bool {
        guard let manufacturerData, manufacturerData.count >= 3 else { return false }
        return manufacturerData[manufacturerData.startIndex] == 0xAA
            && manufacturerData[manufacturerData.index(manufacturerData.startIndex, offsetBy: 1)] == 0x08
            && manufacturerData[manufacturerData.index(manufacturerData.startIndex, offsetBy: 2)] == 0x19
    }

    static func discoveryModel(name: String, manufacturerData: Data?) -> CameraModel? {
        let nameModel = DJICameraNameClassifier.model(for: name)
        if nameModel != .unknown {
            return nameModel
        }
        if isNanoCamera(manufacturerData) {
            return .djiOsmoNano
        }
        if isRSDKCamera(manufacturerData) {
            return .djiRSDKCamera
        }
        return DJICameraNameClassifier.isCredibleCameraName(name) ? .unknown : nil
    }

    static func model(forEncodedRSDKDeviceID deviceID: UInt32) -> CameraModel? {
        let highWord = UInt16(truncatingIfNeeded: deviceID >> 16)
        let lowWord = UInt16(truncatingIfNeeded: deviceID)
        let modelID = highWord == 0 ? lowWord : highWord

        return switch modelID {
        case 0xFF33:
            .djiOsmoAction4
        case 0xFF44:
            .djiOsmoAction5Pro
        case 0xFF55:
            .djiOsmoAction6
        case 0xFF66:
            .djiOsmo360
        default:
            nil
        }
    }
}

struct GoProAdvertisementClassifier {
    static func isCameraManufacturerData(_ manufacturerData: Data?) -> Bool {
        guard let manufacturerData, manufacturerData.count >= 2 else { return false }

        let firstByte = UInt16(manufacturerData[manufacturerData.startIndex])
        let secondByte = UInt16(manufacturerData[manufacturerData.index(manufacturerData.startIndex, offsetBy: 1)])
        let littleEndianCompanyID = firstByte | (secondByte << 8)
        let bigEndianCompanyID = (firstByte << 8) | secondByte
        return littleEndianCompanyID == 0xF202 || bigEndianCompanyID == 0xF202
    }

    static func isCredibleCamera(
        name: String,
        advertisesControlService: Bool,
        manufacturerData: Data?
    ) -> Bool {
        isCameraManufacturerData(manufacturerData)
            || advertisesControlService
            || name.lowercased().contains("gopro")
    }
}

extension CameraModel {
    var supportsExperimentalDJIActionWake: Bool {
        self == .djiOsmoAction4 || self == .djiOsmoAction5Pro || self == .djiOsmoAction6
    }

    var isOpenGoProCompatible: Bool {
        switch self {
        case .goproLitHero,
             .goproMax2,
             .goproHero13Black,
             .goproHero12Black,
             .goproHero11BlackMini,
             .goproHero11Black,
             .goproHero10Black,
             .goproHero9Black:
            true
        case .goproHero,
             .goproMax,
             .goproHero8Black,
             .djiOsmoAction5Pro,
             .djiOsmoAction6,
             .djiOsmoNano,
             .djiOsmo360,
             .djiOsmoAction4,
             .djiOsmoAction3,
             .djiAction2,
             .djiOsmoAction,
             .djiOsmoPocket3,
             .djiRSDKCamera,
             .insta360AcePro2,
             .insta360AcePro,
             .insta360Ace,
             .insta360X6,
             .insta360X5,
             .insta360X4Air,
             .insta360X4,
             .insta360X3,
             .insta360X2,
             .insta360OneX,
             .insta360OneR,
             .insta360OneRS1Inch,
             .insta360OneRS,
             .insta360GoUltra,
             .insta360Go3S,
             .insta360Go3,
             .unknown:
            false
        }
    }

    var supportsHighlight: Bool {
        if isOpenGoProCompatible {
            return true
        }

        return switch self {
        case .djiOsmoAction4, .djiOsmoAction5Pro, .djiOsmoAction6:
            true
        case .goproLitHero,
             .goproMax2,
             .goproHero13Black,
             .goproHero,
             .goproHero12Black,
             .goproHero11BlackMini,
             .goproHero11Black,
             .goproHero10Black,
             .goproHero9Black,
             .goproMax,
             .goproHero8Black,
             .djiOsmo360,
             .djiOsmoNano,
             .djiOsmoAction3,
             .djiAction2,
             .djiOsmoAction,
             .djiOsmoPocket3,
             .djiRSDKCamera,
             .insta360AcePro2,
             .insta360AcePro,
             .insta360Ace,
             .insta360X6,
             .insta360X5,
             .insta360X4Air,
             .insta360X4,
             .insta360X3,
             .insta360X2,
             .insta360OneX,
             .insta360OneR,
             .insta360OneRS1Inch,
             .insta360OneRS,
             .insta360GoUltra,
             .insta360Go3S,
             .insta360Go3,
             .unknown:
            false
        }
    }
}

enum CameraCapability: String, CaseIterable, Identifiable, Codable {
    case record = "Record"
    case mode = "Mode"
    case settings = "Settings"
    case status = "Status"
    case keepAlive = "Keep Alive"
    case experimental = "Experimental"

    var id: String { rawValue }
}

enum CameraConnectionState: Equatable, Codable {
    case discovered
    case connecting
    case connected
    case disconnected
    case reconnecting
    case unsupported(String)
    case failed(String)

    /// A scanner link opening does not establish command readiness. Only a
    /// client that has completed protocol setup can promote Connecting.
    func applyingLinkUpdate(_ state: CameraConnectionState) -> CameraConnectionState {
        if state == .connected, self != .connected { return .connecting }
        return state
    }

    var label: String {
        switch self {
        case .discovered:
            "Available"
        case .connecting:
            "Connecting…"
        case .connected:
            "Connected"
        case .disconnected:
            "Not Connected"
        case .reconnecting:
            "Reconnecting"
        case .unsupported:
            "Unsupported"
        case .failed:
            "Not Connected"
        }
    }

    var detail: String? {
        switch self {
        case let .unsupported(message), let .failed(message):
            message
        case .discovered, .connecting, .connected, .disconnected, .reconnecting:
            nil
        }
    }
}

enum CameraRecordingState: String, Identifiable, Codable {
    case unavailable = "Control Pending"
    case unknown = "Unknown"
    case ready = "Ready"
    case starting = "Starting"
    case stopped = "Stopped"
    case recording = "Recording"

    var id: String { rawValue }
}

enum CameraPowerState: Equatable {
    case awake
    case sleeping
}

struct CameraTelemetry: Equatable, Codable {
    var batteryPercent: Int? = nil
    var batteryBars: Int? = nil
    var isExternalPowerConnected: Bool? = nil
    var cameraStatus: String? = nil
    var modeName: String? = nil
    var modeParameters: String? = nil
    var recordingElapsedSeconds: UInt32? = nil
    var storageState: String? = nil
    var remainingVideoSeconds: UInt32? = nil
    var remainingPhotos: UInt32? = nil
    var sdCardCapacityMB: UInt32? = nil
    var storageFreeMB: UInt32? = nil
    var storageTotalMB: UInt32? = nil
    var storageVolumes: [CameraStorageVolume]? = nil
    var videoResolution: String? = nil
    var frameRate: String? = nil
    var framing: String? = nil
    var fieldOfViewType: UInt8? = nil
    var lens: String? = nil
    var hypersmooth: String? = nil
    var photoAspectRatio: String? = nil
    var photoBurstCount: Int? = nil
    var countdownRemainingSeconds: UInt16? = nil
    var timelapseIntervalTenths: UInt16? = nil
    var timelapseDurationSeconds: UInt16? = nil
    var photoCountdownMilliseconds: UInt32? = nil
    var loopRecordingSeconds: UInt16? = nil
    var temperatureStatus: String? = nil
    var userMode: String? = nil
    var captureSettingsUpdatedAt: Date? = nil
    var lastUpdated: Date? = nil

    var isEmpty: Bool {
        batteryPercent == nil
            && batteryBars == nil
            && isExternalPowerConnected == nil
            && cameraStatus == nil
            && modeName == nil
            && modeParameters == nil
            && recordingElapsedSeconds == nil
            && storageState == nil
            && remainingVideoSeconds == nil
            && remainingPhotos == nil
            && sdCardCapacityMB == nil
            && storageFreeMB == nil
            && storageTotalMB == nil
            && storageVolumes == nil
            && videoResolution == nil
            && frameRate == nil
            && framing == nil
            && fieldOfViewType == nil
            && lens == nil
            && hypersmooth == nil
            && photoAspectRatio == nil
            && photoBurstCount == nil
            && countdownRemainingSeconds == nil
            && timelapseIntervalTenths == nil
            && timelapseDurationSeconds == nil
            && photoCountdownMilliseconds == nil
            && loopRecordingSeconds == nil
            && temperatureStatus == nil
            && userMode == nil
    }

    var primarySummaryItems: [String] {
        var items: [String] = []

        if let batteryPercent {
            items.append("Battery \(batteryPercent)%")
        } else if let batteryBars {
            items.append("Battery \(batteryBars)/4")
        }

        if let remainingVideoSeconds {
            items.append("\(Self.durationLabel(seconds: remainingVideoSeconds)) left")
        }

        return items
    }

    var detailSummaryItems: [String] {
        var items: [String] = []

        if let remainingPhotos, remainingPhotos > 0 {
            items.append("\(remainingPhotos) photos left")
        }

        if let storageSummary {
            items.append(storageSummary)
        }

        if let videoSettingSummary {
            items.append(videoSettingSummary)
        }

        if let lens {
            items.append(lens)
        }

        if let hypersmooth {
            items.append("HS \(hypersmooth)")
        }

        return items
    }

    var summaryItems: [String] {
        primarySummaryItems + detailSummaryItems
    }

    var primarySummaryLine: String? {
        let items = primarySummaryItems
        return items.isEmpty ? nil : items.joined(separator: " · ")
    }

    var detailSummaryLine: String? {
        let items = detailSummaryItems
        return items.isEmpty ? nil : items.joined(separator: " · ")
    }

    var summaryLine: String? {
        let items = summaryItems
        return items.isEmpty ? nil : items.joined(separator: " · ")
    }

    mutating func merge(_ update: CameraTelemetry) {
        if let batteryPercent = update.batteryPercent { self.batteryPercent = batteryPercent }
        if let batteryBars = update.batteryBars { self.batteryBars = batteryBars }
        if let isExternalPowerConnected = update.isExternalPowerConnected {
            self.isExternalPowerConnected = isExternalPowerConnected
        }
        if let cameraStatus = update.cameraStatus { self.cameraStatus = cameraStatus }
        if let modeName = update.modeName { self.modeName = modeName }
        if let modeParameters = update.modeParameters { self.modeParameters = modeParameters }
        if let recordingElapsedSeconds = update.recordingElapsedSeconds {
            self.recordingElapsedSeconds = recordingElapsedSeconds
        }
        if let volumes = update.storageVolumes {
            // A volume response is a complete storage snapshot, including clears.
            storageVolumes = volumes
            storageState = update.storageState
            storageFreeMB = update.storageFreeMB
            storageTotalMB = update.storageTotalMB
        } else if let storageState = update.storageState {
            self.storageState = storageState
        }
        if let remainingVideoSeconds = update.remainingVideoSeconds { self.remainingVideoSeconds = remainingVideoSeconds }
        if let remainingPhotos = update.remainingPhotos { self.remainingPhotos = remainingPhotos }
        if let sdCardCapacityMB = update.sdCardCapacityMB { self.sdCardCapacityMB = sdCardCapacityMB }
        if let storageFreeMB = update.storageFreeMB { self.storageFreeMB = storageFreeMB }
        if let storageTotalMB = update.storageTotalMB { self.storageTotalMB = storageTotalMB }
        if let videoResolution = update.videoResolution { self.videoResolution = videoResolution }
        if let frameRate = update.frameRate { self.frameRate = frameRate }
        if let framing = update.framing { self.framing = framing }
        if let fieldOfViewType = update.fieldOfViewType { self.fieldOfViewType = fieldOfViewType }
        if let lens = update.lens { self.lens = lens }
        if let hypersmooth = update.hypersmooth { self.hypersmooth = hypersmooth }
        if let photoAspectRatio = update.photoAspectRatio { self.photoAspectRatio = photoAspectRatio }
        if let photoBurstCount = update.photoBurstCount { self.photoBurstCount = photoBurstCount }
        if let countdownRemainingSeconds = update.countdownRemainingSeconds {
            self.countdownRemainingSeconds = countdownRemainingSeconds
        }
        if let timelapseIntervalTenths = update.timelapseIntervalTenths {
            self.timelapseIntervalTenths = timelapseIntervalTenths
        }
        if let timelapseDurationSeconds = update.timelapseDurationSeconds {
            self.timelapseDurationSeconds = timelapseDurationSeconds
        }
        if let photoCountdownMilliseconds = update.photoCountdownMilliseconds {
            self.photoCountdownMilliseconds = photoCountdownMilliseconds
        }
        if let loopRecordingSeconds = update.loopRecordingSeconds {
            self.loopRecordingSeconds = loopRecordingSeconds
        }
        if let temperatureStatus = update.temperatureStatus { self.temperatureStatus = temperatureStatus }
        if let userMode = update.userMode { self.userMode = userMode }
        if let captureSettingsUpdatedAt = update.captureSettingsUpdatedAt {
            self.captureSettingsUpdatedAt = captureSettingsUpdatedAt
        }
        if !update.isEmpty { self.lastUpdated = update.lastUpdated ?? Date() }
    }

    mutating func clearCaptureSettings() {
        modeParameters = nil
        videoResolution = nil
        frameRate = nil
        framing = nil
        fieldOfViewType = nil
        lens = nil
        hypersmooth = nil
        photoAspectRatio = nil
        photoBurstCount = nil
        countdownRemainingSeconds = nil
        timelapseIntervalTenths = nil
        timelapseDurationSeconds = nil
        photoCountdownMilliseconds = nil
        loopRecordingSeconds = nil
        captureSettingsUpdatedAt = nil
    }

    mutating func mergeReplacingCaptureSettings(_ update: CameraTelemetry) {
        clearCaptureSettings()
        merge(update)
    }

    mutating func mergeDJIRSDKStatus(_ update: CameraTelemetry) {
        if let batteryPercent = update.batteryPercent { self.batteryPercent = batteryPercent }
        cameraStatus = update.cameraStatus
        recordingElapsedSeconds = update.recordingElapsedSeconds
        storageFreeMB = update.storageFreeMB
        remainingVideoSeconds = update.remainingVideoSeconds
        remainingPhotos = update.remainingPhotos
        videoResolution = update.videoResolution
        frameRate = update.frameRate
        fieldOfViewType = update.fieldOfViewType
        hypersmooth = update.hypersmooth
        photoAspectRatio = update.photoAspectRatio
        photoBurstCount = update.photoBurstCount
        countdownRemainingSeconds = update.countdownRemainingSeconds
        timelapseIntervalTenths = update.timelapseIntervalTenths
        timelapseDurationSeconds = update.timelapseDurationSeconds
        photoCountdownMilliseconds = update.photoCountdownMilliseconds
        loopRecordingSeconds = update.loopRecordingSeconds
        temperatureStatus = update.temperatureStatus
        userMode = update.userMode
        captureSettingsUpdatedAt = update.captureSettingsUpdatedAt
        if !update.isEmpty { lastUpdated = update.lastUpdated ?? Date() }
    }

    private var storageSummary: String? {
        if let volumes = storageVolumes, !volumes.isEmpty {
            return volumes.map { "\($0.location.label): \($0.valueDescription)" }.joined(separator: " · ")
        }
        if let storageFreeMB {
            return "\(Self.storageLabel(mb: storageFreeMB)) free"
        }

        if let sdCardCapacityMB, sdCardCapacityMB > 0 {
            return "SD \(Self.storageLabel(mb: sdCardCapacityMB))"
        }

        return storageState
    }

    private var videoSettingSummary: String? {
        let displayFraming = framingAlreadyIncludedInResolution ? nil : framing

        switch (videoResolution, frameRate, displayFraming) {
        case let (resolution?, frameRate?, framing?):
            return "\(resolution) \(frameRate) \(framing)"
        case let (resolution?, frameRate?, nil):
            return "\(resolution) \(frameRate)"
        case let (resolution?, nil, framing?):
            return "\(resolution) \(framing)"
        case let (nil, frameRate?, framing?):
            return "\(frameRate) \(framing)"
        case let (resolution?, nil, nil):
            return resolution
        case let (nil, frameRate?, nil):
            return frameRate
        case let (nil, nil, framing?):
            return framing
        case (nil, nil, nil):
            return nil
        }
    }

    private var framingAlreadyIncludedInResolution: Bool {
        guard let videoResolution, let framing else { return false }
        return videoResolution.contains(framing)
    }

    private static func durationLabel(seconds: UInt32) -> String {
        let totalMinutes = Int(seconds) / 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60

        if hours > 0, minutes > 0 {
            return "\(hours)h \(minutes)m"
        }

        if hours > 0 {
            return "\(hours)h"
        }

        return "\(max(1, minutes))m"
    }

    private static func storageLabel(mb: UInt32) -> String {
        CameraStorageVolume.capacityText(mb: mb)
    }
}

enum CameraBehaviorKind: Equatable {
    case goProOpen
    case insta360Remote
    case insta360Direct
    case djiOsmoAction4
    case djiOsmoAction5Pro
    case djiOsmoAction6
    case djiOsmo360
    case djiOsmoNano
    case djiOsmoPocket3
    case djiRSDKCamera
    case genericDJI
    case unknown
}

struct CameraBehaviorProfile: Equatable {
    var kind: CameraBehaviorKind
    var assumesRecordingAfterUnconfirmedDJIStart: Bool
    var preservesActiveDJIRecordingAcrossReconnect: Bool
    var trustsDJICompactRecordingStatus: Bool
    var trustsDJIFullRecordingStatus: Bool
    var trustsDJIRecordingTimerStatus: Bool
    var trustsDJIRecordingHints: Bool
    var trustsDJIStoppedStatusToClearActiveRecording: Bool

    static func resolve(
        brand: CameraBrand,
        model: CameraModel,
        name: String
    ) -> CameraBehaviorProfile {
        let normalizedName = name.lowercased().filter { $0.isLetter || $0.isNumber }
        let inferredDJIModel = DJICameraNameClassifier.model(for: name)

        if model.isOpenGoProCompatible
            || normalizedName.contains("hero13")
            || normalizedName.contains("hero12")
            || normalizedName.contains("hero11")
            || normalizedName.contains("hero10")
            || normalizedName.contains("hero9")
            || normalizedName.contains("13black")
            || normalizedName.contains("12black")
            || normalizedName.contains("11black")
            || normalizedName.contains("10black")
            || normalizedName.contains("9black")
            || normalizedName.contains("max2")
            || normalizedName.contains("lithero")
            || normalizedName.contains("h2503")
            || normalizedName.contains("h2402")
            || normalizedName.contains("h2401")
            || normalizedName.contains("h2301")
            || normalizedName.contains("h2203")
            || normalizedName.contains("h2201")
            || normalizedName.contains("h2101")
            || normalizedName.contains("hd901") {
            return CameraBehaviorProfile(
                kind: .goProOpen,
                assumesRecordingAfterUnconfirmedDJIStart: false,
                preservesActiveDJIRecordingAcrossReconnect: false,
                trustsDJICompactRecordingStatus: false,
                trustsDJIFullRecordingStatus: false,
                trustsDJIRecordingTimerStatus: false,
                trustsDJIRecordingHints: false,
                trustsDJIStoppedStatusToClearActiveRecording: false
            )
        }

        if brand == .insta360 || model.brand == .insta360 {
            return CameraBehaviorProfile(
                kind: model == .insta360X6 || model == .insta360X5 ? .insta360Direct : .insta360Remote,
                assumesRecordingAfterUnconfirmedDJIStart: false,
                preservesActiveDJIRecordingAcrossReconnect: false,
                trustsDJICompactRecordingStatus: false,
                trustsDJIFullRecordingStatus: false,
                trustsDJIRecordingTimerStatus: false,
                trustsDJIRecordingHints: false,
                trustsDJIStoppedStatusToClearActiveRecording: false
            )
        }

        if model == .djiOsmoAction5Pro || inferredDJIModel == .djiOsmoAction5Pro {
            return CameraBehaviorProfile(
                kind: .djiOsmoAction5Pro,
                assumesRecordingAfterUnconfirmedDJIStart: false,
                preservesActiveDJIRecordingAcrossReconnect: false,
                trustsDJICompactRecordingStatus: false,
                trustsDJIFullRecordingStatus: true,
                trustsDJIRecordingTimerStatus: false,
                trustsDJIRecordingHints: false,
                trustsDJIStoppedStatusToClearActiveRecording: true
            )
        }

        if model == .djiOsmoAction4 || inferredDJIModel == .djiOsmoAction4 {
            return CameraBehaviorProfile(
                kind: .djiOsmoAction4,
                assumesRecordingAfterUnconfirmedDJIStart: false,
                preservesActiveDJIRecordingAcrossReconnect: false,
                trustsDJICompactRecordingStatus: false,
                trustsDJIFullRecordingStatus: true,
                trustsDJIRecordingTimerStatus: false,
                trustsDJIRecordingHints: false,
                trustsDJIStoppedStatusToClearActiveRecording: true
            )
        }

        if model == .djiOsmoAction6 || inferredDJIModel == .djiOsmoAction6 {
            return CameraBehaviorProfile(
                kind: .djiOsmoAction6,
                assumesRecordingAfterUnconfirmedDJIStart: true,
                preservesActiveDJIRecordingAcrossReconnect: true,
                trustsDJICompactRecordingStatus: false,
                trustsDJIFullRecordingStatus: true,
                trustsDJIRecordingTimerStatus: false,
                trustsDJIRecordingHints: false,
                trustsDJIStoppedStatusToClearActiveRecording: false
            )
        }

        if model == .djiOsmo360 || inferredDJIModel == .djiOsmo360 {
            return CameraBehaviorProfile(
                kind: .djiOsmo360,
                assumesRecordingAfterUnconfirmedDJIStart: false,
                preservesActiveDJIRecordingAcrossReconnect: false,
                trustsDJICompactRecordingStatus: false,
                trustsDJIFullRecordingStatus: true,
                trustsDJIRecordingTimerStatus: false,
                trustsDJIRecordingHints: false,
                trustsDJIStoppedStatusToClearActiveRecording: true
            )
        }

        if model == .djiOsmoNano || inferredDJIModel == .djiOsmoNano {
            return CameraBehaviorProfile(
                kind: .djiOsmoNano,
                assumesRecordingAfterUnconfirmedDJIStart: true,
                preservesActiveDJIRecordingAcrossReconnect: true,
                trustsDJICompactRecordingStatus: false,
                trustsDJIFullRecordingStatus: true,
                trustsDJIRecordingTimerStatus: false,
                trustsDJIRecordingHints: false,
                trustsDJIStoppedStatusToClearActiveRecording: true
            )
        }

        if model == .djiOsmoPocket3 || inferredDJIModel == .djiOsmoPocket3 {
            return CameraBehaviorProfile(
                kind: .djiOsmoPocket3,
                assumesRecordingAfterUnconfirmedDJIStart: false,
                preservesActiveDJIRecordingAcrossReconnect: false,
                trustsDJICompactRecordingStatus: false,
                trustsDJIFullRecordingStatus: true,
                trustsDJIRecordingTimerStatus: false,
                trustsDJIRecordingHints: false,
                trustsDJIStoppedStatusToClearActiveRecording: true
            )
        }

        if model == .djiRSDKCamera {
            return CameraBehaviorProfile(
                kind: .djiRSDKCamera,
                assumesRecordingAfterUnconfirmedDJIStart: false,
                preservesActiveDJIRecordingAcrossReconnect: false,
                trustsDJICompactRecordingStatus: false,
                trustsDJIFullRecordingStatus: true,
                trustsDJIRecordingTimerStatus: false,
                trustsDJIRecordingHints: false,
                trustsDJIStoppedStatusToClearActiveRecording: true
            )
        }

        if brand == .dji || model.brand == .dji {
            return CameraBehaviorProfile(
                kind: .genericDJI,
                assumesRecordingAfterUnconfirmedDJIStart: false,
                preservesActiveDJIRecordingAcrossReconnect: false,
                trustsDJICompactRecordingStatus: false,
                trustsDJIFullRecordingStatus: true,
                trustsDJIRecordingTimerStatus: false,
                trustsDJIRecordingHints: false,
                trustsDJIStoppedStatusToClearActiveRecording: true
            )
        }

        return CameraBehaviorProfile(
            kind: .unknown,
            assumesRecordingAfterUnconfirmedDJIStart: false,
            preservesActiveDJIRecordingAcrossReconnect: false,
            trustsDJICompactRecordingStatus: false,
            trustsDJIFullRecordingStatus: false,
            trustsDJIRecordingTimerStatus: false,
            trustsDJIRecordingHints: false,
            trustsDJIStoppedStatusToClearActiveRecording: false
        )
    }

    var supportsExperimentalDJISleepWake: Bool {
        kind == .djiOsmoNano
    }

    var usesDJIRSDKControl: Bool {
        switch kind {
        case .djiOsmoAction4, .djiOsmoAction5Pro, .djiOsmoAction6, .djiOsmo360, .djiRSDKCamera:
            true
        case .goProOpen, .insta360Remote, .insta360Direct, .djiOsmoNano, .djiOsmoPocket3, .genericDJI, .unknown:
            false
        }
    }

    var usesLegacyDJIControl: Bool {
        kind == .djiOsmoNano
    }
}

struct DiscoveredCamera: Identifiable, Equatable, Codable {
    static let unsupportedCameraReason = "Unsupported"

    let id: UUID
    var name: String
    var nickname: String? = nil
    var hardwareIdentifier: CameraHardwareIdentifier? = nil
    var brand: CameraBrand
    var model: CameraModel
    var rssi: Int
    var capabilities: Set<CameraCapability>
    var connectionState: CameraConnectionState
    var recordingState: CameraRecordingState
    var currentMode: CaptureMode? = nil
    var telemetry: CameraTelemetry? = nil
    var goProPresets: [GoProPreset]? = nil
    var activeGoProPresetID: UInt32? = nil
    var isPaired: Bool
    var isSelected: Bool
    var lastSeen: Date
    var lastConnectableSeen: Date? = nil
    var isPairingAdvertisement: Bool? = nil
    var advertisementAwake: Bool? = nil
    var insta360UsesGPSRemoteFallback: Bool? = nil
    // Connection-scoped; cleared before saving paired cameras.
    var insta360UsesSDK: Bool? = nil
    var pendingSDKMode: CaptureMode? = nil

    var isSupportedByApp: Bool {
        unsupportedReason == nil
    }

    var unsupportedReason: String? {
        Self.unsupportedReason(brand: brand, model: model, name: name)
    }

    static func unsupportedReason(
        brand: CameraBrand,
        model: CameraModel,
        name: String
    ) -> String? {
        return isSupportedModel(brand: brand, model: model, name: name) ? nil : unsupportedCameraReason
    }

    static func isSupportedModel(
        brand: CameraBrand,
        model: CameraModel,
        name: String
    ) -> Bool {
        if model.requiresInsta360SDK { return FeatureAvailability.insta360SDK }
        switch model {
        case .goproLitHero,
             .goproMax2,
             .goproHero13Black,
             .goproHero12Black,
             .goproHero11BlackMini,
             .goproHero11Black,
             .goproHero10Black,
             .goproHero9Black,
             .djiOsmoAction4,
             .djiOsmoAction5Pro,
             .djiOsmoAction6,
             .djiOsmo360,
             .djiOsmoNano,
             .djiRSDKCamera,
             .insta360AcePro2,
             .insta360AcePro,
             .insta360Ace,
             .insta360X6,
             .insta360X5,
             .insta360X4Air,
             .insta360X4,
             .insta360X3,
             .insta360X2,
             .insta360OneX,
             .insta360OneR,
             .insta360OneRS1Inch,
             .insta360OneRS,
             .insta360GoUltra,
             .insta360Go3S,
             .insta360Go3:
            return true
        case .goproHero,
             .goproMax,
             .goproHero8Black,
             .djiOsmoAction3,
             .djiAction2,
             .djiOsmoAction,
             .djiOsmoPocket3,
             .unknown:
            break
        }

        let normalizedName = name.lowercased().filter { $0.isLetter || $0.isNumber }
        if brand == .gopro {
            return normalizedName.contains("hero13")
                || normalizedName.contains("hero12")
                || normalizedName.contains("hero11")
                || normalizedName.contains("hero10")
                || normalizedName.contains("hero9")
                || normalizedName.contains("13black")
                || normalizedName.contains("12black")
                || normalizedName.contains("11black")
                || normalizedName.contains("10black")
                || normalizedName.contains("9black")
                || normalizedName.contains("max2")
                || normalizedName.contains("lithero")
                || normalizedName.contains("h2503")
                || normalizedName.contains("h2402")
                || normalizedName.contains("h2401")
                || normalizedName.contains("h2301")
                || normalizedName.contains("h2203")
                || normalizedName.contains("h2201")
                || normalizedName.contains("h2101")
                || normalizedName.contains("hd901")
        }

        if brand == .dji {
            switch DJICameraNameClassifier.model(for: name) {
            case .djiOsmoAction4,
                 .djiOsmoAction5Pro,
                 .djiOsmoAction6,
                 .djiOsmo360,
                 .djiOsmoNano,
                 .djiRSDKCamera:
                return true
            case .goproLitHero,
                 .goproMax2,
                 .goproHero13Black,
                 .goproHero,
                 .goproHero12Black,
                 .goproHero11BlackMini,
                 .goproHero11Black,
                 .goproHero10Black,
                 .goproHero9Black,
                 .goproMax,
                 .goproHero8Black,
                 .djiOsmoAction3,
                 .djiAction2,
                 .djiOsmoAction,
                 .djiOsmoPocket3,
                 .insta360AcePro2,
                 .insta360AcePro,
                 .insta360Ace,
                 .insta360X6,
                 .insta360X5,
                 .insta360X4Air,
                 .insta360X4,
                 .insta360X3,
                 .insta360X2,
                 .insta360OneX,
                 .insta360OneR,
                 .insta360OneRS1Inch,
                 .insta360OneRS,
                 .insta360GoUltra,
                 .insta360Go3S,
                 .insta360Go3,
                 .unknown:
                return false
            }
        }

        return false
    }

    var supportsBatchRecord: Bool {
        isSupportedByApp && capabilities.contains(.record)
    }

    var isConnected: Bool {
        connectionState == .connected
    }

    var isRecordingStatusUncertainDuringConnectionTransition: Bool {
        guard recordingState == .unknown || recordingState == .starting else {
            return false
        }

        switch connectionState {
        case .connecting, .connected, .reconnecting:
            return true
        case .discovered, .disconnected, .failed, .unsupported:
            return false
        }
    }

    var isAvailableToConnect: Bool {
        connectionState == .discovered
            && (brand == .gopro || brand == .insta360 || supportsExperimentalDJISleepWake)
    }

    var canConnectFromCurrentState: Bool {
        guard isSupportedByApp else { return false }

        switch connectionState {
        case .discovered:
            return true
        case .disconnected, .failed:
            return (behavior.kind == .insta360Direct && isPaired) || canWakeFromSleep
        case .connecting, .connected, .reconnecting, .unsupported:
            return false
        }
    }

    /// Diagnostic-only experiment; deliberately does not make sleeping
    /// Action cameras selectable for recording or the normal Wake flow.
    var canTryExperimentalDJIActionWake: Bool {
        guard isPaired, isSupportedByApp, brand == .dji, model.supportsExperimentalDJIActionWake,
              recordingState != .recording, recordingState != .starting else { return false }
        switch connectionState {
        case .discovered, .disconnected, .failed: return true
        case .connecting, .connected, .reconnecting, .unsupported: return false
        }
    }

    var canWakeFromSleep: Bool {
        guard isPaired else { return false }

        if usesInsta360GPSRemote {
            switch connectionState {
            case .disconnected, .failed:
                return Insta360RemoteProtocol.wakeBeaconUUID(from: name) != nil
            case .discovered, .connecting, .connected, .reconnecting, .unsupported:
                return false
            }
        }

        guard connectionState == .discovered else { return false }

        if brand == .gopro {
            return advertisementAwake == false
        }

        return supportsExperimentalDJISleepWake
    }

    var defaultSortRank: Int {
        switch connectionState {
        case .connected:
            return 0
        case .connecting, .reconnecting:
            return 1
        case .discovered, .disconnected, .failed, .unsupported:
            break
        }

        if isPaired {
            return canConnectFromCurrentState ? 2 : 3
        }

        return canConnectFromCurrentState ? 4 : 5
    }

    var needsGoProPairingMode: Bool {
        brand == .gopro
            && !isPaired
            && isPairingAdvertisement == false
    }

    var isControllable: Bool {
        isSupportedByApp && isConnected
    }

    var normalizedName: String {
        name.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    var displayName: String {
        let trimmedNickname = nickname?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedNickname.flatMap { $0.isEmpty ? nil : $0 } ?? name
    }

    var behavior: CameraBehaviorProfile {
        var profile = CameraBehaviorProfile.resolve(brand: brand, model: model, name: name)
        if insta360UsesSDK == true { profile.kind = .insta360Direct; return profile }
        if model == .insta360X5, insta360UsesGPSRemoteFallback == true { profile.kind = .insta360Remote }
        return profile
    }

    var usesInsta360GPSRemote: Bool {
        brand == .insta360 && isSupportedByApp && behavior.kind != .insta360Direct
    }

    func resolvedInsta360SDKSelection(sdkAvailable: Bool = FeatureAvailability.insta360SDK) -> Bool {
        guard brand == .insta360 else { return false }
        // An established link or in-flight handshake retains its backend.
        // New connections use the SDK automatically for documented models.
        if connectionState == .connected || connectionState == .connecting,
           let insta360UsesSDK { return insta360UsesSDK }
        return sdkAvailable && model.supportsInsta360SDK
    }

    var isKnownAction6: Bool {
        behavior.kind == .djiOsmoAction6
    }

    var isKnownAction5Pro: Bool {
        behavior.kind == .djiOsmoAction5Pro
    }

    var isKnownAction4: Bool {
        behavior.kind == .djiOsmoAction4
    }

    var isKnownOsmo360: Bool {
        behavior.kind == .djiOsmo360
    }

    var supportsExperimentalDJISleepWake: Bool {
        behavior.supportsExperimentalDJISleepWake
    }

    var supportsDJIPhoneGPS: Bool {
        behavior.usesDJIRSDKControl
    }

    var supportsHighlight: Bool {
        model.supportsHighlight
    }

    var displayConnectionLabel: String {
        guard isSupportedByApp else { return "Unsupported" }
        if canConnectFromCurrentState {
            return "Available"
        }
        return connectionState.label
    }

    var canSelectForBatch: Bool {
        isSupportedByApp
            && isPaired
            && supportsBatchRecord
            && isControllable
    }

    var canStartRecording: Bool {
        isPaired
            && supportsBatchRecord
            && isControllable
            && canStartRecordingInCurrentMode
            && recordingState != .recording
            && recordingState != .starting
            && recordingState != .unavailable
            && (!needsKnownStoppedStateForMulticam || recordingState == .stopped)
    }

    var isInPhotoMode: Bool {
        currentMode == .photo
    }

    var canCapturePhoto: Bool {
        isPaired
            && supportsBatchRecord
            && isControllable
            && isInPhotoMode
            && recordingState != .recording
            && recordingState != .starting
            && recordingState != .unavailable
    }

    var canSwitchToVideoMode: Bool {
        isPaired
            && isConnected
            && pendingSDKMode == nil
            && capabilities.contains(.mode)
            && availableCaptureModes.contains(.video)
            && currentMode != .video
            && recordingState != .recording
            && recordingState != .starting
    }

    var shouldSwitchToVideoBeforeRecording: Bool {
        // SDK capture preserves the camera's selected submode. Normal Video
        // remains available as an explicit choice in the mode selector.
        insta360UsesSDK != true && canSwitchToVideoMode
    }

    var isInVideoMode: Bool {
        currentMode == .video || (insta360UsesSDK == true && currentMode == .cameraVideo)
    }

    var availableCaptureModes: [CaptureMode] {
        guard capabilities.contains(.mode) else { return [] }
        if insta360UsesSDK == true { return [.video, .photo] }

        switch behavior.kind {
        case .goProOpen:
            return [.video, .photo, .timelapse]
        case .insta360Remote:
            return [.video, .photo]
        case .djiOsmoAction4:
            return [.video, .photo, .slowMotion, .timelapse, .hyperlapse]
        case .djiOsmoAction5Pro, .djiOsmoAction6:
            return [.video, .photo, .slowMotion, .timelapse, .hyperlapse, .superNight]
        case .djiOsmo360:
            return [
                .video,
                .photo,
                .hyperlapse,
                .selfie,
                .boostVideo,
                .vortex,
                .panoramicSuperNight,
                .singleLensSuperNight
            ]
        case .djiOsmoNano:
            return [.video, .photo, .timelapse, .hyperlapse, .superNight, .slowMotion]
        case .insta360Direct, .djiOsmoPocket3, .djiRSDKCamera, .genericDJI, .unknown:
            return []
        }
    }

    var canSwitchCaptureMode: Bool {
        isPaired
            && isConnected
            && pendingSDKMode == nil
            && availableCaptureModes.count > 1
            && recordingState != .recording
            && recordingState != .starting
    }

    var canStopRecording: Bool {
        isPaired && supportsBatchRecord && recordingState == .recording
    }

    var isTargetForStopAll: Bool {
        guard supportsBatchRecord else { return false }
        if recordingState == .recording || recordingState == .starting { return true }
        // SDK Stop is explicit. A stale status must not hide a possibly active
        // recording from Siri. GPS Remote Stop is a toggle and must stay gated.
        return insta360UsesSDK == true && isPaired && isConnected && recordingState == .unknown
    }

    var needsKnownStoppedStateForMulticam: Bool {
        behavior.kind == .insta360Direct
    }

    var canStartRecordingInCurrentMode: Bool {
        if insta360UsesSDK == true { return !isConnected || isInVideoMode }
        if behavior.kind == .djiOsmoNano {
            return !isConnected || currentMode == nil || currentMode != .photo
        }

        if behavior.kind == .insta360Remote {
            return !isConnected || currentMode == nil || currentMode != .photo
        }

        return !isConnected || currentMode == nil || currentMode == .video
    }

    var isReadyForMulticamStart: Bool {
        guard canSelectForBatch, recordingState != .recording, recordingState != .starting else { return false }
        guard canStartRecordingInCurrentMode || shouldSwitchToVideoBeforeRecording else { return false }
        return !needsKnownStoppedStateForMulticam || recordingState == .stopped
    }

    var isReadyForPhotoCapture: Bool {
        canSelectForBatch && canCapturePhoto
    }

    var isWaitingForAuthoritativeRecordingStatus: Bool {
        canSelectForBatch && needsKnownStoppedStateForMulticam && recordingState == .unknown
    }

    var primaryRecordCommand: CameraCommand? {
        guard isPaired, supportsBatchRecord else { return nil }
        if isInPhotoMode {
            return canCapturePhoto ? .capturePhoto : nil
        }
        if recordingState == .recording {
            return .stopRecording
        }
        guard recordingState != .starting else { return nil }
        return (canStartRecording || shouldSwitchToVideoBeforeRecording) ? .startRecording : nil
    }

    var primaryRecordTitle: String {
        if isInPhotoMode {
            return recordingState == .starting || recordingState == .recording
                ? "Capturing"
                : "Capture"
        }
        if recordingState == .starting {
            return "Starting"
        }
        return recordingState == .recording ? "Stop" : "Record"
    }

    var primaryRecordIcon: String {
        if isInPhotoMode {
            return "camera"
        }
        switch recordingState {
        case .recording:
            return "stop.circle"
        case .starting:
            return "hourglass"
        case .unavailable, .unknown, .ready, .stopped:
            return "record.circle"
        }
    }

    var signalLabel: String {
        switch rssi {
        case -55 ... Int.max:
            "Strong"
        case -70 ..< -55:
            "Good"
        case -85 ..< -70:
            "Weak"
        default:
            "Very Weak"
        }
    }
}

enum RecordingActivityReconciliationPolicy {
    static func shouldEnd(
        cameras: [DiscoveredCamera],
        activeCameraIDs: Set<UUID>
    ) -> Bool {
        guard !cameras.contains(where: { $0.recordingState == .recording }) else {
            return false
        }

        let relevantCameras = activeCameraIDs.isEmpty
            ? cameras
            : cameras.filter { activeCameraIDs.contains($0.id) }
        return !relevantCameras.contains(
            where: \.isRecordingStatusUncertainDuringConnectionTransition
        )
    }
}

enum GoProAdvertisementStatus {
    static func isProcessorAwake(_ statusByte: UInt8) -> Bool {
        (statusByte & 0x01) != 0
    }

    static func isPeripheralPairingEnabled(_ statusByte: UInt8) -> Bool {
        (statusByte & 0x04) != 0
    }
}

struct CameraHardwareIdentifier: Equatable, Codable {
    enum Kind: String, Codable {
        case serialNumber
    }

    let kind: Kind
    let value: String

    static func serialNumber(_ value: String) -> CameraHardwareIdentifier? {
        let normalizedValue = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !normalizedValue.isEmpty else { return nil }
        return CameraHardwareIdentifier(kind: .serialNumber, value: normalizedValue)
    }

    var persistenceKey: String {
        "\(kind.rawValue):\(value)"
    }
}

struct GoProHardwareInfo: Equatable {
    static let commandID: UInt8 = 0x3C

    let modelNumber: Data
    let modelName: String
    let firmwareVersion: String
    let serialNumber: String
    let accessPointSSID: String
    let accessPointMACAddress: String

    init?(commandResponse payload: Data) {
        let bytes = Array(payload)
        guard bytes.count >= 2,
              bytes[0] == Self.commandID,
              bytes[1] == 0x00 else { return nil }

        var offset = 2
        func nextField() -> Data? {
            guard offset < bytes.count else { return nil }
            let fieldLength = Int(bytes[offset])
            offset += 1
            guard fieldLength <= bytes.count - offset else { return nil }
            defer { offset += fieldLength }
            return Data(bytes[offset ..< offset + fieldLength])
        }

        guard let modelNumber = nextField(),
              let modelName = nextField()?.goProHardwareString,
              nextField() != nil, // Deprecated model identifier retained by the protocol.
              let firmwareVersion = nextField()?.goProHardwareString,
              let serialNumber = nextField()?.goProHardwareString,
              let accessPointSSID = nextField()?.goProHardwareString,
              let accessPointMACAddress = nextField()?.goProHardwareString,
              !serialNumber.isEmpty else { return nil }

        self.modelNumber = modelNumber
        self.modelName = modelName
        self.firmwareVersion = firmwareVersion
        self.serialNumber = serialNumber
        self.accessPointSSID = accessPointSSID
        self.accessPointMACAddress = accessPointMACAddress
    }

    var hardwareIdentifier: CameraHardwareIdentifier? {
        .serialNumber(serialNumber)
    }
}

private extension Data {
    var goProHardwareString: String? {
        guard let value = String(data: self, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)),
            !value.isEmpty else { return nil }
        return value
    }
}

enum CaptureMode: String, CaseIterable, Identifiable, Codable {
    case slowMotion = "Slow Motion"
    case video = "Video"
    // Readback only: a video submode selected on an SDK-controlled camera.
    // Keep it distinct so explicitly choosing Video still selects normal Video.
    case cameraVideo = "Camera Video"
    case photo = "Photo"
    case timelapse = "Timelapse"
    case hyperlapse = "Hyperlapse"
    case superNight = "SuperNight"
    case selfie = "Selfie"
    case boostVideo = "Boost Video"
    case vortex = "Vortex"
    case panoramicSuperNight = "360° SuperNight"
    case singleLensSuperNight = "Single-Lens SuperNight"

    var id: String { rawValue }

    func displayName(for model: CameraModel) -> String {
        guard model == .djiOsmo360 else { return rawValue }
        switch self {
        case .video:
            return "360° Video"
        case .photo:
            return "360° Photo"
        case .hyperlapse:
            return "360° Hyperlapse"
        case .cameraVideo, .slowMotion, .timelapse, .superNight, .selfie, .boostVideo, .vortex,
             .panoramicSuperNight, .singleLensSuperNight:
            return rawValue
        }
    }

    func djiRSDKValue(for model: CameraModel) -> UInt8? {
        if model == .djiOsmo360 {
            switch self {
            case .video:
                return 0x38
            case .hyperlapse:
                return 0x3A
            case .selfie:
                return 0x3C
            case .photo:
                return 0x3F
            case .boostVideo:
                return 0x41
            case .vortex:
                return 0x43
            case .panoramicSuperNight:
                return 0x44
            case .singleLensSuperNight:
                return 0x4A
            case .cameraVideo, .slowMotion, .timelapse, .superNight:
                return nil
            }
        }

        switch self {
        case .slowMotion:
            return 0x00
        case .video:
            return 0x01
        case .timelapse:
            return 0x02
        case .photo:
            return 0x05
        case .hyperlapse:
            return 0x0A
        case .superNight:
            return 0x28
        case .cameraVideo, .selfie, .boostVideo, .vortex, .panoramicSuperNight, .singleLensSuperNight:
            return nil
        }
    }

    static func djiRSDKMode(for value: UInt8, model: CameraModel) -> CaptureMode? {
        if model == .djiOsmo360 {
            switch value {
            case 0x38:
                return .video
            case 0x3A:
                return .hyperlapse
            case 0x3C:
                return .selfie
            case 0x3F:
                return .photo
            case 0x41:
                return .boostVideo
            case 0x43:
                return .vortex
            case 0x44:
                return .panoramicSuperNight
            case 0x4A:
                return .singleLensSuperNight
            default:
                return nil
            }
        }

        switch value {
        case 0x00:
            return .slowMotion
        case 0x01:
            return .video
        case 0x02:
            return .timelapse
        case 0x05:
            return .photo
        case 0x0A:
            return .hyperlapse
        case 0x28:
            return .superNight
        default:
            return nil
        }
    }

    var djiNanoValue: UInt8? {
        switch self {
        case .slowMotion:
            0x00
        case .video:
            0x01
        case .timelapse:
            0x02
        case .photo:
            0x05
        case .hyperlapse:
            0x0A
        case .superNight:
            0x28
        case .cameraVideo, .selfie, .boostVideo, .vortex, .panoramicSuperNight, .singleLensSuperNight:
            nil
        }
    }

    static func djiNanoMode(for value: UInt8) -> CaptureMode? {
        switch value {
        case 0x00:
            .slowMotion
        case 0x01:
            .video
        case 0x02:
            .timelapse
        case 0x05:
            .photo
        case 0x0A:
            .hyperlapse
        case 0x28:
            .superNight
        default:
            nil
        }
    }
}

struct CameraSetting: Equatable, Codable {
    var id: UInt8
    var value: UInt8
    var label: String
}

struct GoProPreset: Identifiable, Equatable, Codable {
    let id: UInt32
    let name: String
    let groupID: UInt32
    let mode: CaptureMode?
    let isCustom: Bool
}

enum CameraDiscoveryPolicy {
    static func shouldPause(
        cameras: [DiscoveredCamera], pairingRequested: Bool, hasPendingCommands: Bool
    ) -> Bool {
        let paired = cameras.filter(\.isPaired)
        return !pairingRequested && !hasPendingCommands
            && paired.contains { $0.recordingState == .recording }
            && paired.allSatisfy { $0.isConnected && $0.recordingState != .starting }
            // Nano sleep advertisements can invalidate an apparently live link.
            && !cameras.contains { $0.isConnected && $0.model == .djiOsmoNano }
    }
}

struct CameraStatusUpdate: Equatable {
    var recordingState: CameraRecordingState? = nil
    var currentMode: CaptureMode? = nil
    var pendingSDKMode: CaptureMode? = nil
    var telemetry: CameraTelemetry? = nil
    var model: CameraModel? = nil
    var hardwareIdentifier: CameraHardwareIdentifier? = nil
    var powerState: CameraPowerState? = nil
    var canClearActiveRecording: Bool = true
    var replacesCaptureSettings: Bool = false
    var replacesDJIRSDKStatus: Bool = false
    // Only a fresh, awake report on a verified R SDK control link can resolve Stop.
    var verifiedDJIStatusRevision: UInt64? = nil
    var replacesTelemetry: Bool = false
    var goProPresets: [GoProPreset]? = nil
    var activeGoProPresetID: UInt32? = nil
}

/// One connection's deferred callbacks. Retiring it also invalidates work
/// already queued on the main actor, without losing command-history outcomes.
@MainActor
final class CameraClientEventSession {
    private var active = true

    func invalidate() { active = false }

    nonisolated func deliver(
        _ apply: @escaping @MainActor () -> Void,
        onDiscard: @escaping @MainActor () -> Void = {}
    ) {
        Task { @MainActor [weak self] in
            if self?.active == true { apply() } else { onDiscard() }
        }
    }

    // A camera-side Stop separates two recordings. Preserve that boundary
    // when queued DJI reports and readiness notifications reach the store.
    nonisolated func deliverInOrder(_ apply: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { [weak self] in
            if self?.active == true { apply() }
        }
    }

    nonisolated func deliverStatus(
        _ state: CameraConnectionState,
        apply: @escaping @MainActor () -> Void,
        onFailure: @escaping @MainActor () -> Void
    ) {
        deliver {
            apply()
            // Applying Failed retires this session. Finish its required
            // teardown in the same actor turn, before any replacement can run.
            if case .failed = state { onFailure() }
        }
    }
}

/// Owns Stop intent, reconnect replay, and feedback presentation. The camera's
/// reported recording state remains independent from this requested action.
struct CameraStopState {
    static func confirmationTimeout(for camera: DiscoveredCamera) -> TimeInterval {
        // Only GPS Remote lacks Stop confirmation. Other cameras can still be
        // finalizing after acceptance and must get time to report Stopped.
        if camera.insta360UsesSDK == true { return 25 }
        return camera.usesInsta360GPSRemote ? Insta360RemoteProtocol.stopFeedbackCooldown : 15
    }

    private enum DJIRSDKRetry {
        case awaitingAcknowledgement
        case waitingUntil(TimeInterval)
    }

    private struct Entry {
        var resultID: UUID?
        var expiresAt: TimeInterval
        var confirmationDeadline: Date
        var hasSentResult = false
        var djiRSDKRetry: DJIRSDKRetry?
    }
    private var entries: [UUID: Entry] = [:]
    private var unconfirmedCameraIDs: Set<UUID> = []
    private var replayCameraIDs: Set<UUID> = []
    var hasPendingFeedback: Bool { !entries.isEmpty }

    func isWaiting(_ cameraID: UUID) -> Bool { entries[cameraID] != nil }
    func confirmationDeadline(for cameraID: UUID) -> Date? { entries[cameraID]?.confirmationDeadline }
    func isUnconfirmed(_ cameraID: UUID) -> Bool { unconfirmedCameraIDs.contains(cameraID) }
    func needsReplay(_ cameraID: UUID) -> Bool { replayCameraIDs.contains(cameraID) }
    func hasIntent(_ cameraID: UUID) -> Bool {
        isWaiting(cameraID) || isUnconfirmed(cameraID) || needsReplay(cameraID)
    }

    func isUnconfirmed(for camera: DiscoveredCamera) -> Bool {
        !camera.usesInsta360GPSRemote && isUnconfirmed(camera.id)
    }

    func showsRecordingStatus(for camera: DiscoveredCamera) -> Bool {
        // GPS Remote has no explicit Stop confirmation. Show connection status
        // after its shutter request without synthesizing a stopped camera state.
        if camera.usesInsta360GPSRemote,
           entries[camera.id]?.hasSentResult == true || isUnconfirmed(camera.id) {
            return false
        }
        return camera.recordingState == .recording || isWaiting(camera.id)
    }

    mutating func begin(_ cameraID: UUID, at now: TimeInterval, timeout: TimeInterval) {
        guard entries[cameraID] == nil else { return }
        unconfirmedCameraIDs.remove(cameraID)
        entries[cameraID] = Entry(expiresAt: now + timeout, confirmationDeadline: Date().addingTimeInterval(timeout))
    }

    mutating func prepareDJIRSDKRetry(for cameraID: UUID) {
        entries[cameraID]?.djiRSDKRetry = .awaitingAcknowledgement
    }

    mutating func acknowledgeDJIRSDKStop(_ result: CameraCommandResult, at now: TimeInterval) {
        guard result.command == .stopRecording, result.status == .sent,
              let entry = entries[result.cameraID], entry.resultID == result.id,
              case .awaitingAcknowledgement? = entry.djiRSDKRetry else { return }
        entries[result.cameraID]?.djiRSDKRetry = .waitingUntil(now + 5)
    }

    mutating func consumeDJIRSDKRetry(for cameraID: UUID, at now: TimeInterval) -> Bool {
        guard let entry = entries[cameraID], case let .waitingUntil(retryAfter)? = entry.djiRSDKRetry,
              now >= retryAfter, now < entry.expiresAt else { return false }
        entries[cameraID]?.djiRSDKRetry = nil
        return true
    }

    mutating func attach(_ result: CameraCommandResult) {
        guard result.command == .stopRecording, let entry = entries[result.cameraID] else { return }
        // Rejecting a duplicate Stop must not replace the Stop already in flight.
        guard result.status == .sent || result.status == .queued || entry.resultID == nil else { return }
        entries[result.cameraID]?.resultID = result.id
    }

    @discardableResult
    mutating func didSend(_ result: CameraCommandResult, for camera: DiscoveredCamera, at now: TimeInterval) -> Bool {
        guard camera.usesInsta360GPSRemote, result.command == .stopRecording, result.status == .sent,
              let entry = entries[result.cameraID], entry.resultID == result.id, !entry.hasSentResult else { return false }
        // Bluetooth backpressure can queue Stop. Its shutter cooldown starts
        // on actual transmission, and duplicate completions cannot extend it.
        let timeout = Self.confirmationTimeout(for: camera)
        entries[result.cameraID]?.expiresAt = now + timeout
        entries[result.cameraID]?.confirmationDeadline = Date().addingTimeInterval(timeout)
        entries[result.cameraID]?.hasSentResult = true
        return true
    }

    @discardableResult
    mutating func finishFeedback(_ cameraID: UUID, matching resultID: UUID? = nil) -> Bool {
        if let resultID, entries[cameraID]?.resultID != resultID { return false }
        let removedPending = entries.removeValue(forKey: cameraID) != nil
        let removedUnconfirmed = unconfirmedCameraIDs.remove(cameraID) != nil
        return removedPending || removedUnconfirmed
    }

    @discardableResult
    mutating func settle(_ cameraID: UUID) -> Bool {
        let removedFeedback = finishFeedback(cameraID)
        let removedReplay = cancelReplay(cameraID)
        return removedFeedback || removedReplay
    }

    @discardableResult
    mutating func queueReplay(_ camera: DiscoveredCamera, at now: TimeInterval) -> Bool {
        begin(camera.id, at: now, timeout: Self.confirmationTimeout(for: camera))
        entries[camera.id]?.djiRSDKRetry = nil
        return replayCameraIDs.insert(camera.id).inserted
    }

    @discardableResult
    mutating func cancelReplay(_ cameraID: UUID) -> Bool {
        replayCameraIDs.remove(cameraID) != nil
    }

    @discardableResult
    mutating func markUnconfirmed(_ cameraID: UUID) -> Bool {
        guard entries.removeValue(forKey: cameraID) != nil else { return false }
        unconfirmedCameraIDs.insert(cameraID)
        return true
    }

    @discardableResult
    mutating func observe(_ camera: DiscoveredCamera, state: CameraRecordingState, canClearActiveRecording: Bool) -> Bool {
        if camera.usesInsta360GPSRemote {
            if state == .recording {
                // Timers still arrive normally while Stop is queued. They
                // cannot cancel a request that has not reached the camera.
                guard entries[camera.id]?.hasSentResult != false else { return false }
                // The transport suppresses trailing timers during its Stop
                // cooldown, so a new Recording update is authoritative.
                return settle(camera.id)
            }
            if state == .unknown {
                return markUnconfirmed(camera.id)
            }
        }
        return observe(camera.id, state: state, canClearActiveRecording: canClearActiveRecording)
    }

    @discardableResult
    mutating func observe(_ cameraID: UUID, state: CameraRecordingState, canClearActiveRecording: Bool) -> Bool {
        guard Self.isStopConfirmation(state, canClearActiveRecording: canClearActiveRecording) else { return false }
        return settle(cameraID)
    }

    mutating func expire(at now: TimeInterval) -> [UUID] {
        let expired = entries.filter { now >= $0.value.expiresAt }.map(\.key)
        for id in expired { markUnconfirmed(id) }
        return expired
    }

    static func isStopConfirmation(_ state: CameraRecordingState, canClearActiveRecording: Bool) -> Bool {
        canClearActiveRecording && (state == .stopped || state == .ready)
    }

    func shouldRetainAfterConnectionLoss(
        camera: DiscoveredCamera,
        hasPendingExplicitStart: Bool, userDisconnected: Bool
    ) -> Bool {
        // ACK/command acceptance and a UI deadline cannot establish Stopped.
        // Only GoPro/DJI explicit Stop may be recovered automatically.
        (camera.brand == .gopro || camera.brand == .dji)
            && !hasPendingExplicitStart && !userDisconnected
            && (isWaiting(camera.id) || isUnconfirmed(camera.id))
    }

    mutating func consumeReplayIfReady(camera: DiscoveredCamera) -> Bool {
        guard camera.isConnected, needsReplay(camera.id), camera.brand != .unknown,
              !camera.usesInsta360GPSRemote else { return false }
        // Consume before dispatch: repeated readiness/status callbacks must not
        // replay the same Stop. An immediate transport failure can requeue it.
        replayCameraIDs.remove(camera.id)
        return true
    }
}

enum CameraRecordingStartPolicy {
    static func isLatestCaptureResult(_ result: CameraCommandResult, among results: [CameraCommandResult]) -> Bool {
        results.first {
            guard $0.cameraID == result.cameraID else { return false }
            if result.command == .stopRecording, $0.command == .stopRecording,
               $0.status == .skipped || $0.status == .unsupported { return false }
            switch $0.command {
            case .startRecording, .stopRecording, .capturePhoto, .toggleRecording: return true
            default: return false
            }
        }?.id == result.id
    }

    static func shouldDispatch(
        brand: CameraBrand,
        recordingState: CameraRecordingState,
        hasPendingExplicitStart: Bool
    ) -> Bool {
        recordingState != .recording
            || (hasPendingExplicitStart && (brand == .gopro || brand == .dji))
    }
}

enum CameraCommandFailureAction: Equatable {
    case ignore
    case report
    case reconnectToStop
}

enum CameraCommandFailurePolicy {
    static func action(
        for result: CameraCommandResult,
        brand: CameraBrand,
        among results: [CameraCommandResult],
        hasPendingExplicitStart: Bool,
        hasUnconfirmedStop: Bool,
        userDisconnected: Bool
    ) -> CameraCommandFailureAction {
        guard result.status != .sent, result.status != .queued,
              !userDisconnected,
              CameraRecordingStartPolicy.isLatestCaptureResult(result, among: results) else { return .ignore }
        // Start can be waiting for mode selection before it has a command result.
        guard result.command != .stopRecording || !hasPendingExplicitStart else { return .ignore }
        // Trusted Stopped, manual cancellation or a newer capture can settle
        // the intent before a transport failure is delivered.
        guard result.command != .stopRecording || hasUnconfirmedStop else { return .ignore }
        // GoPro/DJI Stop is explicit and idempotent. Never replay Start, photos, or
        // Insta360 shutter toggles after an uncertain outcome.
        return (brand == .gopro || brand == .dji) && result.command == .stopRecording && result.status == .failed
            ? .reconnectToStop : .report
    }
}

enum CameraCommand: Equatable, Codable {
    case startRecording
    case capturePhoto
    case stopRecording
    case addHighlight
    case toggleRecording
    case setMode(CaptureMode)
    case loadGoProPreset(id: UInt32, name: String)
    case cycleMode
    case applySetting(CameraSetting)
    case keepAlive

    var label: String {
        switch self {
        case .startRecording:
            "Start Recording"
        case .capturePhoto:
            "Capture Photo"
        case .stopRecording:
            "Stop Recording"
        case .addHighlight:
            "Add Highlight"
        case .toggleRecording:
            "Toggle Recording"
        case let .setMode(mode):
            "Set \(mode.rawValue)"
        case let .loadGoProPreset(_, name):
            "Load Preset: \(name)"
        case .cycleMode:
            "Cycle Mode"
        case let .applySetting(setting):
            "Set \(setting.label)"
        case .keepAlive:
            "Keep Alive"
        }
    }
}

enum CameraCommandStatus: String, Codable {
    case queued = "Queued"
    case sent = "Sent"
    case skipped = "Skipped"
    case unsupported = "Unsupported"
    case failed = "Failed"
}

struct CameraCommandResult: Identifiable, Codable {
    var id = UUID()
    var cameraID: UUID
    var cameraName: String
    var command: CameraCommand
    var status: CameraCommandStatus
    var message: String
    var timestamp: Date
}
