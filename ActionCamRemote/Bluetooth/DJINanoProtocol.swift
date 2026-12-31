import Foundation

struct DJINanoProtocol {
    static let appAddress: UInt8 = 0x02
    static let cameraAddress: UInt8 = 0x01
    static let wifiAddress: UInt8 = 0x07
    static let systemAddress: UInt8 = 0x1C
    static let sessionAddress: UInt8 = 0xF0
    static let configAddress: UInt8 = 0x28
    static let sessionInfoAddress: UInt8 = 0x88

    static let pairingToken = "MCAM"
    static let pairingDisplayName = "Action Multicam"

    enum PairingStatus: Equatable {
        case alreadyPaired
        case approvalRequired
        case approved
        case unexpected(UInt8)
    }

    private static let nanoPairingIdentifier = "5f8e0d34c1a749b6a2713e90d4c25f68"

    struct Command: Equatable {
        var label: String
        var destination: UInt8
        var commandSet: UInt8
        var commandID: UInt8
        var payload: Data
    }

    struct ConfigItem: Equatable {
        var name: String
        var value: Data
    }

    enum CaptureSettingUpdate: Equatable {
        case video(resolution: UInt8, frameRate: UInt8)
        case photo(size: UInt8, aspectRatio: UInt8)
        case fieldOfView(UInt8)
    }

    static let configSubscriptionNames = [
        "cam_video_param_v2",
        "cam_fov",
        "cam_photo_param_new",
    ]

    static func permitsAutomaticConnection(
        currentAdvertisementAwake: Bool?,
        passiveReconnectBlocked: Bool,
        hasUserInitiatedWakeIntent: Bool
    ) -> Bool {
        if hasUserInitiatedWakeIntent {
            return true
        }

        return currentAdvertisementAwake == true && !passiveReconnectBlocked
    }

    static func confirmsFreshPowerOn(
        previousAdvertisementAwake: Bool?,
        currentAdvertisementAwake: Bool?
    ) -> Bool {
        previousAdvertisementAwake == false && currentAdvertisementAwake == true
    }

    static func isAuthoritativeShootingModeReadback(
        commandSet: UInt8,
        commandID: UInt8,
        isResponse: Bool
    ) -> Bool {
        !isResponse && commandSet == 0x02 && commandID == 0x80
    }

    static func hasStableAwakeAdvertisement(
        isAwake: Bool?,
        observedSince: Date?,
        now: Date,
        minimumDuration: TimeInterval
    ) -> Bool {
        guard isAwake == true, let observedSince else { return false }
        return now.timeIntervalSince(observedSince) >= minimumDuration
    }

    static var wakeSequence: [Command] {
        [sessionOpenCommand, pairingCommand(identifier: nanoPairingIdentifier), keepAliveCommand, wakeCommand]
    }

    static let sessionOpenCommand = Command(
        label: "Nano session open",
        destination: sessionAddress,
        commandSet: 0x00,
        commandID: 0x2B,
        payload: Data([0x04, 0x00])
    )

    static func pairingCommand(identifier: String) -> Command {
        var payload = Data()
        appendPackedString(identifier, to: &payload)
        appendPackedString(pairingToken, to: &payload)
        return Command(label: "Nano SetPairingPIN", destination: wifiAddress,
                       commandSet: 0x07, commandID: 0x45, payload: payload)
    }

    static let wakeCommand = Command(
        label: "Nano wake",
        destination: systemAddress,
        commandSet: 0x53,
        commandID: 0x10,
        payload: Data(repeating: 0, count: 4)
    )

    static let keepAliveCommand = Command(
        label: "Nano session keepalive",
        destination: sessionAddress,
        commandSet: 0x00,
        commandID: 0x2B,
        payload: Data([0x01, 0x01])
    )

    static let sessionInfoCommand = Command(
        label: "Nano session info",
        destination: sessionInfoAddress,
        commandSet: 0x00,
        commandID: 0x32,
        payload: Data([0x31, 0x31, 0x00, 0x00, 0x00])
    )

    static func configSubscriptionCommands(startingAt firstSubscriptionID: UInt32) -> [Command] {
        configSubscriptionNames.enumerated().map { offset, name in
            Command(
                label: "Nano subscribe \(name)",
                destination: configAddress,
                commandSet: 0x00,
                commandID: 0x99,
                payload: configSubscriptionPayload(
                    name: name,
                    subscriptionID: firstSubscriptionID &+ UInt32(offset)
                )
            )
        }
    }

    static let appDeviceInfo = Data([
        0x00, 0x41, 0x50, 0x50,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0,
        0x02,
        0, 0, 0, 0, 0, 0, 0, 0,
        0x02, 0x08,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    ])

    static func frame(
        sequenceNumber: UInt16,
        source: UInt8 = appAddress,
        destination: UInt8,
        flags: UInt8 = 0x40,
        commandSet: UInt8,
        commandID: UInt8,
        payload: Data
    ) -> Data {
        let packetLength = UInt16(11 + payload.count + 2)
        let versionAndLength = packetLength | (1 << 10)
        var bytes = Data()

        bytes.append(0x55)
        bytes.append(UInt8(versionAndLength & 0xFF))
        bytes.append(UInt8((versionAndLength >> 8) & 0xFF))
        bytes.append(headerChecksum(for: bytes))
        bytes.append(source)
        bytes.append(destination)
        bytes.append(UInt8((sequenceNumber >> 8) & 0xFF))
        bytes.append(UInt8(sequenceNumber & 0xFF))
        bytes.append(flags)
        bytes.append(commandSet)
        bytes.append(commandID)
        bytes.append(payload)

        let checksum = packetChecksum(for: bytes)
        bytes.append(UInt8(checksum & 0xFF))
        bytes.append(UInt8((checksum >> 8) & 0xFF))
        return bytes
    }

    /// Only trust a declared length after checking the DUML v1 header.
    static func frameLength(in data: Data) -> Int? {
        let header = Array(data.prefix(4))
        guard header.count == 4, header[0] == 0x55, header[2] >> 2 == 1,
              headerChecksum(for: data.prefix(3)) == header[3] else { return nil }
        let length = Int(header[2] & 0x03) << 8 | Int(header[1])
        return length >= 13 ? length : nil
    }

    static func isValidFrame(_ frame: Data) -> Bool {
        guard frameLength(in: frame) == frame.count else { return false }
        return packetChecksum(for: frame.dropLast(2)) == frame.littleEndianUInt16(at: frame.count - 2)
    }

    static func shootingModeByte(from statusPayload: Data) -> UInt8? {
        statusPayload.count > 57 ? statusPayload[statusPayload.index(statusPayload.startIndex, offsetBy: 57)] : nil
    }

    static func configItem(from payload: Data) -> ConfigItem? {
        guard payload.count >= 17,
              payload.byte(at: 0) == 0x02,
              payload.byte(at: 1) == 0x06,
              let nameLength = payload.littleEndianUInt16(at: 13) else {
            return nil
        }

        let nameStart = 15
        let nameEnd = nameStart + Int(nameLength)
        let valueLengthOffset = nameEnd + 6
        guard nameEnd <= payload.count,
              valueLengthOffset + 2 <= payload.count,
              let name = String(data: payload[nameStart ..< nameEnd], encoding: .utf8),
              let valueLength = payload.littleEndianUInt16(at: valueLengthOffset) else {
            return nil
        }

        let valueStart = valueLengthOffset + 2
        let valueEnd = valueStart + Int(valueLength)
        guard valueEnd <= payload.count else { return nil }
        return ConfigItem(name: name, value: Data(payload[valueStart ..< valueEnd]))
    }

    static func captureSettingUpdate(from item: ConfigItem) -> CaptureSettingUpdate? {
        switch item.name {
        case "cam_video_param_v2":
            guard let resolution = item.value.byte(at: 0),
                  let frameRate = item.value.byte(at: 1) else {
                return nil
            }
            return .video(resolution: resolution, frameRate: frameRate)
        case "cam_photo_param_new":
            guard let size = item.value.byte(at: 3),
                  let aspectRatio = item.value.byte(at: 4) else {
                return nil
            }
            return .photo(size: size, aspectRatio: aspectRatio)
        case "cam_fov":
            guard let fieldOfView = item.value.first else { return nil }
            return .fieldOfView(fieldOfView)
        default:
            return nil
        }
    }

    static func pairingStatus(fromSetPairingResponse payload: Data) -> PairingStatus? {
        guard payload.count >= 2 else { return nil }
        switch payload[payload.index(payload.startIndex, offsetBy: 1)] {
        case 0x01:
            return .alreadyPaired
        case 0x02:
            return .approvalRequired
        case let value:
            return .unexpected(value)
        }
    }

    private static func appendPackedString(_ value: String, to data: inout Data) {
        let bytes = Data(value.utf8)
        precondition(bytes.count <= UInt8.max)
        data.append(UInt8(bytes.count))
        data.append(bytes)
    }

    private static func configSubscriptionPayload(name: String, subscriptionID: UInt32) -> Data {
        let nameBytes = Data(name.utf8)
        precondition(!nameBytes.isEmpty && nameBytes.count <= UInt8.max)

        var payload = Data([0x02, 0x02, 0x00, 0x00])
        payload.appendLittleEndian(subscriptionID)
        payload.append(contentsOf: [0x00, 0x00, 0x00])
        payload.appendLittleEndian(UInt16(nameBytes.count + 6))
        payload.appendLittleEndian(UInt16(nameBytes.count))
        payload.append(nameBytes)
        payload.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        return payload
    }

    private static func headerChecksum(for bytes: Data) -> UInt8 {
        bytes.reduce(UInt8(0x77)) { checksum, byte in
            crc8Maxim(checksum ^ byte)
        }
    }

    private static func packetChecksum(for bytes: Data) -> UInt16 {
        bytes.reduce(UInt16(0x3692)) { checksum, byte in
            crc16X25Step(checksum, byte: byte)
        }
    }

    private static func crc8Maxim(_ value: UInt8) -> UInt8 {
        var checksum = value
        for _ in 0 ..< 8 {
            if checksum & 0x01 == 0x01 {
                checksum = (checksum >> 1) ^ 0x8C
            } else {
                checksum >>= 1
            }
        }
        return checksum
    }

    private static func crc16X25Step(_ checksum: UInt16, byte: UInt8) -> UInt16 {
        var value = checksum ^ UInt16(byte)
        for _ in 0 ..< 8 {
            if value & 0x0001 == 0x0001 {
                value = (value >> 1) ^ 0x8408
            } else {
                value >>= 1
            }
        }
        return value
    }
}

private extension Data {
    func byte(at offset: Int) -> UInt8? {
        guard offset >= 0, offset < count else { return nil }
        return self[index(startIndex, offsetBy: offset)]
    }

    func littleEndianUInt16(at offset: Int) -> UInt16? {
        guard let low = byte(at: offset), let high = byte(at: offset + 1) else { return nil }
        return UInt16(low) | (UInt16(high) << 8)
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
}

// One explicit, bounded DUML wake experiment. Only the R SDK can confirm readiness.
struct DJIActionWakeProbe {
    enum Phase: Equatable { case idle, pairing, approval, wake, finished }
    enum Channel { case fff4, fff5 }
    enum Completion { case handoff, pairingRejected }
    struct Step {
        var writes: [Data] = []
        var log: String? = nil
        var completion: Completion?
    }

    private(set) var phase: Phase = .idle
    private var partialFrames: [Channel: (bytes: Data, replyPhase: Phase?)] = [:]
    private var queuedRequest: Data?

    // Approval belongs to this installation. Keep the same ID across cameras
    // and attempts so retries don't consume more pairing slots.
    static func pairingIdentifier(in defaults: UserDefaults = .standard) -> String {
        let key = "djiActionWakePairingID.v1"
        if let saved = defaults.string(forKey: key), saved.utf8.count == 32, saved.allSatisfy(\.isHexDigit) {
            return saved
        }
        let identifier = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        defaults.set(identifier, forKey: key)
        return identifier
    }

    mutating func begin(pairingIdentifier: String) -> Step {
        guard phase == .idle else { return Step() }
        phase = .pairing
        let pairing = command(DJINanoProtocol.pairingCommand(identifier: pairingIdentifier), sequence: 0x8092)
        queuedRequest = pairing
        return Step(writes: [command(DJINanoProtocol.sessionOpenCommand, sequence: 0x802B), pairing],
                    log: "DUML session open and pairing queued")
    }

    // The paced BLE queue can stall between session open and pairing, or
    // between keepalive and wake. Only the matching write opens its reply window.
    mutating func didWrite(_ packet: Data) {
        if packet == queuedRequest { queuedRequest = nil }
    }

    mutating func receive(_ data: Data, on channel: Channel = .fff4) -> Step {
        guard phase != .idle, phase != .finished else { return Step() }
        // Independent notification streams share the same exchange state.
        let partial = partialFrames.removeValue(forKey: channel)
        var buffer = partial?.bytes ?? Data()
        buffer.append(data)
        if buffer.count > 4096 { return Step(log: "DUML receive buffer exceeded limit") }
        // A response must have started after its request was written. Keep
        // that decision with a fragment across writes and phase changes.
        let incomingPhase = queuedRequest == nil ? phase : nil
        var replyPhase = partial?.replyPhase
        var result = Step()
        while let start = buffer.firstIndex(of: 0x55) {
            buffer.removeSubrange(buffer.startIndex..<start)
            if buffer.count <= data.count { replyPhase = incomingPhase }
            guard buffer.count >= 4 else { break }
            guard let length = DJINanoProtocol.frameLength(in: buffer) else {
                buffer.removeFirst()
                continue
            }
            guard buffer.count >= length else { break }
            let frame = Data(buffer.prefix(length))
            guard DJINanoProtocol.isValidFrame(frame) else {
                buffer.removeFirst()
                continue
            }
            buffer.removeFirst(length)
            let step = handle(frame, replyPhase: replyPhase)
            if step.completion != nil { return step }
            result.writes += step.writes
            if let log = step.log { result.log = log }
        }
        if buffer.first == 0x55 { partialFrames[channel] = (buffer, replyPhase) }
        return result
    }

    mutating func finish(_ reason: String, completion: Completion = .handoff) -> Step {
        guard phase != .finished else { return Step() }
        phase = .finished
        partialFrames.removeAll()
        queuedRequest = nil
        return Step(log: reason, completion: completion)
    }

    private func command(_ command: DJINanoProtocol.Command, sequence: UInt16) -> Data {
        DJINanoProtocol.frame(sequenceNumber: sequence, destination: command.destination,
                              commandSet: command.commandSet, commandID: command.commandID,
                              payload: command.payload)
    }

    private mutating func wake() -> Step {
        phase = .wake
        let wake = command(DJINanoProtocol.wakeCommand, sequence: 0x8053)
        queuedRequest = wake
        return Step(writes: [command(DJINanoProtocol.keepAliveCommand, sequence: 0x802B), wake],
                    log: "DUML pairing accepted; wake queued once")
    }

    private mutating func handle(_ frame: Data, replyPhase: Phase?) -> Step {
        let bytes = Array(frame)
        let sender = bytes[4], receiver = bytes[5], flags = bytes[8]
        let sequence = UInt16(bytes[6]) << 8 | UInt16(bytes[7])
        let set = bytes[9], id = bytes[10]
        let payload = Data(bytes[11 ..< bytes.count - 2])
        guard receiver == DJINanoProtocol.appAddress else { return Step() }
        let response = flags & 0x80 != 0
        if response, replyPhase != phase { return Step() }
        if phase == .pairing, response, sender == DJINanoProtocol.wifiAddress,
           set == 0x07, id == 0x45, sequence == 0x8092 {
            guard let result = payload.first else { return finish("DUML pairing response unsupported") }
            guard result == 0 else { return finish("DUML pairing rejected", completion: .pairingRejected) }
            switch DJINanoProtocol.pairingStatus(fromSetPairingResponse: payload) {
            case .alreadyPaired: return wake()
            case .approvalRequired:
                phase = .approval
                return Step(log: "DUML pairing needs on-camera MCAM approval")
            default: return finish("DUML pairing response unsupported")
            }
        }
        if !response, flags & 0x40 != 0 {
            if phase == .approval, sender == DJINanoProtocol.wifiAddress, set == 0x07, id == 0x46 {
                guard payload.first == 1 else {
                    return finish("DUML pairing approval denied", completion: .pairingRejected)
                }
                let ack = acknowledge(frame, payload: payload)
                var step = wake()
                step.writes.insert(ack, at: 0)
                return step
            }
            if set == 0x00, id == 0x81 {
                return Step(writes: [acknowledge(frame, payload: DJINanoProtocol.appDeviceInfo)])
            }
        }
        if phase == .wake, response, sender == DJINanoProtocol.systemAddress,
           set == 0x53, id == 0x10, sequence == 0x8053 {
            let hex = payload.map { String(format: "%02X", $0) }.joined(separator: " ")
            return finish("DUML wake response: \(hex) (not proof of awake)")
        }
        return Step()
    }

    private func acknowledge(_ frame: Data, payload: Data) -> Data {
        let b = Array(frame)
        return DJINanoProtocol.frame(sequenceNumber: UInt16(b[6]) << 8 | UInt16(b[7]),
                                    source: b[5], destination: b[4], flags: 0xC0,
                                    commandSet: b[9], commandID: b[10], payload: payload)
    }
}
