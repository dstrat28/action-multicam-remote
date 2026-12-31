import CoreBluetooth
import Foundation

@main
@MainActor
enum DJIStopFeedbackRegression {
    static func main() async {
        checkRSDKRecordingAfterVerificationBurst()
        for scenario in WakeScenario.allCases {
            await checkExperimentalActionWakeHandoff(scenario)
        }
        await checkExperimentalWakeSetupFailures()
        let peripheral = CBPeripheral()
        let characteristic = CBCharacteristic(uuid: CBUUID(string: "FFF1"), properties: [.writeWithoutResponse, .notify])
        let service = CBService(uuid: CBUUID(string: "FFF0"), characteristics: [characteristic])
        var updates: [CameraStatusUpdate] = []
        let client = DJIExperimentalBLEClient(
            cameraID: UUID(), cameraName: "Osmo Nano", cameraModel: .djiOsmoNano,
            peripheral: peripheral, onStatus: { _, _, _ in },
            onCameraStatus: { _, update in updates.append(update) },
            onProtocolActivity: { _ in }, onNanoPairingStatus: { _, _ in },
            hasConfirmedAwakeNanoAdvertisement: true, onLog: { _ in },
            onPairingRejected: { _, _ in preconditionFailure("Nano Stop must not reject pairing") }
        )
        client.peripheral(peripheral, didDiscoverCharacteristicsFor: service, error: nil)

        func receive(_ data: Data) {
            characteristic.value = data
            client.peripheral(peripheral, didUpdateValueFor: characteristic, error: nil)
        }
        func status(recording: Bool) -> Data {
            var payload = Data(repeating: 0, count: 60)
            payload[0] = recording ? 0x40 : 0
            payload[4] = 0x01
            payload[57] = 0x01
            return DJINanoProtocol.frame(sequenceNumber: 100, source: 0x01, destination: 0x02,
                flags: 0, commandSet: 0x02, commandID: 0x80, payload: payload)
        }
        func acknowledge(_ packet: Data) {
            let sequence = UInt16(packet[6]) << 8 | UInt16(packet[7])
            receive(DJINanoProtocol.frame(sequenceNumber: sequence, source: packet[5], destination: packet[4],
                flags: 0x80, commandSet: packet[9], commandID: packet[10], payload: Data([0])))
        }

        let beforeStart = peripheral.writes.count
        precondition(client.send(.startRecording).status == .sent)
        let startPacket = peripheral.writes[beforeStart].data
        receive(status(recording: false))
        precondition(updates.last?.canClearActiveRecording == false,
            "Keep the stale-stopped guard until the user requests Stop")
        receive(status(recording: true))
        precondition(updates.last?.recordingState == .recording)
        let beforeStop = peripheral.writes.count
        precondition(client.send(.stopRecording).status == .sent)
        let stopPackets = peripheral.writes.dropFirst(beforeStop).map(\.data)
        precondition(!stopPackets.isEmpty)
        updates.removeAll()
        acknowledge(startPacket)

        // Each successful burst ACK accepts the command; the camera may still
        // be recording or finishing its file. None may publish Stopped.
        for packet in stopPackets {
            acknowledge(packet)
        }
        precondition(!updates.contains { $0.recordingState == .stopped },
            "A Nano Stop ACK must not claim the camera has finished stopping")
        receive(status(recording: true))
        precondition(updates.last?.recordingState == .recording)
        receive(status(recording: false))
        precondition(updates.last?.recordingState == .stopped)
        precondition(updates.last?.canClearActiveRecording == true,
            "An explicit Stop must release the prior Start's stale-stopped guard")
        var capacity = Data(repeating: 0, count: 60)
        capacity[4] = 1; capacity[6] = 0x10; capacity[10] = 0x08; capacity[57] = 1
        func pollReply(_ payload: Data, source: UInt8 = 1, result: UInt8 = 0) -> Data {
            DJINanoProtocol.frame(sequenceNumber: 101, source: source, destination: 2,
                flags: 0x80, commandSet: 2, commandID: 0x70, payload: Data([result]) + payload)
        }
        updates.removeAll()
        receive(pollReply(capacity))
        precondition(updates.last?.recordingState == nil,
            "Nano poll replies may refresh metadata but must not confirm capture")
        precondition(updates.last?.currentMode == nil)
        precondition(updates.last?.telemetry?.storageVolumes?.first?.location == .internalStorage)
        precondition(updates.last?.telemetry?.storageFreeMB == 2048)
        let countBeforeUnrelated = updates.count
        receive(pollReply(capacity, source: 2))
        receive(pollReply(capacity, result: 1))
        precondition(updates.count == countBeforeUnrelated)
        for total in [UInt32.max, 1000] {
            var invalid = capacity
            for offset in 0..<4 { invalid[5 + offset] = UInt8(truncatingIfNeeded: total >> (offset * 8)) }
            receive(pollReply(invalid))
            precondition(updates.last?.telemetry?.storageFreeMB == nil)
            precondition(updates.last?.telemetry?.storageVolumes == [])
        }
        capacity[9] = 0; capacity[10] = 0; capacity[11] = 0; capacity[12] = 0
        receive(pollReply(capacity))
        precondition(updates.last?.telemetry?.storageFreeMB == 0)
        var compact = Data(repeating: 0, count: 34)
        compact[20] = 87
        receive(pollReply(compact))
        precondition(updates.last?.telemetry?.batteryPercent == 87)
        precondition(updates.last?.telemetry?.storageVolumes == nil,
            "Compact battery replies must preserve the independently reported internal volume")
        precondition(updates.last?.recordingState == nil && updates.last?.currentMode == nil)
        compact[20] = 255
        receive(pollReply(compact))
        precondition(updates.last?.telemetry?.batteryPercent == nil)
        client.didDisconnect(error: nil)
        await checkNanoPolling()
        await checkPairingRejection()
        print("DJI checks passed: Action wake, R SDK verification backlog, Nano Stop confirmation, and pairing rejection.")
    }

    private enum WakeScenario: CaseIterable {
        case normal, blockedWrites, interleavedNotifications, coalescedStatus, splitStatus
    }

    private static func checkExperimentalActionWakeHandoff(_ scenario: WakeScenario) async {
        let peripheral = CBPeripheral()
        peripheral.maximumLength = scenario == .normal ? 51 : 128
        let notify = CBCharacteristic(uuid: CBUUID(string: "FFF4"), properties: [.notify, .write])
        let writer = CBCharacteristic(uuid: CBUUID(string: "FFF5"), properties: [.notify, .writeWithoutResponse])
        let unrelated = CBCharacteristic(uuid: CBUUID(string: "FFF6"), properties: [.notify])
        let service = CBService(uuid: CBUUID(string: "FFF0"), characteristics: [notify, writer, unrelated])
        var states: [CameraConnectionState] = []
        var logs: [String] = []
        var firstWrite: ContinuousClock.Instant?
        let client = DJIExperimentalBLEClient(cameraID: UUID(), cameraName: "Osmo Action 6",
            cameraModel: .djiOsmoAction6, peripheral: peripheral,
            onStatus: { _, state, _ in states.append(state) },
            onCameraStatus: { _, _ in }, onProtocolActivity: { _ in }, onNanoPairingStatus: { _, _ in },
            hasConfirmedAwakeNanoAdvertisement: false, onLog: { message in
                logs.append(message)
                if firstWrite == nil, peripheral.writes.last?.characteristic === writer { firstWrite = .now }
            },
            experimentalActionWake: true,
            onPairingRejected: { _, _ in preconditionFailure("Unexpected rejection") })
        func receive(_ packet: Data, on characteristic: CBCharacteristic? = nil) {
            let channel = characteristic ?? notify
            channel.value = packet
            client.peripheral(peripheral, didUpdateValueFor: channel, error: nil)
        }
        func resumeWrites() {
            peripheral.canSendWriteWithoutResponse = true
            client.peripheralIsReady(toSendWriteWithoutResponse: peripheral)
        }
        func waitForPacedWrites(_ count: Int) async {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while peripheral.writes.count < count, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            precondition(peripheral.writes.count == count)
        }
        client.didConnect()
        client.peripheral(peripheral, didDiscoverCharacteristicsFor: service, error: nil)
        precondition(!unrelated.isNotifying, "Try Wake only subscribes to FFF4 and FFF5")
        precondition(peripheral.writes.count == 1 && peripheral.writes[0].data == Data([1, 0]))
        let initialized = ContinuousClock.now
        client.peripheral(peripheral, didWriteValueFor: notify, error: nil)
        client.peripheral(peripheral, didUpdateNotificationStateFor: writer, error: nil)
        await waitForPacedWrites(3)
        precondition(initialized.duration(to: firstWrite!) >= .milliseconds(200))
        precondition(peripheral.writes.dropFirst().allSatisfy { $0.data.first == 0x55 })
        let identifier = peripheral.writes[2].data[12..<44].map { String(format: "%02X", $0) }.joined(separator: " ")
        precondition(logs.contains { $0.contains("SetPairingPIN (redacted)") })
        precondition(!logs.contains { $0.contains(identifier) })
        precondition(client.send(.startRecording).status == .skipped)
        let pairReply = DJINanoProtocol.frame(sequenceNumber: 0x8092, source: 0x07, destination: 0x02,
            flags: 0xC0, commandSet: 0x07, commandID: 0x45, payload: Data([0, 1]))
        let wakeReply = DJINanoProtocol.frame(sequenceNumber: 0x8053, source: 0x1C, destination: 0x02,
            flags: 0x80, commandSet: 0x53, commandID: 0x10, payload: Data([1, 0, 0, 0]))
        if scenario == .interleavedNotifications {
            receive(pairReply.prefix(8))
            receive(DJINanoProtocol.frame(sequenceNumber: 123, source: 0x48, destination: 0x02,
                flags: 0x40, commandSet: 0, commandID: 0x81, payload: Data([1])), on: writer)
            receive(pairReply.dropFirst(8))
            await waitForPacedWrites(6)
            precondition(peripheral.writes[3].data[10] == 0x81, "Answer FFF5 without losing the FFF4 fragment")
        } else {
            if scenario == .blockedWrites { peripheral.canSendWriteWithoutResponse = false }
            receive(pairReply)
            if scenario == .blockedWrites {
                receive(wakeReply)
                precondition(!logs.contains { $0.contains("DUML wake response") }, "No reply before the wake write")
                resumeWrites()
            }
            await waitForPacedWrites(5)
        }
        let handoffIndex = peripheral.writes.count
        precondition(peripheral.writes.last?.data[9] == 0x53)
        receive(wakeReply)
        precondition(peripheral.writes.last?.data.first == 0xAA)
        precondition(!states.contains(.connected), "DUML wake ACK must not enable controls")
        precondition(client.send(.startRecording).status == .skipped)
        let verification = """
            aa 33 00 02 00 00 00 00 01 00 98 2f 00 19 55 ff 00 00 00 00 00 00 00 00 00 00
            00 00 00 00 00 00 00 00 00 00 00 00 00 00 02 00 00 00 00 00 00 a0 79 a5 fa
            """
        let verify = Data(verification.split(whereSeparator: \.isWhitespace).map { UInt8($0, radix: 16)! })
        func checksum<T: FixedWidthInteger>(_ packet: Data, polynomial: T) -> T {
            var value: T = 0x3AA3
            for byte in packet {
                value ^= T(byte)
                for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 1 ? polynomial : 0) }
            }
            return value.littleEndian
        }
        var frame = Data([0xAA, 56, 0, 0x02, 0, 0, 0, 0, 2, 0])
        let header = checksum(frame, polynomial: UInt16(0xA001))
        frame.append(contentsOf: withUnsafeBytes(of: header, Array.init))
        frame.append(contentsOf: [0x1D, 0x02])
        var payload = Data(repeating: 0, count: 38)
        payload[0] = 1; payload[1] = 1; payload[28] = 0
        frame.append(payload)
        let crc = checksum(frame, polynomial: UInt32(0xEDB88320))
        frame.append(contentsOf: withUnsafeBytes(of: crc, Array.init))
        switch scenario {
        case .normal:
            receive(verify)
        case .interleavedNotifications:
            receive(verify.prefix(19))
            receive(wakeReply) // A late DUML duplicate must not corrupt R SDK reassembly.
            receive(verify.dropFirst(19))
        case .coalescedStatus:
            receive(verify + frame)
        case .splitStatus:
            receive(verify + frame.prefix(20))
            // One notification ends the stale report and starts a fresh one.
            receive(frame.dropFirst(20) + frame.prefix(8))
        case .blockedWrites:
            peripheral.canSendWriteWithoutResponse = false
            receive(verify)
            receive(frame)
            precondition(!states.contains(.connected), "Queued verification cannot authorize an awake report")
            precondition(client.send(.startRecording).status == .skipped)
            receive(frame.prefix(20))
            resumeWrites()
            receive(frame.dropFirst(20))
            precondition(peripheral.writes.dropFirst(handoffIndex).map { $0.data[13] } == [0x19, 0x19, 0x05])
        }
        precondition(!states.contains(.connected), "An awake report begun before verification is stale in \(scenario)")
        precondition(client.send(.startRecording).status == .skipped, "Require a fresh status after verification")
        if scenario != .splitStatus { receive(frame.prefix(8)) }
        receive(frame.dropFirst(8))
        precondition(states.last == .connected)
        let otherService = CBService(uuid: CBUUID(string: "180F"), characteristics: [])
        client.peripheral(peripheral, didDiscoverCharacteristicsFor: otherService, error: nil)
        client.peripheral(peripheral, didDiscoverCharacteristicsFor: service, error: nil)
        client.peripheral(peripheral, didDiscoverServices: NSError(domain: "late", code: 1))
        receive(frame)
        precondition(states.last == .connected, "Late discovery must not return a ready camera to connecting")
        precondition(client.send(.startRecording).status == .sent)
        precondition(peripheral.writes.last?.data.first == 0xAA && peripheral.writes.last?.data[13] == 0x03)
        precondition(peripheral.writes.dropFirst(handoffIndex).allSatisfy { $0.data.first == 0xAA },
                     "All writes after wake must use R SDK only")
        precondition(peripheral.writes.allSatisfy { $0.data.count <= peripheral.maximumLength })
        client.didDisconnect(error: nil)
    }

    private static func checkExperimentalWakeSetupFailures() async {
        enum Scenario: CaseIterable {
            case unsupported, writeFailure, cancelWhileSettling, cancelWhileBlocked, shortPairing, shortHandoff
            case limitChangedWhileQueued
        }
        for scenario in Scenario.allCases {
            let peripheral = CBPeripheral()
            peripheral.maximumLength = scenario == .shortPairing || scenario == .shortHandoff ? 20 : 128
            let notify = CBCharacteristic(uuid: DJIRSDKBLEUUID.notifyCharacteristic,
                properties: [.unsupported, .shortHandoff, .limitChangedWhileQueued].contains(scenario)
                    ? [.notify] : [.notify, .write])
            let writer = CBCharacteristic(uuid: DJIRSDKBLEUUID.writeCharacteristic, properties: [.notify, .writeWithoutResponse])
            let service = CBService(uuid: DJIRSDKBLEUUID.service, characteristics: [notify, writer])
            var failures: [String] = []
            let client = DJIExperimentalBLEClient(cameraID: UUID(), cameraName: "Osmo Action 5 Pro",
                cameraModel: .djiOsmoAction5Pro, peripheral: peripheral, onStatus: { _, state, _ in
                    if case let .failed(message) = state { failures.append(message) }
                },
                onCameraStatus: { _, _ in }, onProtocolActivity: { _ in }, onNanoPairingStatus: { _, _ in },
                hasConfirmedAwakeNanoAdvertisement: false, onLog: { _ in }, experimentalActionWake: true,
                onPairingRejected: { _, _ in preconditionFailure("Unexpected rejection") })
            if scenario == .limitChangedWhileQueued { peripheral.canSendWriteWithoutResponse = false }
            client.didConnect()
            client.peripheral(peripheral, didDiscoverCharacteristicsFor: service, error: nil)
            switch scenario {
            case .unsupported, .shortHandoff: break
            case .limitChangedWhileQueued:
                precondition(failures.isEmpty && peripheral.writes.isEmpty)
                peripheral.maximumLength = 20
                peripheral.canSendWriteWithoutResponse = true
                client.peripheralIsReady(toSendWriteWithoutResponse: peripheral)
            case .shortPairing:
                client.peripheral(peripheral, didWriteValueFor: notify, error: nil)
            case .writeFailure:
                client.peripheral(peripheral, didWriteValueFor: notify, error: NSError(domain: "test", code: 1))
            case .cancelWhileSettling, .cancelWhileBlocked:
                peripheral.canSendWriteWithoutResponse = false
                client.peripheral(peripheral, didWriteValueFor: notify, error: nil)
                if scenario == .cancelWhileBlocked { try? await Task.sleep(for: .milliseconds(300)) }
                client.cancelExperimentalActionWake()
                peripheral.canSendWriteWithoutResponse = true
                client.peripheralIsReady(toSendWriteWithoutResponse: peripheral)
            }
            // A late setup callback must never restart the experiment.
            client.peripheral(peripheral, didWriteValueFor: notify, error: nil)
            try? await Task.sleep(for: .milliseconds(300))
            let writes = peripheral.writes.filter { $0.characteristic === writer }
            switch scenario {
            case .unsupported, .writeFailure:
                precondition(writes.count == 1 && writes[0].data.first == 0xAA, "Skip DUML and return to R SDK")
            case .cancelWhileSettling, .cancelWhileBlocked:
                precondition(writes.isEmpty, "Cancellation must discard pending work without handoff")
            case .shortPairing, .shortHandoff, .limitChangedWhileQueued:
                client.peripheralIsReady(toSendWriteWithoutResponse: peripheral)
                precondition(peripheral.writes.allSatisfy { $0.characteristic !== writer },
                             "An undersized link must not start a partial exchange")
                precondition(failures.count == 1 && failures[0].contains("20") && failures[0].contains("51"))
            }
            precondition(client.send(.startRecording).status == .skipped)
            client.didDisconnect(error: nil)
        }
    }

    private static func checkRSDKRecordingAfterVerificationBurst() {
        let peripheral = CBPeripheral()
        let notify = CBCharacteristic(uuid: CBUUID(string: "FFF4"), properties: [.notify])
        let writer = CBCharacteristic(uuid: CBUUID(string: "FFF5"), properties: [.writeWithoutResponse])
        let unrelated = CBCharacteristic(uuid: CBUUID(string: "FFF6"), properties: [.notify])
        let service = CBService(uuid: CBUUID(string: "FFF0"), characteristics: [notify, writer, unrelated])
        let client = DJIExperimentalBLEClient(cameraID: UUID(), cameraName: "Osmo Action 6",
            cameraModel: .djiOsmoAction6, peripheral: peripheral, onStatus: { _, _, _ in },
            onCameraStatus: { _, _ in }, onProtocolActivity: { _ in }, onNanoPairingStatus: { _, _ in },
            hasConfirmedAwakeNanoAdvertisement: false, onLog: { _ in },
            onPairingRejected: { _, _ in preconditionFailure("Unexpected verification rejection") })
        client.peripheral(peripheral, didDiscoverCharacteristicsFor: service, error: nil)
        precondition(unrelated.isNotifying, "Normal R SDK discovery must retain existing subscriptions")

        func receive(_ packet: Data) {
            notify.value = packet
            client.peripheral(peripheral, didUpdateValueFor: notify, error: nil)
        }
        func receiveHex(_ hex: String) {
            receive(Data(hex.split(whereSeparator: \.isWhitespace).map { UInt8($0, radix: 16)! }))
        }
        func subscriptionSequence() -> UInt16 {
            let request = peripheral.writes.last { $0.data[12] == 0x1D && $0.data[13] == 0x05 }!.data
            return UInt16(request[8]) | UInt16(request[9]) << 8
        }
        func receiveSubscriptionAcknowledgement(sequence: UInt16, resultCode: UInt8) {
            func checksum<T: FixedWidthInteger>(_ packet: Data, polynomial: T) -> T {
                var value: T = 0x3AA3
                for byte in packet {
                    value ^= T(byte)
                    for _ in 0..<8 {
                        value = (value >> 1) ^ (value & 1 == 1 ? polynomial : 0)
                    }
                }
                return value.littleEndian
            }
            var frame = Data([0xAA, 0x13, 0, 0x20, 0, 0, 0, 0,
                UInt8(truncatingIfNeeded: sequence), UInt8(sequence >> 8)])
            let header = checksum(frame, polynomial: UInt16(0xA001))
            frame.append(contentsOf: withUnsafeBytes(of: header, Array.init))
            frame.append(contentsOf: [0x1D, 0x05, resultCode])
            let packet = checksum(frame, polynomial: UInt32(0xEDB88320))
            frame.append(contentsOf: withUnsafeBytes(of: packet, Array.init))
            receive(frame)
        }
        let verification = """
            aa 33 00 02 00 00 00 00 01 00 98 2f 00 19 55 ff 00 00 00 00 00 00 00 00 00 00
            00 00 00 00 00 00 00 00 00 00 00 00 00 00 02 00 00 00 00 00 00 a0 79 a5 fa
            """
        let repeatVerification = """
            aa 33 00 02 00 00 00 00 02 00 98 df 00 19 55 ff 00 00 00 00 00 00 00 00 00 00
            00 00 00 00 00 00 00 00 00 00 00 00 00 00 02 00 00 00 00 00 00 e8 4b a4 85
            """

        receiveHex(verification)
        precondition(peripheral.writes.suffix(2).map { $0.data[13] } == [0x19, 0x05],
            "Verification must respond and subscribe to camera status")
        let firstSequence = subscriptionSequence()

        peripheral.canSendWriteWithoutResponse = false
        receiveHex(repeatVerification)
        receiveSubscriptionAcknowledgement(sequence: firstSequence &+ 1, resultCode: 0)
        receiveSubscriptionAcknowledgement(sequence: firstSequence, resultCode: 1)
        peripheral.canSendWriteWithoutResponse = true
        client.peripheralIsReady(toSendWriteWithoutResponse: peripheral)
        precondition(peripheral.writes.last?.data[13] == 0x19,
            "Mismatched and rejected acknowledgements must preserve queued verification responses")

        precondition(client.send(.keepAlive).status == .sent)
        let activeSequence = subscriptionSequence()
        precondition(activeSequence != firstSequence)

        peripheral.canSendWriteWithoutResponse = false
        for _ in 0..<20 { receiveHex(repeatVerification) }
        receiveSubscriptionAcknowledgement(sequence: activeSequence, resultCode: 0)
        let writesBeforeStart = peripheral.writes.count
        precondition(client.send(.startRecording).status == .sent)
        precondition(peripheral.writes.count == writesBeforeStart)
        peripheral.canSendWriteWithoutResponse = true
        client.peripheralIsReady(toSendWriteWithoutResponse: peripheral)
        let newWrites = peripheral.writes.dropFirst(writesBeforeStart)
        precondition(newWrites.map { $0.data[13] } == [0x03],
            "A confirmed subscription must clear obsolete verification writes so Start sends next")
        client.didDisconnect(error: nil)
    }

    private static func checkNanoPolling() async {
        let peripheral = CBPeripheral()
        let notify = CBCharacteristic(uuid: CBUUID(string: "FFF4"), properties: [.notify])
        let writer = CBCharacteristic(uuid: CBUUID(string: "FFF5"), properties: [.writeWithoutResponse])
        let service = CBService(uuid: CBUUID(string: "FFF0"), characteristics: [notify, writer])
        var clock: TimeInterval = 100
        var activityCount = 0
        var updates: [CameraStatusUpdate] = []
        let client = DJIExperimentalBLEClient(cameraID: UUID(), cameraName: "Osmo Nano",
            cameraModel: .djiOsmoNano, peripheral: peripheral, onStatus: { _, _, _ in },
            onCameraStatus: { _, update in updates.append(update) }, onProtocolActivity: { _ in activityCount += 1 },
            onNanoPairingStatus: { _, _ in }, hasConfirmedAwakeNanoAdvertisement: true, onLog: { _ in },
            onPairingRejected: { _, _ in preconditionFailure("Unexpected rejection") }, metadataTime: { clock })
        client.peripheral(peripheral, didDiscoverCharacteristicsFor: service, error: nil)
        var payload = Data(repeating: 0, count: 60)
        payload[0] = 0x40; payload[4] = 1; payload[57] = 1
        func receiveState() {
            notify.value = DJINanoProtocol.frame(sequenceNumber: 100, source: 1, destination: 2,
                flags: 0, commandSet: 2, commandID: 0x80, payload: payload)
            client.peripheral(peripheral, didUpdateValueFor: notify, error: nil)
        }
        func polls() -> Int { peripheral.writes.filter { $0.data[9] == 2 && $0.data[10] == 0x70 }.count }
        func heartbeats() -> Int {
            let keepAlive = DJINanoProtocol.keepAliveCommand
            return peripheral.writes.filter { $0.data[9] == keepAlive.commandSet && $0.data[10] == keepAlive.commandID }.count
        }
        // A session heartbeat is valid DUML activity, but does not establish
        // camera readiness. Lost startup probes must still be retried.
        notify.value = DJINanoProtocol.frame(sequenceNumber: 99, source: DJINanoProtocol.sessionAddress,
            destination: 2, flags: 0x80, commandSet: 0, commandID: 0x2B, payload: Data([0]))
        client.peripheral(peripheral, didUpdateValueFor: notify, error: nil)
        try? await Task.sleep(for: .seconds(3.5))
        precondition(polls() >= 2, "Nano startup polling must retry before protocol readiness")
        receiveState()
        try? await Task.sleep(for: .seconds(3.5))
        let firstPolls = polls()
        let firstHeartbeats = heartbeats()
        precondition(firstPolls >= 1 && firstHeartbeats >= 2)
        try? await Task.sleep(for: .seconds(2.6))
        precondition(polls() == firstPolls, "Metadata must not poll on every 2.5-second tick")
        precondition(heartbeats() > firstHeartbeats, "One-second keepalives must continue independently")

        // Queue metadata behind ATT backpressure, then supersede it with Stop.
        peripheral.canSendWriteWithoutResponse = false
        clock = 130
        try? await Task.sleep(for: .seconds(2.6))
        precondition(client.send(.stopRecording).status == .sent)
        peripheral.canSendWriteWithoutResponse = true
        client.peripheralIsReady(toSendWriteWithoutResponse: peripheral)
        try? await Task.sleep(for: .seconds(1.8))
        precondition(polls() == firstPolls, "Capture must discard queued optional polls")
        clock = 144
        try? await Task.sleep(for: .seconds(2.6))
        precondition(polls() == firstPolls)
        let activityBefore = activityCount
        receiveState()
        precondition(activityCount > activityBefore && updates.last?.recordingState == .recording,
            "Live capture and health notifications must continue during the metadata pause")
        // A later mode command has a shorter metadata window. It must not
        // shorten the still-active Stop confirmation window (155 + 15).
        clock = 155
        precondition(client.send(.stopRecording).status == .sent)
        clock = 156
        precondition(client.send(.setMode(.photo)).status == .sent)
        clock = 162
        try? await Task.sleep(for: .seconds(2.6))
        precondition(polls() == firstPolls,
            "A mode command must not shorten the pending Stop metadata pause")
        clock = 170
        try? await Task.sleep(for: .seconds(2.8))
        precondition(polls() == firstPolls + 1,
            "Metadata must resume after its bounded capture window without confirming capture")
        client.didDisconnect(error: nil)
    }

    private static func checkPairingRejection() async {
        // Standard R SDK verification request: verifyMode 2, verifyData 1
        // (declined), including the protocol's header and packet checksums.
        let packet = "aa 30 00 02 00 00 00 00 01 00 8c df 00 19 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 02 01 00 00 e0 af 0b de"
        for retired in [false, true] {
            let events = CameraClientEventSession()
            let peripheral = CBPeripheral()
            let notify = CBCharacteristic(uuid: CBUUID(string: "FFF4"), properties: [.notify])
            peripheral.services = [CBService(uuid: CBUUID(string: "FFF0"), characteristics: [notify])]
            var receivedRejections = 0
            var genericStatuses = 0
            var failureMessages: [String] = []
            var disconnects = 0
            let client = DJIExperimentalBLEClient(cameraID: UUID(), cameraName: "DJI", cameraModel: .djiRSDKCamera,
                peripheral: peripheral, onStatus: { _, _, _ in genericStatuses += 1 },
                onCameraStatus: { _, _ in }, onProtocolActivity: { _ in }, onNanoPairingStatus: { _, _ in },
                hasConfirmedAwakeNanoAdvertisement: true, onLog: { _ in },
                onPairingRejected: { _, message in
                    receivedRejections += 1
                    events.deliverStatus(.failed(message), apply: {
                        failureMessages.append(message)
                        events.invalidate() // Applying terminal status retires its own session.
                    }, onFailure: { disconnects += 1 })
                })
            notify.value = Data(packet.split(separator: " ").map { UInt8($0, radix: 16)! })
            client.peripheral(peripheral, didUpdateValueFor: notify, error: nil)
            precondition(receivedRejections == 1 && genericStatuses == 0,
                "Rejection must be one terminal event, not separately queued rejection and failure callbacks")
            if retired { events.invalidate() }

            let replacement = CameraClientEventSession()
            var replacementReady = false
            replacement.deliver { replacementReady = true }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while (!replacementReady || (!retired && disconnects == 0)), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(1))
            }
            precondition(replacementReady)
            if retired {
                precondition(failureMessages.isEmpty && disconnects == 0,
                    "A replaced client's rejection must neither change status nor disconnect its successor")
            } else {
                precondition(failureMessages == ["Connection declined on the DJI camera. Tap Pair to try again."]
                    && disconnects == 1,
                    "Current rejection must preserve its failure reason and teardown after retiring the session")
            }
            client.didDisconnect(error: nil)
        }
    }
}
