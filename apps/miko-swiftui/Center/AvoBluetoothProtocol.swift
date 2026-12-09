// SPDX-License-Identifier: Apache-2.0
// Adapted from Avo BLEAdvertisement.swift, BLEPairing.swift, GATTServer.swift,
// and HCIChip.swift (Copyright 2026 Avo contributors, Apache-2.0).

import CommonCrypto
import CryptoKit
import Darwin
import Foundation

// MARK: - BLE UUID & Advertising

struct BLEUUID: Hashable, Sendable, CustomStringConvertible {
    let bytes: [UInt8]

    private static let base: [UInt8] = [
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
        0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB,
    ]

    init(_ short: UInt16) {
        bytes = [UInt8(short >> 8), UInt8(short & 0xFF)]
    }

    init?(bigEndian: [UInt8]) {
        let full = bigEndian.count == 4 ? bigEndian + Array(Self.base[4...]) : bigEndian
        switch full.count {
        case 2:
            bytes = full
        case 16:
            let onBase = Array(full[4...]) == Array(Self.base[4...]) && full[0] == 0 && full[1] == 0
            bytes = onBase ? Array(full[2..<4]) : full
        default:
            return nil
        }
    }

    init?(littleEndian: [UInt8]) {
        guard littleEndian.count == 2 || littleEndian.count == 16 else { return nil }
        self.init(bigEndian: littleEndian.reversed())
    }

    var littleEndian: [UInt8] { bytes.reversed() }
    var short: UInt16? { bytes.count == 2 ? UInt16(bytes[0]) << 8 | UInt16(bytes[1]) : nil }

    var description: String {
        if let short { return String(format: "%04X", short) }
        let hex = bytes.map { String(format: "%02X", $0) }.joined()
        let parts = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { range in
            String(hex[hex.index(hex.startIndex, offsetBy: range.lowerBound)..<hex.index(hex.startIndex, offsetBy: range.upperBound)])
        }
        return parts.joined(separator: "-")
    }
}

struct BLEAdvertisement: Equatable, Sendable {
    struct ServiceData: Equatable, Sendable {
        let uuid: BLEUUID
        let data: [UInt8]
    }

    var name: String?
    var serviceUUIDs: [BLEUUID] = []
    var manufacturerData: [UInt8]?
    var serviceData: [ServiceData] = []
    var txPower: Int8?
    var connectable = true

    static let capacity = 31

    var isAppleContinuity: Bool {
        guard let manufacturerData, manufacturerData.count >= 2,
              manufacturerData[0] == 0x4C, manufacturerData[1] == 0x00 else { return false }
        return name == nil && serviceUUIDs.isEmpty && serviceData.isEmpty
    }

    func payloads() -> (advertising: [UInt8], scanResponse: [UInt8]) {
        var advertising: [UInt8] = []
        var scanResponse: [UInt8] = []
        func place(_ structure: [UInt8]) -> Bool {
            if advertising.count + structure.count <= Self.capacity {
                advertising += structure
            } else if scanResponse.count + structure.count <= Self.capacity {
                scanResponse += structure
            } else {
                return false
            }
            return true
        }
        func structure(_ type: UInt8, _ data: [UInt8]) -> [UInt8] { [UInt8(data.count + 1), type] + data }

        _ = place(structure(0x01, [0x06]))
        let short = serviceUUIDs.filter { $0.short != nil }
        let long = serviceUUIDs.filter { $0.short == nil }
        for (uuids, complete, incomplete) in [(short, UInt8(0x03), UInt8(0x02)), (long, UInt8(0x07), UInt8(0x06))] where !uuids.isEmpty {
            var list = uuids
            while !list.isEmpty, !place(structure(list.count == uuids.count ? complete : incomplete, list.flatMap(\.littleEndian))) {
                list.removeLast()
            }
        }
        if let manufacturerData { _ = place(structure(0xFF, manufacturerData)) }
        for item in serviceData {
            _ = place(structure(item.uuid.short != nil ? 0x16 : 0x21, item.uuid.littleEndian + item.data))
        }
        if let txPower { _ = place(structure(0x0A, [UInt8(bitPattern: txPower)])) }
        if let name, !name.isEmpty, !place(structure(0x09, Array(name.utf8))) {
            let room = max(Self.capacity - advertising.count, Self.capacity - scanResponse.count) - 2
            var shortened = ""
            for character in name {
                guard shortened.utf8.count + String(character).utf8.count <= room else { break }
                shortened.append(character)
            }
            if !shortened.isEmpty { _ = place(structure(0x08, Array(shortened.utf8))) }
        }
        return (advertising, scanResponse)
    }
}

// MARK: - BLE Pairing (LE Legacy Just Works)

struct BLEPairing {
    enum Code {
        static let pairingRequest: UInt8 = 0x01
        static let pairingResponse: UInt8 = 0x02
        static let pairingConfirm: UInt8 = 0x03
        static let pairingRandom: UInt8 = 0x04
        static let pairingFailed: UInt8 = 0x05
        static let encryptionInformation: UInt8 = 0x06
        static let centralIdentification: UInt8 = 0x07
    }

    enum Failure {
        static let confirmValueFailed: UInt8 = 0x04
        static let encryptionKeySize: UInt8 = 0x06
        static let unspecifiedReason: UInt8 = 0x08
    }

    struct Address: Equatable, Sendable {
        let type: UInt8
        let bytes: [UInt8]
    }

    struct Key: Equatable, Sendable {
        let ltk: [UInt8]
        let ediv: [UInt8]
        let rand: [UInt8]

        static func derived(for address: [UInt8]) -> Key {
            let digest = Array(SHA256.hash(data: Data("ly.miko.ble-proxy.ltk".utf8) + Data(address)))
            return Key(ltk: Array(digest[0..<16]), ediv: Array(digest[16..<18]), rand: Array(digest[18..<26]))
        }
    }

    let local: Address
    let peer: Address
    private(set) var key: Key
    private var request: [UInt8]?
    private var response: [UInt8]?
    private var peerConfirm: [UInt8]?
    private var localRandom: [UInt8] = []
    private var keySize = 16
    private(set) var shortTermKey: [UInt8]?
    private(set) var distributesKey = false

    init(local: Address, peer: Address, key: Key) {
        self.local = local
        self.peer = peer
        self.key = key
    }

    mutating func received(_ pdu: [UInt8], random: () -> [UInt8] = { (0..<16).map { _ in UInt8.random(in: .min ... .max) } }) -> [UInt8]? {
        guard let code = pdu.first else { return nil }
        switch code {
        case Code.pairingRequest where pdu.count == 7:
            reset()
            let (authentication, maxKeySize, responderKeys) = (pdu[3], Int(pdu[4]), pdu[6])
            guard maxKeySize >= 7 else { return Self.failed(Failure.encryptionKeySize) }
            keySize = min(maxKeySize, 16)
            let bonding = authentication & 0x03 == 0x01
            distributesKey = bonding && responderKeys & 0x01 != 0
            let answer: [UInt8] = [
                Code.pairingResponse, 0x03, 0x00, bonding ? 0x01 : 0x00, UInt8(keySize), 0x00,
                distributesKey ? 0x01 : 0x00,
            ]
            request = pdu
            response = answer
            return answer
        case Code.pairingConfirm where pdu.count == 17:
            guard let request, let response else { return Self.failed(Failure.unspecifiedReason) }
            peerConfirm = Array(pdu[1...])
            localRandom = random()
            return [Code.pairingConfirm] + Self.c1(Self.zeroKey, localRandom, request: request, response: response,
                                                   initiator: peer, responder: local)
        case Code.pairingRandom where pdu.count == 17:
            guard let request, let response, let peerConfirm else { return Self.failed(Failure.unspecifiedReason) }
            let peerRandom = Array(pdu[1...])
            guard Self.c1(Self.zeroKey, peerRandom, request: request, response: response, initiator: peer, responder: local) == peerConfirm else {
                reset()
                return Self.failed(Failure.confirmValueFailed)
            }
            shortTermKey = Self.masked(Self.s1(Self.zeroKey, localRandom, peerRandom), size: keySize)
            return [Code.pairingRandom] + localRandom
        case Code.pairingFailed:
            reset()
            return nil
        case Code.pairingRequest, Code.pairingConfirm, Code.pairingRandom:
            return Self.failed(Failure.unspecifiedReason)
        default:
            return nil
        }
    }

    func key(rand: [UInt8], ediv: [UInt8]) -> [UInt8]? {
        if let shortTermKey, rand.allSatisfy({ $0 == 0 }), ediv.allSatisfy({ $0 == 0 }) { return shortTermKey }
        return rand == key.rand && ediv == key.ediv ? Self.masked(key.ltk, size: keySize) : nil
    }

    mutating func encrypted() -> [[UInt8]] {
        guard shortTermKey != nil else { return [] }
        shortTermKey = nil
        defer { distributesKey = false }
        guard distributesKey else { return [] }
        return [
            [Code.encryptionInformation] + Self.masked(key.ltk, size: keySize),
            [Code.centralIdentification] + key.ediv + key.rand,
        ]
    }

    private mutating func reset() {
        request = nil
        response = nil
        peerConfirm = nil
        shortTermKey = nil
        distributesKey = false
    }

    static func failed(_ reason: UInt8) -> [UInt8] { [Code.pairingFailed, reason] }
    static let zeroKey = [UInt8](repeating: 0, count: 16)

    static func masked(_ key: [UInt8], size: Int) -> [UInt8] {
        key.enumerated().map { $0.offset < size ? $0.element : 0 }
    }

    static func e(_ key: [UInt8], _ data: [UInt8]) -> [UInt8] {
        let key = Array(key.reversed()), data = Array(data.reversed())
        var out = [UInt8](repeating: 0, count: 16)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                             key, 16, nil, data, 16, &out, 16, &moved)
        precondition(status == kCCSuccess && moved == 16, "AES-128 failed")
        return out.reversed()
    }

    static func c1(_ key: [UInt8], _ r: [UInt8], request: [UInt8], response: [UInt8],
                   initiator: Address, responder: Address) -> [UInt8] {
        let p1 = [initiator.type, responder.type] + request + response
        let p2 = responder.bytes + initiator.bytes + [0, 0, 0, 0]
        let first = e(key, zip(r, p1).map { $0 ^ $1 })
        return e(key, zip(first, p2).map { $0 ^ $1 })
    }

    static func s1(_ key: [UInt8], _ r1: [UInt8], _ r2: [UInt8]) -> [UInt8] {
        e(key, Array(r2[0..<8]) + Array(r1[0..<8]))
    }
}

// MARK: - GATT Server

struct GATTAttributeID: Hashable, Sendable {
    let raw: Int
}

struct GATTDescriptor: Equatable, Sendable {
    let id: GATTAttributeID
    let uuid: BLEUUID
}

struct GATTCharacteristic: Equatable, Sendable {
    let id: GATTAttributeID
    let uuid: BLEUUID
    let properties: UInt8
    var descriptors: [GATTDescriptor] = []
}

struct GATTService: Equatable, Sendable {
    let uuid: BLEUUID
    var primary = true
    var characteristics: [GATTCharacteristic] = []
}

struct ATTError: Error, Equatable {
    let code: UInt8

    static let invalidHandle = ATTError(code: 0x01)
    static let readNotPermitted = ATTError(code: 0x02)
    static let writeNotPermitted = ATTError(code: 0x03)
    static let requestNotSupported = ATTError(code: 0x06)
    static let invalidOffset = ATTError(code: 0x07)
    static let attributeNotFound = ATTError(code: 0x0A)
    static let invalidAttributeValueLength = ATTError(code: 0x0D)
    static let unlikelyError = ATTError(code: 0x0E)
    static let unsupportedGroupType = ATTError(code: 0x10)
}

protocol GATTRemote: AnyObject, Sendable {
    func discover() async throws -> [GATTService]
    func read(_ attribute: GATTAttributeID) async throws -> [UInt8]
    func write(_ attribute: GATTAttributeID, _ value: [UInt8], withResponse: Bool) async throws
    func setNotifying(_ characteristic: GATTAttributeID, _ on: Bool) async throws
    var notifications: AsyncStream<(GATTAttributeID, [UInt8])> { get }
    var mtu: Int { get }
    func disconnect()
}

extension GATTRemote {
    var mtu: Int { GATTServer.serverMTU }
}

struct ATTDatabase {
    enum Value: Equatable {
        case fixed([UInt8])
        case characteristic(GATTAttributeID, properties: UInt8)
        case descriptor(GATTAttributeID)
        case configuration(GATTAttributeID)
    }

    struct Attribute: Equatable {
        let handle: UInt16
        let type: BLEUUID
        let value: Value
        var groupEnd: UInt16 = 0
    }

    static let primaryService = BLEUUID(0x2800)
    static let secondaryService = BLEUUID(0x2801)
    static let characteristic = BLEUUID(0x2803)
    static let clientConfiguration = BLEUUID(0x2902)

    private(set) var attributes: [Attribute] = []

    init(name: String, services: [GATTService]) {
        var service = begin(GATTService(uuid: BLEUUID(0x1800)))
        addFixed(BLEUUID(0x2A00), properties: 0x02, Array(name.utf8))
        addFixed(BLEUUID(0x2A01), properties: 0x02, [0x00, 0x00])
        end(service)
        end(begin(GATTService(uuid: BLEUUID(0x1801))))
        for remote in services where remote.uuid != BLEUUID(0x1800) && remote.uuid != BLEUUID(0x1801) {
            service = begin(remote)
            for characteristic in remote.characteristics {
                let declaration = nextHandle
                attributes.append(Attribute(
                    handle: declaration, type: Self.characteristic,
                    value: .fixed([characteristic.properties] + le16(declaration + 1) + characteristic.uuid.littleEndian)))
                attributes.append(Attribute(
                    handle: nextHandle, type: characteristic.uuid,
                    value: .characteristic(characteristic.id, properties: characteristic.properties)))
                for descriptor in characteristic.descriptors where descriptor.uuid != Self.clientConfiguration {
                    attributes.append(Attribute(handle: nextHandle, type: descriptor.uuid, value: .descriptor(descriptor.id)))
                }
                if characteristic.properties & 0x30 != 0 {
                    attributes.append(Attribute(handle: nextHandle, type: Self.clientConfiguration, value: .configuration(characteristic.id)))
                }
            }
            end(service)
        }
    }

    func attribute(_ handle: UInt16) -> Attribute? {
        guard handle >= 1, Int(handle) <= attributes.count else { return nil }
        return attributes[Int(handle) - 1]
    }

    func valueHandle(of characteristic: GATTAttributeID) -> UInt16? {
        attributes.first { if case .characteristic(characteristic, _) = $0.value { true } else { false } }?.handle
    }

    func inRange(_ start: UInt16, _ end: UInt16) -> ArraySlice<Attribute> {
        guard start >= 1, start <= end, Int(start) <= attributes.count else { return [] }
        return attributes[Int(start) - 1..<min(Int(end), attributes.count)]
    }

    private var nextHandle: UInt16 { UInt16(attributes.count + 1) }

    private mutating func begin(_ service: GATTService) -> Int {
        attributes.append(Attribute(
            handle: nextHandle, type: service.primary ? Self.primaryService : Self.secondaryService,
            value: .fixed(service.uuid.littleEndian)))
        return attributes.count - 1
    }

    private mutating func end(_ declaration: Int) {
        attributes[declaration].groupEnd = UInt16(attributes.count)
    }

    private mutating func addFixed(_ uuid: BLEUUID, properties: UInt8, _ value: [UInt8]) {
        let declaration = nextHandle
        attributes.append(Attribute(
            handle: declaration, type: Self.characteristic,
            value: .fixed([properties] + le16(declaration + 1) + uuid.littleEndian)))
        attributes.append(Attribute(handle: nextHandle, type: uuid, value: .fixed(value)))
    }
}

func le16(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8)] }

private func readLE16(_ bytes: ArraySlice<UInt8>, at offset: Int) -> UInt16? {
    let index = bytes.startIndex + offset
    guard index + 1 < bytes.endIndex else { return nil }
    return UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8
}

actor GATTServer {
    let database: ATTDatabase
    private let remote: any GATTRemote
    private(set) var mtu = 23
    static let serverMTU = 517
    let offeredMTU: Int
    private var configuration: [GATTAttributeID: UInt16] = [:]
    private var lastRead: [UInt16: [UInt8]] = [:]
    private var prepared: [(handle: UInt16, offset: Int, value: [UInt8])] = []

    init(database: ATTDatabase, remote: any GATTRemote, deviceMTU: Int = GATTServer.serverMTU) {
        self.database = database
        self.remote = remote
        offeredMTU = max(23, min(deviceMTU, Self.serverMTU))
    }

    func handle(_ pdu: [UInt8]) async -> [UInt8]? {
        guard let opcode = pdu.first else { return nil }
        let body = pdu.dropFirst()
        do {
            switch opcode {
            case 0x02: return exchangeMTU(body)
            case 0x04: return try findInformation(body)
            case 0x06: return try findByTypeValue(body)
            case 0x08: return try await readByType(body)
            case 0x0A: return try await read(body, blob: false)
            case 0x0C: return try await read(body, blob: true)
            case 0x10: return try readByGroupType(body)
            case 0x12: return try await write(body, withResponse: true)
            case 0x16: return try prepareWrite(body)
            case 0x18: return try await executeWrite(body)
            case 0x52:
                _ = try? await write(body, withResponse: false)
                return nil
            case 0x1E: return nil
            default:
                if opcode & 0x40 != 0 { return nil }
                throw ATTError.requestNotSupported
            }
        } catch {
            let code = (error as? ATTError)?.code ?? ATTError.unlikelyError.code
            return [0x01, opcode] + le16(readLE16(body, at: 0) ?? 0) + [code]
        }
    }

    func outgoing(_ characteristic: GATTAttributeID, _ value: [UInt8]) -> [UInt8]? {
        guard let handle = database.valueHandle(of: characteristic), let configured = configuration[characteristic] else { return nil }
        let opcode: UInt8 = configured & 0x1 != 0 ? 0x1B : configured & 0x2 != 0 ? 0x1D : 0
        guard opcode != 0 else { return nil }
        return [opcode] + le16(handle) + Array(value.prefix(mtu - 3))
    }

    private func exchangeMTU(_ body: ArraySlice<UInt8>) -> [UInt8] {
        if let client = readLE16(body, at: 0) { mtu = max(23, min(Int(client), offeredMTU)) }
        return [0x03] + le16(UInt16(offeredMTU))
    }

    private func range(_ body: ArraySlice<UInt8>) throws -> (UInt16, UInt16) {
        guard let start = readLE16(body, at: 0), let end = readLE16(body, at: 2), start >= 1, start <= end else {
            throw ATTError.invalidHandle
        }
        return (start, end)
    }

    private func findInformation(_ body: ArraySlice<UInt8>) throws -> [UInt8] {
        let (start, end) = try range(body)
        let found = database.inRange(start, end)
        guard let first = found.first else { throw ATTError.attributeNotFound }
        let format: UInt8 = first.type.short != nil ? 0x01 : 0x02
        var response: [UInt8] = [0x05, format]
        for attribute in found where (attribute.type.short != nil) == (format == 0x01) {
            let entry = le16(attribute.handle) + attribute.type.littleEndian
            guard response.count + entry.count <= mtu else { break }
            response += entry
        }
        return response
    }

    private func findByTypeValue(_ body: ArraySlice<UInt8>) throws -> [UInt8] {
        let (start, end) = try range(body)
        guard let type = readLE16(body, at: 4) else { throw ATTError.invalidHandle }
        let value = Array(body.dropFirst(6))
        var response: [UInt8] = [0x07]
        for attribute in database.inRange(start, end) where attribute.type == BLEUUID(type) && attribute.value == .fixed(value) {
            guard response.count + 4 <= mtu else { break }
            response += le16(attribute.handle) + le16(attribute.groupEnd == 0 ? attribute.handle : attribute.groupEnd)
        }
        guard response.count > 1 else { throw ATTError.attributeNotFound }
        return response
    }

    private func readByType(_ body: ArraySlice<UInt8>) async throws -> [UInt8] {
        let (start, end) = try range(body)
        guard let type = BLEUUID(littleEndian: Array(body.dropFirst(4))) else { throw ATTError.invalidHandle }
        let found = database.inRange(start, end).filter { $0.type == type }
        guard let first = found.first else { throw ATTError.attributeNotFound }
        guard case .fixed = first.value else {
            let value = try await value(of: first)
            let entry = Array(value.prefix(min(mtu - 4, 253)))
            return [0x09, UInt8(entry.count + 2)] + le16(first.handle) + entry
        }
        var response: [UInt8] = [0x09, 0]
        var length: Int?
        for attribute in found {
            guard case .fixed(let value) = attribute.value else { break }
            let entry = le16(attribute.handle) + value.prefix(min(mtu - 4, 253))
            if let length, entry.count != length { break }
            guard response.count + entry.count <= mtu else { break }
            length = entry.count
            response += entry
        }
        response[1] = UInt8(length ?? 0)
        return response
    }

    private func readByGroupType(_ body: ArraySlice<UInt8>) throws -> [UInt8] {
        let (start, end) = try range(body)
        guard let type = BLEUUID(littleEndian: Array(body.dropFirst(4))) else { throw ATTError.invalidHandle }
        guard type == ATTDatabase.primaryService || type == ATTDatabase.secondaryService else { throw ATTError.unsupportedGroupType }
        var response: [UInt8] = [0x11, 0]
        var length: Int?
        for attribute in database.inRange(start, end) where attribute.type == type {
            guard case .fixed(let uuid) = attribute.value else { continue }
            let entry = le16(attribute.handle) + le16(attribute.groupEnd) + uuid
            if let length, entry.count != length { break }
            guard response.count + entry.count <= mtu else { break }
            length = entry.count
            response += entry
        }
        guard let length else { throw ATTError.attributeNotFound }
        response[1] = UInt8(length)
        return response
    }

    private func read(_ body: ArraySlice<UInt8>, blob: Bool) async throws -> [UInt8] {
        guard let handle = readLE16(body, at: 0), let attribute = database.attribute(handle) else { throw ATTError.invalidHandle }
        let offset = blob ? Int(readLE16(body, at: 2) ?? 0) : 0
        let value: [UInt8]
        if blob, offset > 0, let cached = lastRead[handle] {
            value = cached
        } else {
            value = try await self.value(of: attribute)
            lastRead[handle] = value
        }
        guard offset <= value.count else { throw ATTError.invalidOffset }
        return [blob ? 0x0D : 0x0B] + value[offset...].prefix(mtu - 1)
    }

    private func value(of attribute: ATTDatabase.Attribute) async throws -> [UInt8] {
        switch attribute.value {
        case .fixed(let value): return value
        case .characteristic(let id, let properties):
            guard properties & 0x02 != 0 else { throw ATTError.readNotPermitted }
            return try await remote.read(id)
        case .descriptor(let id): return try await remote.read(id)
        case .configuration(let id): return le16(configuration[id] ?? 0)
        }
    }

    private func write(_ body: ArraySlice<UInt8>, withResponse: Bool) async throws -> [UInt8] {
        guard let handle = readLE16(body, at: 0), let attribute = database.attribute(handle) else { throw ATTError.invalidHandle }
        try await write(attribute, Array(body.dropFirst(2)), withResponse: withResponse)
        return [0x13]
    }

    private func write(_ attribute: ATTDatabase.Attribute, _ value: [UInt8], withResponse: Bool) async throws {
        lastRead[attribute.handle] = nil
        switch attribute.value {
        case .fixed: throw ATTError.writeNotPermitted
        case .characteristic(let id, let properties):
            guard properties & 0x0C != 0 else { throw ATTError.writeNotPermitted }
            let request = properties & 0x08 != 0 && (withResponse || properties & 0x04 == 0)
            try await remote.write(id, value, withResponse: request)
        case .descriptor(let id):
            try await remote.write(id, value, withResponse: true)
        case .configuration(let id):
            guard value.count == 2 else { throw ATTError.invalidAttributeValueLength }
            let bits = UInt16(value[0]) | UInt16(value[1]) << 8
            try await remote.setNotifying(id, bits & 0x3 != 0)
            configuration[id] = bits
        }
    }

    private func prepareWrite(_ body: ArraySlice<UInt8>) throws -> [UInt8] {
        guard let handle = readLE16(body, at: 0), let offset = readLE16(body, at: 2) else { throw ATTError.invalidHandle }
        guard database.attribute(handle) != nil else { throw ATTError.invalidHandle }
        prepared.append((handle, Int(offset), Array(body.dropFirst(4))))
        return [0x17] + body
    }

    private func executeWrite(_ body: ArraySlice<UInt8>) async throws -> [UInt8] {
        let queue = prepared
        prepared = []
        guard body.first == 0x01 else { return [0x19] }
        for handle in Array(Set(queue.map(\.handle))).sorted() {
            var value: [UInt8] = []
            for part in queue.filter({ $0.handle == handle }).sorted(by: { $0.offset < $1.offset }) {
                guard part.offset <= value.count else { throw ATTError.invalidOffset }
                value = Array(value.prefix(part.offset)) + part.value
            }
            guard let attribute = database.attribute(handle) else { throw ATTError.invalidHandle }
            try await write(attribute, value, withResponse: true)
        }
        return [0x19]
    }
}

// MARK: - HCI TCP Client

enum HCIOpcode {
    static let disconnect: UInt16 = 0x0406
    static let setEventMask: UInt16 = 0x0C01
    static let reset: UInt16 = 0x0C03
    static let readBufferSize: UInt16 = 0x1005
    static let leSetEventMask: UInt16 = 0x2001
    static let leReadBufferSize: UInt16 = 0x2002
    static let leSetRandomAddress: UInt16 = 0x2005
    static let leSetAdvertisingParameters: UInt16 = 0x2006
    static let leSetAdvertisingData: UInt16 = 0x2008
    static let leSetScanResponseData: UInt16 = 0x2009
    static let leSetAdvertisingEnable: UInt16 = 0x200A
    static let leLongTermKeyRequestReply: UInt16 = 0x201A
    static let leLongTermKeyRequestNegativeReply: UInt16 = 0x201B
}

actor HCIChip {
    enum Packet: Sendable, Equatable {
        case event(code: UInt8, parameters: [UInt8])
        case acl(handle: UInt16, boundary: UInt8, data: [UInt8])
    }

    enum ChipError: Error {
        case closed
        case posix(Int32)
        case timedOut(UInt16)
        case commandFailed(UInt16, UInt8)
        case malformed(UInt8)
    }

    nonisolated let packets: AsyncStream<Packet>
    private let packetSink: AsyncStream<Packet>.Continuation
    private let fd: Int32
    private let ioQueue = DispatchQueue(label: "ly.miko.bluetooth.hci")
    private var readSource: DispatchSourceRead?
    private var readBuffer: [UInt8] = []
    private var pending: (opcode: UInt16, continuation: CheckedContinuation<[UInt8], any Error>)?
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var closed = false
    private static let commandTimeout: Duration = .seconds(5)

    static func connect(port: UInt16) throws -> HCIChip {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ChipError.posix(errno) }
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            let code = errno
            Darwin.close(fd)
            throw ChipError.posix(code)
        }
        return HCIChip(fd: fd)
    }

    private init(fd: Int32) {
        self.fd = fd
        (packets, packetSink) = AsyncStream.makeStream(of: Packet.self)
    }

    func start() {
        guard readSource == nil, !closed else { return }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainSocket()
        }
        source.setCancelHandler { [fd] in
            Darwin.close(fd)
        }
        readSource = source
        source.resume()
    }

    private nonisolated func drainSocket() {
        var temp = [UInt8](repeating: 0, count: 4096)
        let readCount = temp.withUnsafeMutableBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return -1 }
            return Darwin.read(fd, base, ptr.count)
        }
        if readCount <= 0 {
            Task { await self.close() }
            return
        }
        let chunk = Array(temp.prefix(readCount))
        Task { await self.consume(chunk) }
    }

    private func consume(_ chunk: [UInt8]) {
        guard !closed else { return }
        readBuffer.append(contentsOf: chunk)
        while !readBuffer.isEmpty {
            let indicator = readBuffer[0]
            switch indicator {
            case 0x04:
                guard readBuffer.count >= 3 else { return }
                let len = Int(readBuffer[2])
                guard readBuffer.count >= 3 + len else { return }
                let eventCode = readBuffer[1]
                let parameters = Array(readBuffer[3..<(3 + len)])
                readBuffer.removeFirst(3 + len)
                received(event: eventCode, parameters)
            case 0x02:
                guard readBuffer.count >= 5 else { return }
                let len = Int(readBuffer[3]) | (Int(readBuffer[4]) << 8)
                guard readBuffer.count >= 5 + len else { return }
                let handle = (UInt16(readBuffer[1]) | (UInt16(readBuffer[2]) << 8)) & 0x0FFF
                let boundary = (readBuffer[2] >> 4) & 0x3
                let data = Array(readBuffer[5..<(5 + len)])
                readBuffer.removeFirst(5 + len)
                packetSink.yield(.acl(handle: handle, boundary: boundary, data: data))
            default:
                close()
                return
            }
        }
    }

    @discardableResult
    func command(_ opcode: UInt16, _ parameters: [UInt8] = []) async throws -> [UInt8] {
        while busy { await withCheckedContinuation { waiting.append($0) } }
        busy = true
        defer {
            busy = false
            if !waiting.isEmpty { waiting.removeFirst().resume() }
        }
        guard !closed else { throw ChipError.closed }
        let packet = [0x01, UInt8(opcode & 0xFF), UInt8(opcode >> 8), UInt8(parameters.count)] + parameters
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: Self.commandTimeout)
            await self?.fail(opcode, ChipError.timedOut(opcode))
        }
        defer { timeout.cancel() }
        let response = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[UInt8], any Error>) in
            pending = (opcode, continuation)
            writePacket(packet, onError: { [weak self] error in
                Task { await self?.fail(opcode, error) }
            })
        }
        guard let status = response.first else { return [] }
        guard status == 0 else { throw ChipError.commandFailed(opcode, status) }
        return Array(response.dropFirst())
    }

    func send(acl handle: UInt16, boundary: UInt8, _ data: [UInt8]) async throws {
        guard !closed else { throw ChipError.closed }
        let header: [UInt8] = [
            0x02,
            UInt8(handle & 0xFF),
            UInt8((handle >> 8) & 0x0F) | (boundary << 4),
            UInt8(data.count & 0xFF),
            UInt8(data.count >> 8),
        ]
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            writePacket(header + data, onError: { error in
                continuation.resume(throwing: error)
            }, onSent: {
                continuation.resume()
            })
        }
    }

    private nonisolated func writePacket(_ bytes: [UInt8],
                                         onError: @escaping @Sendable (any Error) -> Void,
                                         onSent: (@Sendable () -> Void)? = nil) {
        ioQueue.async { [fd] in
            var sent = 0
            while sent < bytes.count {
                let written = bytes.withUnsafeBytes { ptr -> Int in
                    guard let base = ptr.baseAddress else { return -1 }
                    return Darwin.write(fd, base.advanced(by: sent), bytes.count - sent)
                }
                if written <= 0 {
                    onError(ChipError.posix(errno))
                    return
                }
                sent += written
            }
            onSent?()
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        if let source = readSource {
            readSource = nil
            source.cancel()
        } else {
            Darwin.close(fd)
        }
        packetSink.finish()
        if let pending {
            self.pending = nil
            pending.continuation.resume(throwing: ChipError.closed)
        }
        while !waiting.isEmpty {
            waiting.removeFirst().resume()
        }
    }

    private func received(event code: UInt8, _ parameters: [UInt8]) {
        switch code {
        case 0x0E where parameters.count >= 3:
            let opcode = UInt16(parameters[1]) | (UInt16(parameters[2]) << 8)
            if opcode != 0 { finish(opcode, Array(parameters.dropFirst(3))) }
        case 0x0F where parameters.count >= 4:
            let opcode = UInt16(parameters[2]) | (UInt16(parameters[3]) << 8)
            if opcode != 0 { finish(opcode, [parameters[0]]) }
        default:
            packetSink.yield(.event(code: code, parameters: parameters))
        }
    }

    private func finish(_ opcode: UInt16, _ response: [UInt8]) {
        guard let pending, pending.opcode == opcode else { return }
        self.pending = nil
        pending.continuation.resume(returning: response)
    }

    private func fail(_ opcode: UInt16, _ error: any Error) {
        guard let pending, pending.opcode == opcode else { return }
        self.pending = nil
        pending.continuation.resume(throwing: error)
    }
}
