import CoreBluetooth
import Foundation

@main
enum Insta360RemoteServiceRegression {
    private static let companionUUID = CBUUID(string: "0000D0FF-3C17-D293-8E48-14FE2E4DA212")

    static func main() {
        checkSubscriptionLifecycle()
        checkGoUltra()
        checkGoUltraPeers()
        checkTwoGoUltras()
        checkProvisionalShutterState()
        checkUnidentifiedDeparture()
        checkOverlappingSubscriptions()
        checkUpdatedCameraName()
        let remote = Insta360RemoteService()
        let cameraID = UUID()
        var active: [UUID] = []
        var connected: [UUID] = []
        var statuses: [CameraStatusUpdate] = []
        var completions: [CameraCommandResult] = []
        remote.onEvent = { event in
            switch event {
            case .cameraSessionActive(let id): active.append(id)
            case .cameraConnected(let id): connected.append(id)
            case .cameraStatus(_, let status): statuses.append(status)
            case .commandCompleted(let result): completions.append(result)
            default: break
            }
        }
        remote.requestConnection(cameraID: cameraID, cameraName: "X3 ABC123")
        let manager = CBPeripheralManager.instances.last!
        precondition(manager.services.count == 2 && manager.advertisements.isEmpty)
        let commandService = manager.services.first { $0.uuid == CBUUID(string: "CE80") }!
        let companion = manager.services.first { $0.uuid == companionUUID }!
        precondition(companion.characteristics?.count == 9)
        let write = commandService.characteristics!.first { $0.uuid == CBUUID(string: "CE81") }!
        let notify = commandService.characteristics!.first { $0.uuid == CBUUID(string: "CE82") }!
        precondition(notify.properties == [.notify], "CoreBluetooth owns the CCCD; no indication or encryption requirement")
        remote.peripheralManager(manager, didAdd: commandService, error: nil)
        precondition(manager.advertisements.isEmpty, "Wait for the complete X3 GATT profile")
        remote.requestConnection(cameraID: cameraID, cameraName: "X3 ABC123")
        precondition(manager.services.count == 2, "Repeated Pair must not duplicate pending services")
        remote.peripheralManager(manager, didAdd: companion, error: nil)
        precondition(manager.isAdvertising)
        precondition((manager.advertisements.last?[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) == [CBUUID(string: "CE80")])

        let central = CBCentral()
        let serial = Data([0xFE, 0xEF, 0xFE, 0x07, 0, 6] + Array("ABC123".utf8))
        let timer = Data([0xFC, 0xEF, 0, 0, 0, 0]) + Data("00:00:01".utf8) + Data(repeating: 0, count: 6)
        func request(_ characteristic: CBCharacteristic, _ value: Data?, offset: Int = 0) -> CBATTRequest {
            CBATTRequest(central: central, characteristic: characteristic, offset: offset, value: value)
        }
        let first = request(write, serial)
        let invalid = request(notify, timer)
        remote.peripheralManager(manager, didReceiveWrite: [first, invalid])
        precondition(manager.responses.count == 1 && manager.responses.last!.request === first)
        precondition(manager.responses.last!.result == .requestNotSupported && active.isEmpty && statuses.isEmpty,
                     "A rejected mixed batch must not assign a camera or apply an earlier status")
        let badOffset = request(write, timer, offset: 1)
        remote.peripheralManager(manager, didReceiveWrite: [first, badOffset])
        precondition(manager.responses.count == 2 && manager.responses.last!.result == .invalidOffset && active.isEmpty)
        remote.peripheralManager(manager, didReceiveWrite: [first, request(write, nil)])
        precondition(manager.responses.count == 3 && active.isEmpty)
        remote.peripheralManager(manager, didReceiveWrite: [])
        precondition(manager.responses.count == 3)

        let status = request(write, timer)
        remote.peripheralManager(manager, didReceiveWrite: [first, status])
        precondition(manager.responses.count == 4 && manager.responses.last!.request === first && manager.responses.last!.result == .success)
        precondition(active == [cameraID] && connected.isEmpty)
        precondition(statuses.last?.recordingState == .recording, "Valid writes in a successful batch are all applied")
        precondition(manager.updates.isEmpty, "No speculative CE82 handshake response")
        precondition(remote.send(.toggleRecording, to: cameraID, cameraName: "X3 ABC123").status == .skipped,
                     "CE81 activity alone cannot enable controls")

        let info = commandService.characteristics!.first { $0.uuid == CBUUID(string: "CE83") }!
        let infoRead = request(info, nil)
        remote.peripheralManager(manager, didReceiveRead: infoRead)
        precondition(infoRead.value == Data([1, 2]))
        let ffd3 = companion.characteristics!.first { $0.uuid == CBUUID(string: "FFD3") }!
        let read = request(ffd3, nil, offset: 1)
        remote.peripheralManager(manager, didReceiveRead: read)
        precondition(read.value == Data([0x90, 0x1E, 0x30]))
        remote.peripheralManager(manager, didReceiveRead: request(ffd3, nil, offset: 5))
        precondition(manager.responses.last!.result == .invalidOffset)
        let companionWrite = companion.characteristics!.first { $0.uuid == CBUUID(string: "FFD1") }!
        let before = manager.responses.count
        remote.peripheralManager(manager, didReceiveWrite: [request(write, serial), request(companionWrite, Data([0]))])
        precondition(manager.responses.count == before + 1 && manager.responses.last!.result == .success)

        remote.peripheralManager(manager, central: central, didSubscribeTo: notify)
        precondition(connected == [cameraID])
        remote.peripheralManager(manager, didReceiveWrite: [request(write, timer)])
        manager.acceptsUpdates = false
        let queuedStop = remote.send(.stopRecording, to: cameraID, cameraName: "X3 ABC123")
        precondition(queuedStop.status == .queued)
        manager.acceptsUpdates = true
        remote.peripheralManagerIsReady(toUpdateSubscribers: manager)
        precondition(manager.updates.count == 1 && manager.updates[0].centrals?.first === central)
        precondition(manager.updates[0].data == Insta360RemoteProtocol.shutterCommand)
        precondition(completions.count == 1 && completions[0].id == queuedStop.id && completions[0].status == .sent,
            "The queued Stop completion must identify when its shutter cooldown starts")
        precondition(remote.send(.startRecording, to: cameraID, cameraName: "X3 ABC123").status == .skipped,
            "A queued Stop must receive its full cooldown after actual transmission")

        // Other models retain CE80 only. Adding X3 must preserve that CE80 and
        // any existing subscribers rather than replacing their service.
        let other = Insta360RemoteService()
        let aceID = UUID(), x3ID = UUID()
        other.requestConnection(cameraID: aceID, cameraName: "Ace Pro 2 DEF456")
        let otherManager = CBPeripheralManager.instances.last!
        precondition(otherManager.services.count == 1)
        let existing = otherManager.services[0]
        other.peripheralManager(otherManager, didAdd: existing, error: nil)
        precondition(otherManager.isAdvertising)
        other.requestConnection(cameraID: x3ID, cameraName: "X3 ABC123")
        precondition(otherManager.services.count == 2 && otherManager.services[0] === existing && !otherManager.isAdvertising)
        other.peripheralManager(otherManager, didAdd: otherManager.services[1], error: nil)
        let otherNotify = existing.characteristics!.first { $0.uuid == CBUUID(string: "CE82") }!
        let x3 = CBCentral(identifier: x3ID), ace = CBCentral()
        for peer in [x3, ace, CBCentral()] {
            other.peripheralManager(otherManager, central: peer, didSubscribeTo: otherNotify)
        }
        precondition(other.send(.startRecording, to: x3ID, cameraName: "X3 ABC123").status == .sent)
        precondition(other.send(.startRecording, to: aceID, cameraName: "Ace Pro 2 DEF456").status == .sent)
        precondition(otherManager.updates[0].centrals?.first === x3 && otherManager.updates[1].centrals?.first === ace,
            "Respect the exact ID first, then assign only an available camera in request order")

        // Upgrade a restored CE80 database without tearing down CE80. A fully
        // restored profile must not add duplicate services on the next request.
        let restored = Insta360RemoteService()
        _ = restored.bluetoothState
        let restoredManager = CBPeripheralManager.instances.last!
        restored.peripheralManager(restoredManager, willRestoreState: [CBPeripheralManagerRestoredStateServicesKey: [existing]])
        restored.requestConnection(cameraID: UUID(), cameraName: "X3 ABC123")
        precondition(restoredManager.services.count == 1 && restoredManager.services[0].uuid == companionUUID)
        let complete = Insta360RemoteService()
        _ = complete.bluetoothState
        let completeManager = CBPeripheralManager.instances.last!
        complete.peripheralManager(completeManager, willRestoreState: [CBPeripheralManagerRestoredStateServicesKey: [commandService, companion]])
        complete.requestConnection(cameraID: UUID(), cameraName: "X3 ABC123")
        precondition(completeManager.services.isEmpty && completeManager.isAdvertising)

        let retry = Insta360RemoteService()
        retry.requestConnection(cameraID: cameraID, cameraName: "X3 ABC123")
        let retryManager = CBPeripheralManager.instances.last!
        let failedService = retryManager.services[0]
        retry.peripheralManager(retryManager, didAdd: failedService, error: NSError(domain: "Test", code: 1))
        retry.peripheralManager(retryManager, didAdd: retryManager.services[1], error: nil)
        precondition(!retryManager.isAdvertising)
        retry.requestConnection(cameraID: cameraID, cameraName: "X3 ABC123")
        precondition(retryManager.services.count == 3 && retryManager.services.last?.uuid == failedService.uuid)
        retry.peripheralManager(retryManager, didAdd: retryManager.services.last!, error: nil)
        precondition(retryManager.isAdvertising)

        let interrupted = Insta360RemoteService()
        interrupted.requestConnection(cameraID: cameraID, cameraName: "X3 ABC123")
        let interruptedManager = CBPeripheralManager.instances.last!
        let obsoleteServices = interruptedManager.services
        interruptedManager.state = .poweredOff
        interrupted.peripheralManagerDidUpdateState(interruptedManager)
        interruptedManager.state = .poweredOn
        interrupted.peripheralManagerDidUpdateState(interruptedManager)
        precondition(interruptedManager.services.count == 2 && !interruptedManager.isAdvertising)
        for service in obsoleteServices { interrupted.peripheralManager(interruptedManager, didAdd: service, error: nil) }
        precondition(!interruptedManager.isAdvertising, "Late publication callbacks must not revive an obsolete database")
        for service in interruptedManager.services { interrupted.peripheralManager(interruptedManager, didAdd: service, error: nil) }
        precondition(interruptedManager.isAdvertising)
        print("Insta360 remote service regressions passed: GO Ultra routing, atomic ATT batches, X3 companion profile/publication, reads, CE82 readiness and unicast backpressure (CoreBluetooth double).")
    }

    private static func checkSubscriptionLifecycle() {
        let remote = Insta360RemoteService()
        let id = UUID(), name = "GO Ultra ABC123"
        let peer = CBCentral(identifier: id)
        var connections = 0
        remote.onEvent = { if case .cameraConnected = $0 { connections += 1 } }
        remote.requestConnection(cameraID: id, cameraName: name)
        let manager = CBPeripheralManager.instances.last!
        let service = manager.services[0]
        remote.peripheralManager(manager, didAdd: service, error: nil)
        let notify = service.characteristics!.first { $0.uuid == CBUUID(string: "CE82") }!
        let write = service.characteristics!.first { $0.uuid == CBUUID(string: "CE81") }!
        let timer = Data([0xfe, 0xef, 0xfe, 0x10, 0x80, 12, 0, 0, 0x46, 0]) + Data("00:00:07".utf8)
        remote.peripheralManager(manager, didReceiveWrite: [
            CBATTRequest(central: peer, characteristic: write, offset: 0, value: timer)
        ])
        remote.peripheralManager(manager, central: peer, didSubscribeTo: notify)
        precondition(remote.send(.startRecording, to: id, cameraName: name).status == .skipped,
            "A recording timer before subscription must block a second Start toggle")
        precondition(remote.send(.stopRecording, to: id, cameraName: name).status == .sent)
        remote.peripheralManager(manager, central: peer, didSubscribeTo: notify)
        precondition(remote.send(.startRecording, to: id, cameraName: name).status == .skipped,
            "A duplicate subscription must not reset the Stop cooldown")
        remote.release(cameraID: id)
        precondition(connections == 1, "Duplicate callbacks must not create new command sessions")
        remote.reconcileKnownSessions()
        remote.peripheralManager(manager, central: peer, didSubscribeTo: notify)
        let serial = Data([0xfe, 0xef, 0xfe, 7, 0, 6]) + Data("ABC123".utf8)
        remote.peripheralManager(manager, didReceiveWrite: [
            CBATTRequest(central: peer, characteristic: write, offset: 0, value: serial)
        ])
        precondition(connections == 1, "Only the user can reactivate a released subscription")
        precondition(remote.resolveConnectionTimeout(cameraID: id) == .waitingForCamera)
        precondition(remote.wake(cameraID: id, cameraName: name))
        precondition(connections == 2, "Explicit reconnect must reuse the still-subscribed peer")
        precondition(remote.send(.startRecording, to: id, cameraName: name).status == .skipped,
            "Reusing the same physical subscription must preserve the cooldown")
        remote.peripheralManager(manager, central: peer, didUnsubscribeFrom: notify)
        remote.peripheralManager(manager, central: peer, didSubscribeTo: notify)
        precondition(remote.send(.startRecording, to: id, cameraName: name).status == .sent)
        precondition(manager.updates.map(\.data) == Array(repeating: Insta360RemoteProtocol.shutterCommand, count: 2))
    }

    private static func checkGoUltraPeers() {
        let id = UUID(), name = "GO Ultra ABC123"
        let alias = CBCentral(), unidentified = CBCentral()
        let camera = DiscoveredCamera(id: alias.identifier, name: name, brand: .insta360, model: .insta360GoUltra,
            rssi: -40, capabilities: [.record], connectionState: .discovered, recordingState: .unknown,
            isPaired: false, isSelected: false, lastSeen: Date())
        for (restored, identified) in [(true, true), (true, false), (false, true), (false, false)] {
            let remote = Insta360RemoteService()
            var known = identified ? camera : nil
            var completions: [CameraCommandResult] = []
            remote.onEvent = { if case let .commandCompleted(result) = $0 { completions.append(result) } }
            remote.knownCameraForPeer = { $0 == alias.identifier ? known : nil }
            remote.requestConnection(cameraID: id, cameraName: name)
            let manager = CBPeripheralManager.instances.last!
            let service = manager.services[0]
            let notify = service.characteristics!.first { $0.uuid == CBUUID(string: "CE82") } as! CBMutableCharacteristic
            if restored {
                notify.subscribedCentrals = [unidentified, alias]
                remote.peripheralManager(manager, willRestoreState: [CBPeripheralManagerRestoredStateServicesKey: [service]])
            } else {
                remote.peripheralManager(manager, didAdd: service, error: nil)
                remote.peripheralManager(manager, central: unidentified, didSubscribeTo: notify)
                manager.acceptsUpdates = false
                let queued = remote.send(.startRecording, to: id, cameraName: name)
                precondition(queued.status == .queued)
                remote.peripheralManager(manager, central: alias, didSubscribeTo: notify)
                manager.acceptsUpdates = true
                remote.peripheralManagerIsReady(toUpdateSubscribers: manager)
                precondition(completions.count == 1 && completions[0].id == queued.id && completions[0].status == .skipped,
                    "Never deliver a queued shutter after the provisional match changes")
                precondition(manager.updates.isEmpty)
            }
            if !identified {
                precondition(remote.resolveConnectionTimeout(cameraID: id) == .waitingForCamera)
                precondition(remote.send(.startRecording, to: id, cameraName: name).status == .skipped)
                precondition(manager.updates.isEmpty, "Unidentified peers must receive no shutter command")
                known = camera
                remote.reconcileDiscoveredPeer(camera)
            }
            precondition(remote.send(.startRecording, to: id, cameraName: name).status == .sent)
            precondition(manager.updates.map(\.data) == [Insta360RemoteProtocol.shutterCommand])
            precondition(manager.updates.allSatisfy { $0.centrals?.count == 1 && $0.centrals?.first === alias })
            remote.release(cameraID: id)
        }
    }

    private static func checkTwoGoUltras() {
        let firstID = UUID(), secondID = UUID()
        let firstName = "GO Ultra ABC123", secondName = "GO Ultra DEF456"
        let timer = Data([0xfe, 0xef, 0xfe, 0x10, 0x80, 12, 0, 0, 0x46, 0]) + Data("00:00:07".utf8)
        let serial = Data([0xfe, 0xef, 0xfe, 7, 0, 6]) + Data("ABC123".utf8)
        for restored in [false, true] {
            for (lateSerial, reconnect) in [(false, false), (true, false), (false, true)] {
                let remote = Insta360RemoteService()
                let first = CBCentral(), second = CBCentral()
                let alias = DiscoveredCamera(id: first.identifier, name: firstName, brand: .insta360,
                    model: .insta360GoUltra, rssi: -40, capabilities: [.record], connectionState: .discovered,
                    recordingState: .unknown, isPaired: false, isSelected: false, lastSeen: Date())
                remote.knownCameraForPeer = { !lateSerial && $0 == first.identifier ? alias : nil }
                remote.requestConnection(cameraID: firstID, cameraName: firstName)
                remote.requestConnection(cameraID: secondID, cameraName: secondName)
                let manager = CBPeripheralManager.instances.last!
                let service = manager.services[0]
                let notify = service.characteristics!.first { $0.uuid == CBUUID(string: "CE82") } as! CBMutableCharacteristic
                let write = service.characteristics!.first { $0.uuid == CBUUID(string: "CE81") }!
                func receive(_ peer: CBCentral, _ data: Data) {
                    remote.peripheralManager(manager, didReceiveWrite: [
                        CBATTRequest(central: peer, characteristic: write, offset: 0, value: data)
                    ])
                }
                if restored {
                    notify.subscribedCentrals = [second, first]
                    remote.peripheralManager(manager, willRestoreState: [CBPeripheralManagerRestoredStateServicesKey: [service]])
                } else {
                    remote.peripheralManager(manager, didAdd: service, error: nil)
                    remote.peripheralManager(manager, central: second, didSubscribeTo: notify)
                    remote.peripheralManager(manager, central: first, didSubscribeTo: notify)
                }
                if lateSerial {
                    precondition(remote.commandSessionID(for: firstID) == nil && remote.commandSessionID(for: secondID) == nil)
                    receive(first, serial)
                }
                precondition(manager.updates.isEmpty, "Identifying the cameras must never fire a shutter")
                manager.acceptsUpdates = !restored
                let expected: CameraCommandStatus = restored ? .queued : .sent
                precondition(remote.send(.startRecording, to: firstID, cameraName: firstName).status == expected)
                precondition(remote.send(.startRecording, to: secondID, cameraName: secondName).status == expected)
                if restored {
                    remote.peripheralManager(manager, central: first, didSubscribeTo: notify)
                    precondition(manager.updates.isEmpty)
                    manager.acceptsUpdates = true
                    remote.peripheralManagerIsReady(toUpdateSubscribers: manager)
                }
                receive(second, timer)
                precondition(remote.send(.stopRecording, to: firstID, cameraName: firstName).status == .skipped)
                receive(first, timer)
                if reconnect {
                    let secondSession = remote.commandSessionID(for: secondID)
                    if restored {
                        manager.acceptsUpdates = false
                        precondition(remote.send(.stopRecording, to: secondID, cameraName: secondName).status == .queued)
                    }
                    remote.peripheralManager(manager, central: first, didUnsubscribeFrom: notify)
                    remote.requestConnection(cameraID: firstID, cameraName: firstName)
                    remote.peripheralManager(manager, central: second, didSubscribeTo: notify)
                    precondition(secondSession != nil && remote.commandSessionID(for: secondID) == secondSession,
                        "Reconnecting the first camera must preserve the other camera's controls")
                    precondition(remote.send(.stopRecording, to: firstID, cameraName: firstName).status == .skipped)
                    if restored {
                        manager.acceptsUpdates = true
                        remote.peripheralManagerIsReady(toUpdateSubscribers: manager)
                    } else {
                        precondition(remote.send(.stopRecording, to: secondID, cameraName: secondName).status == .sent)
                    }
                    precondition(manager.updates.map { $0.data[4] } == [0, 0, 2])
                    precondition(manager.updates.last?.centrals?.count == 1 && manager.updates.last?.centrals?.first === second)
                    continue
                }
                precondition(remote.send(.stopRecording, to: secondID, cameraName: secondName).status == .sent)
                precondition(remote.send(.stopRecording, to: firstID, cameraName: firstName).status == .sent)
                precondition(manager.updates.map { $0.data[4] } == [0, 0, 2, 2])
                for (update, peer) in zip(manager.updates, [first, second, second, first]) {
                    precondition(update.centrals?.count == 1 && update.centrals?.first === peer)
                }
            }
        }
    }

    private static func checkUnidentifiedDeparture() {
        let timer = Data([0xfe, 0xef, 0xfe, 0x10, 0x80, 12, 0, 0, 0x46, 0]) + Data("00:00:07".utf8)
        let serial = Data([0xfe, 0xef, 0xfe, 7, 0, 6]) + Data("ABC123".utf8)
        for queued in [false, true] {
            for originalLeaves in [false, true] {
                let remote = Insta360RemoteService()
                let id = UUID(), name = "GO Ultra ABC123"
                let original = CBCentral(), other = CBCentral()
                remote.requestConnection(cameraID: id, cameraName: name)
                let manager = CBPeripheralManager.instances.last!
                let service = manager.services[0]
                let write = service.characteristics!.first { $0.uuid == CBUUID(string: "CE81") }!
                let notify = service.characteristics!.first { $0.uuid == CBUUID(string: "CE82") }!
                func receive(_ data: Data, from peer: CBCentral) {
                    let request = CBATTRequest(central: peer, characteristic: write, offset: 0, value: data)
                    remote.peripheralManager(manager, didReceiveWrite: [request])
                }
                func stop() -> Bool { remote.send(.stopRecording, to: id, cameraName: name).status == .sent }
                remote.peripheralManager(manager, central: original, didSubscribeTo: notify)
                manager.acceptsUpdates = !queued
                let start = remote.send(.startRecording, to: id, cameraName: name)
                precondition(start.status == (queued ? .queued : .sent))
                if queued {
                    manager.acceptsUpdates = true
                    remote.peripheralManagerIsReady(toUpdateSubscribers: manager)
                }
                receive(timer, from: original)
                remote.peripheralManager(manager, central: other, didSubscribeTo: notify)
                receive(timer, from: other)
                precondition(!stop())
                let remaining = originalLeaves ? other : original
                remote.peripheralManager(manager, central: originalLeaves ? original : other, didUnsubscribeFrom: notify)
                receive(timer, from: remaining)
                if originalLeaves {
                    remote.requestConnection(cameraID: id, cameraName: name)
                    precondition(!stop(), "An overlapping subscriber cannot inherit Stop from an unidentified peer")
                    receive(serial, from: remaining)
                }
                precondition(stop())
                precondition(manager.updates.count == 2)
                precondition(manager.updates.first?.centrals?.first === original)
                precondition(manager.updates.last?.centrals?.first === remaining)
            }
        }
    }

    private static func checkProvisionalShutterState() {
        let remote = Insta360RemoteService()
        let id = UUID(), name = "GO Ultra ABC123"
        let first = CBCentral(), second = CBCentral()
        remote.requestConnection(cameraID: id, cameraName: name)
        let manager = CBPeripheralManager.instances.last!
        let service = manager.services[0]
        remote.peripheralManager(manager, didAdd: service, error: nil)
        let notify = service.characteristics!.first { $0.uuid == CBUUID(string: "CE82") }!
        let write = service.characteristics!.first { $0.uuid == CBUUID(string: "CE81") }!
        func receive(_ peer: CBCentral, _ data: Data) {
            remote.peripheralManager(manager, didReceiveWrite: [
                CBATTRequest(central: peer, characteristic: write, offset: 0, value: data)
            ])
        }
        remote.peripheralManager(manager, central: first, didSubscribeTo: notify)
        precondition(remote.send(.startRecording, to: id, cameraName: name).status == .sent)
        remote.peripheralManager(manager, central: second, didSubscribeTo: notify)
        precondition(remote.resolveConnectionTimeout(cameraID: id) == .waitingForCamera)
        let serial = Data([0xfe, 0xef, 0xfe, 7, 0, 6]) + Data("ABC123".utf8)
        let timer = Data([0xfe, 0xef, 0xfe, 0x10, 0x80, 12, 0, 0, 0x46, 0]) + Data("00:00:07".utf8)
        receive(second, timer)
        receive(first, serial)
        precondition(remote.resolveConnectionTimeout(cameraID: id) == .commandReady)
        precondition(remote.send(.startRecording, to: id, cameraName: name).status == .skipped,
            "Reidentifying the same subscriber must preserve its shutter cooldown")
        precondition(remote.send(.stopRecording, to: id, cameraName: name).status == .skipped,
            "A different subscriber's timer cannot authorize Stop")
        receive(first, timer)
        precondition(remote.send(.stopRecording, to: id, cameraName: name).status == .sent)
        precondition(manager.updates.map { $0.data[4] } == [0, 2])
        precondition(manager.updates.allSatisfy { $0.centrals?.first === first })

        remote.peripheralManager(manager, central: first, didUnsubscribeFrom: notify)
        receive(second, timer)
        precondition(remote.send(.stopRecording, to: id, cameraName: name).status == .skipped,
            "A timer from an overlapping subscriber cannot claim the departed camera")
        receive(second, serial)
        precondition(remote.send(.startRecording, to: id, cameraName: name).status == .skipped,
            "A timer received while waiting for identification must protect the recording")
        precondition(remote.send(.stopRecording, to: id, cameraName: name).status == .sent)
        precondition(manager.updates.last?.centrals?.first === second && manager.updates.last?.data[4] == 0)
    }

    private static func checkOverlappingSubscriptions() {
        let id = UUID(), name = "GO Ultra ABC123"
        for restored in [false, true] {
            let remote = Insta360RemoteService()
            remote.requestConnection(cameraID: id, cameraName: name)
            let manager = CBPeripheralManager.instances.last!
            let service = manager.services[0]
            let notify = service.characteristics!.first { $0.uuid == CBUUID(string: "CE82") } as! CBMutableCharacteristic
            let exact = CBCentral(identifier: id), other = CBCentral()
            if restored {
                notify.subscribedCentrals = [other, exact]
                remote.peripheralManager(manager, willRestoreState: [CBPeripheralManagerRestoredStateServicesKey: [service]])
            } else {
                remote.peripheralManager(manager, didAdd: service, error: nil)
                remote.peripheralManager(manager, central: exact, didSubscribeTo: notify)
                remote.peripheralManager(manager, central: other, didSubscribeTo: notify)
            }
            precondition(remote.send(.startRecording, to: id, cameraName: name).status == .sent)
            remote.peripheralManager(manager, central: exact, didUnsubscribeFrom: notify)
            remote.requestConnection(cameraID: id, cameraName: name)
            remote.peripheralManager(manager, central: other, didSubscribeTo: notify)
            precondition(remote.send(.startRecording, to: id, cameraName: name).status == .skipped)
            precondition(manager.updates.count == 1 && manager.updates.first?.centrals?.first === exact)

            // A different camera can still use this subscriber, even with a rotated ID.
            let secondID = UUID(), secondName = "GO Ultra DEF456"
            remote.requestConnection(cameraID: secondID, cameraName: secondName)
            precondition(remote.send(.startRecording, to: secondID, cameraName: secondName).status == .sent)
            precondition(manager.updates.last?.centrals?.first === other)

            // A fresh physical subscription can again be the only compatible peer.
            remote.peripheralManager(manager, central: other, didUnsubscribeFrom: notify)
            remote.release(cameraID: secondID)
            remote.peripheralManager(manager, central: other, didSubscribeTo: notify)
            precondition(remote.send(.startRecording, to: id, cameraName: name).status == .sent)
        }
    }

    private static func checkUpdatedCameraName() {
        let remote = Insta360RemoteService()
        let id = UUID(), alias = CBCentral()
        var camera = DiscoveredCamera(id: id, name: "GO Ultra", brand: .insta360, model: .insta360GoUltra,
            rssi: -40, capabilities: [.record], connectionState: .connecting, recordingState: .unknown,
            isPaired: true, isSelected: true, lastSeen: Date())
        remote.knownCameraForPeer = { $0 == id ? camera : nil }
        remote.requestConnection(cameraID: id, cameraName: camera.name)
        let manager = CBPeripheralManager.instances.last!
        let service = manager.services[0]
        remote.peripheralManager(manager, didAdd: service, error: nil)
        let notify = service.characteristics!.first { $0.uuid == CBUUID(string: "CE82") }!
        let write = service.characteristics!.first { $0.uuid == CBUUID(string: "CE81") }!
        let serial = Data([0xfe, 0xef, 0xfe, 7, 0, 6]) + Data("ABC123".utf8)
        remote.peripheralManager(manager, didReceiveWrite: [
            CBATTRequest(central: alias, characteristic: write, offset: 0, value: serial)
        ])
        remote.peripheralManager(manager, central: alias, didSubscribeTo: notify)
        precondition(remote.commandSessionID(for: id) == nil)

        camera.name = "GO Ultra ABC123"
        remote.reconcileDiscoveredPeer(camera)
        manager.acceptsUpdates = false
        let start = remote.send(.startRecording, to: id, cameraName: camera.name)
        precondition(start.status == .queued, "A later full name should resolve the waiting serial")
        var completions: [CameraCommandResult] = []
        remote.onEvent = { if case let .commandCompleted(result) = $0 { completions.append(result) } }
        camera.name = "GO Ultra DEF456"
        remote.reconcileDiscoveredPeer(camera)
        manager.acceptsUpdates = true
        remote.peripheralManagerIsReady(toUpdateSubscribers: manager)
        precondition(manager.updates.isEmpty && remote.commandSessionID(for: id) == nil)
        precondition(completions.count == 1 && completions[0].id == start.id && completions[0].status == .skipped)
    }

    private static func checkGoUltra() {
        let remote = Insta360RemoteService()
        let go = UUID(), name = "GO Ultra ABC123"
        let sdk = CBCentral(), alias = CBCentral()
        alias.maximumUpdateValueLength = 509
        var camera = DiscoveredCamera(id: sdk.identifier, name: "ONE R DEF456", brand: .insta360, model: .insta360OneR,
            rssi: -40, capabilities: [.record], connectionState: .connected, recordingState: .stopped,
            isPaired: true, isSelected: false, lastSeen: Date(), insta360UsesSDK: true)
        var known = [sdk.identifier: camera]
        remote.knownCameraForPeer = { known[$0] }
        var completions: [CameraCommandResult] = []
        remote.onEvent = { if case let .commandCompleted(result) = $0 { completions.append(result) } }
        remote.requestConnection(cameraID: go, cameraName: name)
        let manager = CBPeripheralManager.instances.last!
        let service = manager.services[0]
        remote.peripheralManager(manager, didAdd: service, error: nil)
        let notify = service.characteristics!.first { $0.uuid == CBUUID(string: "CE82") } as! CBMutableCharacteristic
        remote.peripheralManager(manager, central: sdk, didSubscribeTo: notify)
        precondition(remote.resolveConnectionTimeout(cameraID: go) == .waitingForCamera)
        remote.peripheralManager(manager, central: alias, didSubscribeTo: notify)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        precondition(manager.updates.isEmpty, "A GO Ultra subscription alone must not send any packets")
        manager.acceptsUpdates = false
        let start = remote.send(.startRecording, to: go, cameraName: name)
        precondition(start.status == .queued)
        remote.peripheralManager(manager, central: alias, didSubscribeTo: notify)
        precondition(completions.isEmpty, "A duplicate subscription must not discard a queued shutter")
        manager.acceptsUpdates = true
        precondition(manager.updates.isEmpty, "A queued shutter must wait for Bluetooth readiness")
        remote.peripheralManagerIsReady(toUpdateSubscribers: manager)
        precondition(manager.updates.count == 1 && manager.updates[0].data == Insta360RemoteProtocol.shutterCommand)
        precondition(completions.count == 1 && completions[0].status == .sent)
        precondition(manager.updates.allSatisfy { $0.centrals?.count == 1 && $0.centrals?.first === alias })
        let previous = manager.updates.count
        camera = DiscoveredCamera(id: alias.identifier, name: "GO Ultra GHI789", brand: .insta360, model: .insta360GoUltra,
            rssi: -30, capabilities: [.record], connectionState: .discovered, recordingState: .unknown,
            isPaired: false, isSelected: false, lastSeen: Date())
        known[alias.identifier] = camera
        remote.reconcileDiscoveredPeer(camera)
        precondition(manager.updates.count == previous && remote.resolveConnectionTimeout(cameraID: go) == .waitingForCamera)
        notify.subscribedCentrals = [sdk, alias]
        let restored = Insta360RemoteService()
        restored.knownCameraForPeer = { known[$0] }
        _ = restored.bluetoothState
        let restoredManager = CBPeripheralManager.instances.last!
        restored.peripheralManager(restoredManager, willRestoreState: [CBPeripheralManagerRestoredStateServicesKey: [service]])
        restored.requestConnection(cameraID: go, cameraName: name)
        precondition(restored.resolveConnectionTimeout(cameraID: go) == .waitingForCamera)
        let write = service.characteristics!.first { $0.uuid == CBUUID(string: "CE81") }!
        let claimedSerial = Data([0xfe, 0xef, 0xfe, 7, 0, 6]) + Data("ABC123".utf8)
        restored.peripheralManager(restoredManager, didReceiveWrite: [
            CBATTRequest(central: alias, characteristic: write, offset: 0, value: claimedSerial)
        ])
        precondition(restored.resolveConnectionTimeout(cameraID: go) == .waitingForCamera,
            "A serial packet cannot override a conflicting camera identity from discovery")
        let exact = CBCentral(identifier: go)
        restored.peripheralManager(restoredManager, central: exact, didSubscribeTo: notify)
        precondition(restoredManager.updates.isEmpty)
        precondition(restored.send(.startRecording, to: go, cameraName: name).status == .sent)
        precondition(restoredManager.updates.first?.centrals?.first === exact)
        restored.release(cameraID: go)

        // Exercise restoration through the same routing logic as a live subscription.
        let restoreExact = Insta360RemoteService()
        restoreExact.requestConnection(cameraID: go, cameraName: name)
        let exactManager = CBPeripheralManager.instances.last!
        notify.subscribedCentrals = [alias, exact]
        restoreExact.peripheralManager(exactManager, willRestoreState: [CBPeripheralManagerRestoredStateServicesKey: [service]])
        precondition(restoreExact.send(.startRecording, to: go, cameraName: name).status == .sent)
        precondition(exactManager.updates.first?.centrals?.first === exact)
        restoreExact.release(cameraID: go)

        // Two pending remotes with rotating UUIDs must not be assigned
        // each other's buttons by subscription order.
        let mixed = Insta360RemoteService()
        mixed.requestConnection(cameraID: go, cameraName: name)
        let otherID = UUID()
        mixed.requestConnection(cameraID: otherID, cameraName: "GO Ultra JKL012")
        let mixedManager = CBPeripheralManager.instances.last!
        let mixedService = mixedManager.services[0]
        mixed.peripheralManager(mixedManager, didAdd: mixedService, error: nil)
        let mixedNotify = mixedService.characteristics!.first { $0.uuid == CBUUID(string: "CE82") }!
        let mixedWrite = mixedService.characteristics!.first { $0.uuid == CBUUID(string: "CE81") }!
        var recordingIDs: [UUID] = []
        mixed.onEvent = {
            if case let .cameraStatus(id, update) = $0, update.recordingState == .recording {
                recordingIDs.append(id)
            }
        }
        let timer = Data([0xfe, 0xef, 0xfe, 0x10, 0x80, 12, 0, 0, 0x46, 0]) + Data("00:00:07".utf8)
        mixed.peripheralManager(mixedManager, didReceiveWrite: [
            CBATTRequest(central: alias, characteristic: mixedWrite, offset: 0, value: timer)
        ])
        mixed.peripheralManager(mixedManager, central: alias, didSubscribeTo: mixedNotify)
        precondition(recordingIDs.isEmpty, "An early timer cannot identify the camera")
        precondition(mixed.send(.startRecording, to: go, cameraName: name).status == .skipped)
        precondition(mixedManager.updates.isEmpty)
        let identifier = Data([0xfe, 0xef, 0xfe, 7, 0, 6]) + Data("JKL012".utf8)
        mixed.peripheralManager(mixedManager, didReceiveWrite: [
            CBATTRequest(central: alias, characteristic: mixedWrite, offset: 0, value: identifier)
        ])
        precondition(mixed.resolveConnectionTimeout(cameraID: go) == .waitingForCamera)
        precondition(mixed.resolveConnectionTimeout(cameraID: otherID) == .commandReady)
        precondition(recordingIDs == [otherID])
        precondition(mixed.send(.startRecording, to: otherID, cameraName: "GO Ultra JKL012").status == .skipped,
            "A timer before both identification and subscription must block a second Start toggle")
        let unknown = Data([0xfe, 0xef, 0xfe, 7, 0, 6]) + Data("XYZ999".utf8)
        mixed.peripheralManager(mixedManager, didReceiveWrite: [
            CBATTRequest(central: alias, characteristic: mixedWrite, offset: 0, value: unknown)
        ])
        precondition(mixed.resolveConnectionTimeout(cameraID: otherID) == .waitingForCamera,
            "A conflicting serial must revoke even a previously verified assignment")
        mixed.peripheralManager(mixedManager, didReceiveWrite: [
            CBATTRequest(central: alias, characteristic: mixedWrite, offset: 0, value: identifier)
        ])
        precondition(mixed.resolveConnectionTimeout(cameraID: otherID) == .commandReady)
        mixed.peripheralManager(mixedManager, central: alias, didUnsubscribeFrom: mixedNotify)
        precondition(mixed.send(.startRecording, to: otherID, cameraName: "GO Ultra JKL012").status == .skipped)
        precondition(mixedManager.updates.isEmpty)
    }
}
