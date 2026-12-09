// SPDX-License-Identifier: Apache-2.0
// Adapted from Avo BLEProxyChip.swift, MacBluetooth.swift, and
// MacBluetoothBridge.swift (Copyright 2026 Avo contributors, Apache-2.0).

import CoreBluetooth
import Foundation
import os

// MARK: - BLE Proxy Chip

actor BLEProxyChip {
    nonisolated let address: [UInt8]
    private let chip: HCIChip
    private let name: String
    private let makeRemote: @Sendable () -> any GATTRemote
    private var advertisement: BLEAdvertisement
    private var loop: Task<Void, Never>?
    private let logger = Logger(subsystem: "ly.miko.Miko", category: "Bluetooth")

    private var connection: UInt16?
    private var server: GATTServer?
    private var remote: (any GATTRemote)?
    private var notifications: Task<Void, Never>?
    private var pairing: BLEPairing?
    private var incoming: [UInt8] = []

    private var aclLength = 27
    private var credits = 1
    private var waiting: [[UInt8]] = []

    static let attributeChannel: UInt16 = 0x0004
    static let signalingChannel: UInt16 = 0x0005
    static let securityChannel: UInt16 = 0x0006

    init(chip: HCIChip, id: UUID, advertisement: BLEAdvertisement, remote: @escaping @Sendable () -> any GATTRemote) {
        self.chip = chip
        self.address = Self.address(for: id)
        self.advertisement = advertisement
        self.name = advertisement.name ?? ""
        self.makeRemote = remote
    }

    static func address(for id: UUID) -> [UInt8] {
        let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
        var address = (0..<6).map { index in bytes[index] ^ bytes[index + 6] ^ bytes[(index + 12) % 16] }
        address[5] |= 0xC0
        if address[0..<5].allSatisfy({ $0 == 0xFF }) || (address[0..<5].allSatisfy({ $0 == 0 }) && address[5] == 0xC0) {
            address[0] ^= 0x5A
        }
        return address
    }

    func start() async throws {
        await chip.start()
        loop = Task { [weak self, chip] in
            for await packet in chip.packets { await self?.received(packet) }
            await self?.chipEnded()
        }
        try await chip.command(HCIOpcode.reset)
        try await chip.command(HCIOpcode.setEventMask, [0xFF, 0xFF, 0xFB, 0xFF, 0x07, 0xF8, 0xBF, 0x3D])
        try await chip.command(HCIOpcode.leSetEventMask, [0x1F, 0, 0, 0, 0, 0, 0, 0])
        let buffers = try await chip.command(HCIOpcode.leReadBufferSize)
        if buffers.count >= 3, buffers[0] | buffers[1] != 0 {
            aclLength = Int(buffers[0]) | (Int(buffers[1]) << 8)
            credits = max(Int(buffers[2]), 1)
        } else {
            let shared = try await chip.command(HCIOpcode.readBufferSize)
            if shared.count >= 7 {
                aclLength = Int(shared[0]) | (Int(shared[1]) << 8)
                credits = max(Int(shared[3]) | (Int(shared[4]) << 8), 1)
            }
        }
        try await chip.command(HCIOpcode.leSetRandomAddress, address)
        try await advertise()
    }

    func update(_ advertisement: BLEAdvertisement) async {
        let advertisement = Self.merged(advertisement, over: self.advertisement)
        guard advertisement != self.advertisement else { return }
        let kindChanged = advertisement.connectable != self.advertisement.connectable
        self.advertisement = advertisement
        guard connection == nil else { return }
        if kindChanged {
            await readvertise()
            return
        }
        let (data, response) = advertisement.payloads()
        _ = try? await chip.command(HCIOpcode.leSetAdvertisingData, Self.padded(data))
        _ = try? await chip.command(HCIOpcode.leSetScanResponseData, Self.padded(response))
    }

    static func merged(_ new: BLEAdvertisement, over old: BLEAdvertisement) -> BLEAdvertisement {
        old.connectable && !new.connectable ? old : new
    }

    var isConnected: Bool { connection != nil }

    func close() async {
        loop?.cancel()
        endConnection()
        await chip.close()
    }

    private func readvertise() async {
        _ = try? await chip.command(HCIOpcode.leSetAdvertisingEnable, [0x00])
        do {
            try await advertise()
        } catch {
            logger.error("bluetooth: \(self.name, privacy: .public) re-advertise failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func advertise() async throws {
        let (data, response) = advertisement.payloads()
        let interval = le16(0x00A0)
        try await chip.command(
            HCIOpcode.leSetAdvertisingParameters,
            interval + interval + [advertisement.connectable ? 0x00 : 0x02, 0x01, 0x00]
                + [UInt8](repeating: 0, count: 6) + [0x07, 0x00])
        try await chip.command(HCIOpcode.leSetAdvertisingData, Self.padded(data))
        try await chip.command(HCIOpcode.leSetScanResponseData, Self.padded(response))
        try await chip.command(HCIOpcode.leSetAdvertisingEnable, [0x01])
    }

    static func padded(_ data: [UInt8]) -> [UInt8] {
        [UInt8(data.count)] + data + [UInt8](repeating: 0, count: BLEAdvertisement.capacity - data.count)
    }

    private func received(_ packet: HCIChip.Packet) async {
        switch packet {
        case .event(0x3E, let parameters):
            await leMeta(parameters)
        case .event(0x05, let parameters) where parameters.count >= 4:
            guard parameters[0] == 0, UInt16(parameters[1]) | (UInt16(parameters[2]) << 8) == connection else { return }
            endConnection()
            await readvertise()
        case .event(0x08, let parameters) where parameters.count >= 4:
            guard parameters[0] == 0, parameters[3] != 0,
                  UInt16(parameters[1]) | (UInt16(parameters[2]) << 8) == connection,
                  var pairing else { return }
            let keys = pairing.encrypted()
            self.pairing = pairing
            for pdu in keys { await send(Self.securityChannel, pdu) }
        case .event(0x13, let parameters) where !parameters.isEmpty:
            for index in 0..<Int(parameters[0]) where 1 + index * 4 + 3 < parameters.count {
                credits += Int(parameters[1 + index * 4 + 2]) | (Int(parameters[1 + index * 4 + 3]) << 8)
            }
            await flush()
        case .acl(let handle, let boundary, let data) where handle == connection:
            if boundary == 0b01 { incoming += data } else { incoming = data }
            guard incoming.count >= 4 else { return }
            let length = Int(incoming[0]) | (Int(incoming[1]) << 8)
            guard incoming.count >= 4 + length else { return }
            let channel = UInt16(incoming[2]) | (UInt16(incoming[3]) << 8)
            let payload = Array(incoming[4..<(4 + length)])
            incoming = []
            await l2cap(channel, payload)
        default:
            break
        }
    }

    private func leMeta(_ parameters: [UInt8]) async {
        guard let subevent = parameters.first else { return }
        switch subevent {
        case 0x01 where parameters.count >= 12 && parameters[1] == 0:
            let handle = UInt16(parameters[2]) | (UInt16(parameters[3]) << 8)
            pairing = BLEPairing(
                local: BLEPairing.Address(type: 0x01, bytes: address),
                peer: BLEPairing.Address(type: parameters[5] & 0x01, bytes: Array(parameters[6..<12])),
                key: .derived(for: address))
            await connected(handle)
        case 0x05 where parameters.count >= 13:
            let handle = Array(parameters[1...2])
            if let key = pairing?.key(rand: Array(parameters[3..<11]), ediv: Array(parameters[11..<13])) {
                _ = try? await chip.command(HCIOpcode.leLongTermKeyRequestReply, handle + key)
            } else {
                _ = try? await chip.command(HCIOpcode.leLongTermKeyRequestNegativeReply, handle)
            }
        default:
            break
        }
    }

    private func connected(_ handle: UInt16) async {
        connection = handle
        incoming = []
        let remote = makeRemote()
        self.remote = remote
        do {
            let services = try await remote.discover()
            guard connection == handle else { return }
            let server = GATTServer(database: ATTDatabase(name: name, services: services), remote: remote, deviceMTU: remote.mtu)
            self.server = server
            notifications = Task { [weak self] in
                for await (characteristic, value) in remote.notifications {
                    guard let pdu = await server.outgoing(characteristic, value) else { continue }
                    await self?.send(Self.attributeChannel, pdu)
                }
                await self?.disconnectAndroid()
            }
        } catch {
            logger.error("bluetooth: \(self.name, privacy: .public) Mac connect failed: \(String(describing: error), privacy: .public)")
            await disconnectAndroid()
        }
    }

    private func endConnection() {
        connection = nil
        server = nil
        notifications?.cancel()
        notifications = nil
        pairing = nil
        remote?.disconnect()
        remote = nil
        incoming = []
        waiting = []
    }

    private func disconnectAndroid() async {
        guard let connection else { return }
        _ = try? await chip.command(HCIOpcode.disconnect, le16(connection) + [0x13])
    }

    private func chipEnded() {
        endConnection()
    }

    private func l2cap(_ channel: UInt16, _ payload: [UInt8]) async {
        switch channel {
        case Self.attributeChannel:
            guard let server, let response = await server.handle(payload) else { return }
            await send(Self.attributeChannel, response)
        case Self.securityChannel:
            guard var pairing else { return }
            let answer = pairing.received(payload)
            self.pairing = pairing
            if let answer { await send(Self.securityChannel, answer) }
        case Self.signalingChannel:
            if let reply = Self.signalingReply(payload) { await send(Self.signalingChannel, reply) }
        default:
            break
        }
    }

    static func signalingReply(_ payload: [UInt8]) -> [UInt8]? {
        guard payload.count >= 4 else { return nil }
        let (code, identifier) = (payload[0], payload[1])
        switch code {
        case 0x06 where payload.count >= 8:
            return [0x07, identifier] + le16(4) + Array(payload[4..<8])
        case 0x12:
            return [0x13, identifier] + le16(2) + le16(0x0001)
        case 0x14:
            return [0x15, identifier] + le16(10) + [UInt8](repeating: 0, count: 8) + le16(0x0002)
        case 0x17 where payload.count >= 12:
            let channels = (payload.count - 12) / 2
            return [0x18, identifier] + le16(UInt16(8 + 2 * channels)) + [UInt8](repeating: 0, count: 6) + le16(0x0002)
                + [UInt8](repeating: 0, count: 2 * channels)
        case 0x01, 0x07, 0x13, 0x15, 0x16, 0x18, 0x1A:
            return nil
        default:
            return [0x01, identifier] + le16(2) + le16(0x0000)
        }
    }

    private func send(_ channel: UInt16, _ payload: [UInt8]) async {
        guard let connection else { return }
        let frame = le16(UInt16(payload.count)) + le16(channel) + payload
        var offset = 0
        while offset < frame.count {
            let part = Array(frame[offset..<min(offset + aclLength, frame.count)])
            waiting.append(le16(connection | (UInt16(offset == 0 ? 0b00 : 0b01) << 12)) + part)
            offset += aclLength
        }
        await flush()
    }

    private func flush() async {
        while credits > 0, !waiting.isEmpty {
            let packet = waiting.removeFirst()
            credits -= 1
            let header = UInt16(packet[0]) | (UInt16(packet[1]) << 8)
            try? await chip.send(acl: header & 0x0FFF, boundary: UInt8(header >> 12), Array(packet[2...]))
        }
    }
}

// MARK: - CoreBluetooth Central & Link

final class MacBluetooth: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "ly.miko.bluetooth", qos: .userInitiated)
    private var central: CBCentralManager?
    private var wantsScan = false
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var links: [UUID: MacBluetoothLink] = [:]
    private var cancelling: [UUID: Int] = [:]
    private var forwarded: [UUID: (advertisement: BLEAdvertisement, at: ContinuousClock.Instant)] = [:]
    private let onAdvertisement: @Sendable (UUID, BLEAdvertisement, Int) -> Void
    private let logger = Logger(subsystem: "ly.miko.Miko", category: "Bluetooth")

    init(onAdvertisement: @escaping @Sendable (UUID, BLEAdvertisement, Int) -> Void) {
        self.onAdvertisement = onAdvertisement
    }

    func startScanning() {
        queue.async { [self] in
            wantsScan = true
            if let central { scan(central) } else { central = CBCentralManager(delegate: self, queue: queue) }
        }
    }

    func stopScanning() {
        queue.async { [self] in
            wantsScan = false
            central?.stopScan()
        }
    }

    func link(to id: UUID) -> MacBluetoothLink {
        MacBluetoothLink(bluetooth: self, id: id)
    }

    func connect(_ link: MacBluetoothLink) -> CBPeripheral? {
        guard let central, central.state == .poweredOn else { return nil }
        let peripheral = peripherals[link.id] ?? central.retrievePeripherals(withIdentifiers: [link.id]).first
        guard let peripheral else { return nil }
        links[link.id] = link
        peripheral.delegate = link
        central.connect(peripheral)
        return peripheral
    }

    func disconnect(_ link: MacBluetoothLink, _ peripheral: CBPeripheral) {
        guard links[link.id] === link else { return }
        links[link.id] = nil
        guard let central else { return }
        if peripheral.state != .disconnected { cancelling[link.id, default: 0] += 1 }
        central.cancelPeripheralConnection(peripheral)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: scan(central)
        case .unauthorized: logger.notice("bluetooth: unauthorized by macOS privacy settings")
        case .poweredOff: logger.notice("bluetooth: Mac Bluetooth is off")
        default: break
        }
    }

    private func scan(_ central: CBCentralManager) {
        guard wantsScan, central.state == .poweredOn, !central.isScanning else { return }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        peripherals[peripheral.identifier] = peripheral
        let rssi = RSSI.intValue
        guard rssi < 127 else { return }
        let advertisement = Self.advertisement(advertisementData, name: peripheral.name)
        let now = ContinuousClock.now
        if let last = forwarded[peripheral.identifier], last.advertisement == advertisement, now - last.at < .seconds(1) { return }
        forwarded[peripheral.identifier] = (advertisement, now)
        onAdvertisement(peripheral.identifier, advertisement, rssi)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        links[peripheral.identifier]?.didConnect()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        if endsCancelled(peripheral.identifier) { return }
        links.removeValue(forKey: peripheral.identifier)?.ended(error ?? ATTError.unlikelyError)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?) {
        if endsCancelled(peripheral.identifier) { return }
        links.removeValue(forKey: peripheral.identifier)?.ended(error ?? ATTError.unlikelyError)
    }

    private func endsCancelled(_ id: UUID) -> Bool {
        guard let count = cancelling[id], count > 0 else { return false }
        cancelling[id] = count == 1 ? nil : count - 1
        return links[id]?.isConnected != true
    }

    static func advertisement(_ data: [String: Any], name: String?) -> BLEAdvertisement {
        var advertisement = BLEAdvertisement()
        advertisement.name = (data[CBAdvertisementDataLocalNameKey] as? String) ?? name
        advertisement.serviceUUIDs = ((data[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []).compactMap(\.bleUUID)
        advertisement.manufacturerData = (data[CBAdvertisementDataManufacturerDataKey] as? Data).map { [UInt8]($0) }
        advertisement.serviceData = ((data[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data]) ?? [:])
            .compactMap { uuid, value in uuid.bleUUID.map { BLEAdvertisement.ServiceData(uuid: $0, data: [UInt8](value)) } }
            .sorted { $0.uuid.bytes.lexicographicallyPrecedes($1.uuid.bytes) }
        advertisement.txPower = (data[CBAdvertisementDataTxPowerLevelKey] as? NSNumber).map { Int8(clamping: $0.intValue) }
        advertisement.connectable = (data[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue ?? true
        return advertisement
    }
}

extension CBUUID {
    var bleUUID: BLEUUID? { BLEUUID(bigEndian: [UInt8](data)) }
}

final class MacBluetoothLink: NSObject, GATTRemote, CBPeripheralDelegate, @unchecked Sendable {
    let id: UUID
    private unowned let bluetooth: MacBluetooth
    private var queue: DispatchQueue { bluetooth.queue }
    private var peripheral: CBPeripheral?

    private enum Target {
        case characteristic(CBCharacteristic)
        case descriptor(CBDescriptor)
    }
    private var targets: [Target] = []
    private var connecting: CheckedContinuation<Void, any Error>?
    private var discovering: (pending: Int, continuation: CheckedContinuation<Void, any Error>)?
    private var reads: [ObjectIdentifier: [CheckedContinuation<[UInt8], any Error>]] = [:]
    private var writes: [ObjectIdentifier: [CheckedContinuation<Void, any Error>]] = [:]
    private var notifyChanges: [ObjectIdentifier: [CheckedContinuation<Void, any Error>]] = [:]
    private var unsent: [(CBCharacteristic, Data)] = []
    private var done = false
    private(set) var isConnected = false
    static let unsentLimit = 256

    let notifications: AsyncStream<(GATTAttributeID, [UInt8])>
    private let notificationSink: AsyncStream<(GATTAttributeID, [UInt8])>.Continuation
    static let discoveryTimeout: Duration = .seconds(15)

    init(bluetooth: MacBluetooth, id: UUID) {
        self.bluetooth = bluetooth
        self.id = id
        (notifications, notificationSink) = AsyncStream.makeStream(of: (GATTAttributeID, [UInt8]).self)
    }

    func discover() async throws -> [GATTService] {
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: Self.discoveryTimeout)
            guard let self else { return }
            queue.async { self.ended(ATTError.unlikelyError) }
        }
        defer { timeout.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in
                guard !done, let peripheral = bluetooth.connect(self) else {
                    continuation.resume(throwing: ATTError.unlikelyError)
                    return
                }
                self.peripheral = peripheral
                connecting = continuation
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in
                guard !done, let peripheral else { return continuation.resume(throwing: ATTError.unlikelyError) }
                discovering = (1, continuation)
                peripheral.discoverServices(nil)
            }
        }
        return queue.sync { database() }
    }

    var mtu: Int {
        queue.sync {
            guard let peripheral, isConnected else { return 23 }
            return max(23, min(peripheral.maximumWriteValueLength(for: .withoutResponse) + 3, GATTServer.serverMTU))
        }
    }

    func read(_ attribute: GATTAttributeID) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !done, let peripheral, targets.indices.contains(attribute.raw) else {
                    return continuation.resume(throwing: ATTError.invalidHandle)
                }
                switch targets[attribute.raw] {
                case .characteristic(let characteristic):
                    reads[ObjectIdentifier(characteristic), default: []].append(continuation)
                    peripheral.readValue(for: characteristic)
                case .descriptor(let descriptor):
                    reads[ObjectIdentifier(descriptor), default: []].append(continuation)
                    peripheral.readValue(for: descriptor)
                }
            }
        }
    }

    func write(_ attribute: GATTAttributeID, _ value: [UInt8], withResponse: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in
                guard !done, let peripheral, targets.indices.contains(attribute.raw) else {
                    return continuation.resume(throwing: ATTError.invalidHandle)
                }
                switch targets[attribute.raw] {
                case .characteristic(let characteristic):
                    guard withResponse else {
                        if unsent.count < Self.unsentLimit { unsent.append((characteristic, Data(value))) }
                        sendUnsent()
                        return continuation.resume()
                    }
                    writes[ObjectIdentifier(characteristic), default: []].append(continuation)
                    peripheral.writeValue(Data(value), for: characteristic, type: .withResponse)
                case .descriptor(let descriptor):
                    writes[ObjectIdentifier(descriptor), default: []].append(continuation)
                    peripheral.writeValue(Data(value), for: descriptor)
                }
            }
        }
    }

    func setNotifying(_ characteristic: GATTAttributeID, _ on: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in
                guard !done, let peripheral, targets.indices.contains(characteristic.raw),
                      case .characteristic(let target) = targets[characteristic.raw] else {
                    return continuation.resume(throwing: ATTError.invalidHandle)
                }
                notifyChanges[ObjectIdentifier(target), default: []].append(continuation)
                peripheral.setNotifyValue(on, for: target)
            }
        }
    }

    func disconnect() {
        queue.async { [self] in
            if let peripheral { bluetooth.disconnect(self, peripheral) }
            ended(ATTError.unlikelyError)
        }
    }

    func didConnect() {
        isConnected = true
        connecting?.resume()
        connecting = nil
    }

    private func sendUnsent() {
        guard let peripheral else { return }
        while !unsent.isEmpty, peripheral.canSendWriteWithoutResponse {
            let (characteristic, value) = unsent.removeFirst()
            peripheral.writeValue(value, for: characteristic, type: .withoutResponse)
        }
    }

    func ended(_ error: any Error) {
        guard !done else { return }
        done = true
        isConnected = false
        unsent = []
        let failure = (error as? CBATTError).map { ATTError(code: UInt8(clamping: $0.code.rawValue)) } ?? ATTError.unlikelyError
        connecting?.resume(throwing: failure)
        connecting = nil
        discovering?.continuation.resume(throwing: failure)
        discovering = nil
        for list in reads.values { list.forEach { $0.resume(throwing: failure) } }
        for list in writes.values { list.forEach { $0.resume(throwing: failure) } }
        for list in notifyChanges.values { list.forEach { $0.resume(throwing: failure) } }
        reads = [:]
        writes = [:]
        notifyChanges = [:]
        notificationSink.finish()
        if let peripheral { bluetooth.disconnect(self, peripheral) }
    }

    private func database() -> [GATTService] {
        targets = []
        return (peripheral?.services ?? []).compactMap { service -> GATTService? in
            guard let uuid = service.uuid.bleUUID else { return nil }
            let characteristics = (service.characteristics ?? []).compactMap { characteristic -> GATTCharacteristic? in
                guard let uuid = characteristic.uuid.bleUUID else { return nil }
                targets.append(.characteristic(characteristic))
                let id = GATTAttributeID(raw: targets.count - 1)
                let descriptors = (characteristic.descriptors ?? []).compactMap { descriptor -> GATTDescriptor? in
                    guard let uuid = descriptor.uuid.bleUUID else { return nil }
                    targets.append(.descriptor(descriptor))
                    return GATTDescriptor(id: GATTAttributeID(raw: targets.count - 1), uuid: uuid)
                }
                return GATTCharacteristic(id: id, uuid: uuid, properties: UInt8(characteristic.properties.rawValue & 0xFF),
                                          descriptors: descriptors)
            }
            return GATTService(uuid: uuid, primary: service.isPrimary, characteristics: characteristics)
        }
    }

    private func discovered(_ more: Int, error: (any Error)?) {
        guard var discovering else { return }
        if let error {
            self.discovering = nil
            return discovering.continuation.resume(throwing: (error as? CBATTError).map { ATTError(code: UInt8(clamping: $0.code.rawValue)) } ?? ATTError.unlikelyError)
        }
        discovering.pending += more - 1
        self.discovering = discovering
        if discovering.pending == 0 {
            self.discovering = nil
            discovering.continuation.resume()
        }
    }

    private static func attError(_ error: (any Error)?) -> ATTError? {
        guard let error else { return nil }
        return (error as? CBATTError).map { ATTError(code: UInt8(clamping: $0.code.rawValue)) } ?? .unlikelyError
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        sendUnsent()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        let services = peripheral.services ?? []
        services.forEach { peripheral.discoverCharacteristics(nil, for: $0) }
        discovered(services.count, error: error)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {
        let characteristics = error == nil ? service.characteristics ?? [] : []
        characteristics.forEach { peripheral.discoverDescriptors(for: $0) }
        discovered(characteristics.count, error: nil)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: (any Error)?) {
        discovered(0, error: nil)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        let key = ObjectIdentifier(characteristic)
        let value = [UInt8](characteristic.value ?? Data())
        if var waiting = reads[key], !waiting.isEmpty {
            let continuation = waiting.removeFirst()
            reads[key] = waiting
            if let failure = Self.attError(error) { continuation.resume(throwing: failure) } else { continuation.resume(returning: value) }
            return
        }
        guard error == nil, let index = targets.firstIndex(where: { if case .characteristic(let c) = $0 { c === characteristic } else { false } }) else { return }
        notificationSink.yield((GATTAttributeID(raw: index), value))
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: (any Error)?) {
        let key = ObjectIdentifier(descriptor)
        guard var waiting = reads[key], !waiting.isEmpty else { return }
        let continuation = waiting.removeFirst()
        reads[key] = waiting
        if let failure = Self.attError(error) { return continuation.resume(throwing: failure) }
        continuation.resume(returning: Self.bytes(of: descriptor.value))
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        finishWrite(ObjectIdentifier(characteristic), error)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor descriptor: CBDescriptor, error: (any Error)?) {
        finishWrite(ObjectIdentifier(descriptor), error)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: (any Error)?) {
        let key = ObjectIdentifier(characteristic)
        guard var waiting = notifyChanges[key], !waiting.isEmpty else { return }
        let continuation = waiting.removeFirst()
        notifyChanges[key] = waiting
        if let failure = Self.attError(error) { continuation.resume(throwing: failure) } else { continuation.resume() }
    }

    private func finishWrite(_ key: ObjectIdentifier, _ error: (any Error)?) {
        guard var waiting = writes[key], !waiting.isEmpty else { return }
        let continuation = waiting.removeFirst()
        writes[key] = waiting
        if let failure = Self.attError(error) { continuation.resume(throwing: failure) } else { continuation.resume() }
    }

    static func bytes(of value: Any?) -> [UInt8] {
        switch value {
        case let data as Data: return [UInt8](data)
        case let string as String: return Array(string.utf8)
        case let number as NSNumber: return le16(UInt16(truncatingIfNeeded: number.intValue))
        default: return []
        }
    }
}

// MARK: - Bridge & Multi-Device Coordinator

actor MacBluetoothBridge {
    static let limit = 12
    static let stale: Duration = .seconds(30)

    private struct Proxy {
        let chip: BLEProxyChip
        var lastSeen: ContinuousClock.Instant
    }

    private let port: UInt16
    private var bluetooth: MacBluetooth?
    private var androidOn = false
    private var sharing: Bool
    private var on = false
    private var proxies: [UUID: Proxy] = [:]
    private var starting: Set<UUID> = []
    private var pruning: Task<Void, Never>?
    private let logger = Logger(subsystem: "ly.miko.Miko", category: "Bluetooth")

    init(port: UInt16, sharing: Bool = true) {
        self.port = port
        self.sharing = sharing
    }

    func setAndroidBluetooth(_ on: Bool) async {
        androidOn = on
        await apply()
    }

    func setSharing(_ on: Bool) async {
        sharing = on
        await apply()
    }

    private func apply() async {
        let on = androidOn && sharing
        guard on != self.on else { return }
        self.on = on
        if on {
            let bluetooth = self.bluetooth ?? MacBluetooth { [weak self] id, advertisement, rssi in
                Task { await self?.seen(id, advertisement, rssi: rssi) }
            }
            self.bluetooth = bluetooth
            bluetooth.startScanning()
            pruning = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    await self?.prune()
                }
            }
            logger.notice("bluetooth: sharing Mac BLE devices on HCI port \(self.port)")
        } else {
            bluetooth?.stopScanning()
            pruning?.cancel()
            pruning = nil
            let chips = proxies.values.map(\.chip)
            proxies = [:]
            for chip in chips { await chip.close() }
        }
    }

    func stop() async {
        androidOn = false
        await apply()
    }

    static func isWorthShowing(_ advertisement: BLEAdvertisement) -> Bool {
        if advertisement.isAppleContinuity { return false }
        return advertisement.name?.isEmpty == false || !advertisement.serviceUUIDs.isEmpty
            || !advertisement.serviceData.isEmpty || advertisement.manufacturerData != nil
    }

    private func seen(_ id: UUID, _ advertisement: BLEAdvertisement, rssi: Int) async {
        guard on else { return }
        if var proxy = proxies[id] {
            proxy.lastSeen = .now
            proxies[id] = proxy
            await proxy.chip.update(advertisement)
            return
        }
        guard !starting.contains(id), proxies.count + starting.count < Self.limit, Self.isWorthShowing(advertisement),
              let bluetooth else { return }
        starting.insert(id)
        defer { starting.remove(id) }
        do {
            let chip = BLEProxyChip(chip: try HCIChip.connect(port: port), id: id, advertisement: advertisement) {
                bluetooth.link(to: id)
            }
            try await chip.start()
            guard on else { return await chip.close() }
            proxies[id] = Proxy(chip: chip, lastSeen: .now)
        } catch {
            logger.error("bluetooth: proxy start failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func prune() async {
        let now = ContinuousClock.now
        for (id, proxy) in proxies where now - proxy.lastSeen > Self.stale {
            guard await !proxy.chip.isConnected else { continue }
            proxies[id] = nil
            await proxy.chip.close()
        }
    }
}

/// Coordinates the Mac's CoreBluetooth BLE bridge so at most one running device
/// claims the host Bluetooth radio at a time in multi-device mode.
final class MikoBluetoothCoordinator {
    private var active: (device: String, bootID: String, port: UInt16, bridge: MacBluetoothBridge)?

    var activeDevice: String? { active?.device }

    func sync(runningEndpoints: [(device: String, bootID: String, port: UInt16)], preferredDevice: String?, enabled: Bool) {
        guard enabled else {
            stopActive()
            return
        }
        let chosen = preferredDevice.flatMap { id in runningEndpoints.first(where: { $0.device == id }) }
            ?? runningEndpoints.first
        guard let target = chosen else {
            stopActive()
            return
        }
        if let current = active, current.device == target.device, current.bootID == target.bootID, current.port == target.port {
            return
        }
        stopActive()
        let bridge = MacBluetoothBridge(port: target.port, sharing: true)
        active = (target.device, target.bootID, target.port, bridge)
        Task {
            await bridge.setAndroidBluetooth(true)
        }
    }

    func stopActive() {
        guard let current = active else { return }
        active = nil
        let bridge = current.bridge
        Task { await bridge.stop() }
    }
}
