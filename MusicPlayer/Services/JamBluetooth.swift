import CoreBluetooth
import Foundation

// Phones next to each other join a Jam over Bluetooth: no Wi-Fi, no signal and no link to send. The host's phone shows
// the Jam, a friend's phone finds it, and from then on it's one more way for JamLinkDriver to reach the other phone.
// Bluetooth is also the only thing that can wake a locked phone whose app iOS put to sleep.

/// What a nearby phone reads before it joins.
struct JamBeacon: Codable, Equatable, Sendable {
    var code: String
    var name: String
    var host: String
    /// The invite, which carries the Jam's key. Anyone close enough to read this can join, as on a shared Wi-Fi.
    var link: String

    /// Bluetooth doesn't carry more than 512 bytes in one value.
    var encoded: Data {
        var card = self
        for length in [40, 20, 8] {
            card.name = String(name.prefix(length))
            card.host = String(host.prefix(length))
            if let data = try? JSONEncoder().encode(card), data.count <= 512 { return data }
        }
        // If many endpoints or others inflated the invite link, compact to the top 3 endpoints so GATT never returns empty.
        if var compact = JamInvite(encoded: link) {
            compact.others = []
            compact.endpoints = Array(compact.endpoints.prefix(3))
            card.link = compact.encoded
            for length in [32, 16, 8] {
                card.name = String(name.prefix(length))
                card.host = String(host.prefix(length))
                if let data = try? JSONEncoder().encode(card), data.count <= 512 { return data }
            }
        }
        return Data()
    }

    init(code: String, name: String, host: String, link: String) {
        self.code = code
        self.name = name
        self.host = host
        self.link = link
    }

    init?(encoded: Data) {
        guard let card = try? JSONDecoder().decode(JamBeacon.self, from: encoded), !card.code.isEmpty else { return nil }
        self = card
    }
}

private enum JamGATT {
    static let service = CBUUID(string: "6D9A1C52-3E0B-4B57-9C5E-8F21D07A4A11")
    static let card = CBUUID(string: "6D9A1C52-3E0B-4B57-9C5E-8F21D07A4A12")
    static let toHost = CBUUID(string: "6D9A1C52-3E0B-4B57-9C5E-8F21D07A4A13")
    static let toGuest = CBUUID(string: "6D9A1C52-3E0B-4B57-9C5E-8F21D07A4A14")
}

// MARK: - The host's side

final class JamBluetoothHost: NSObject, CBPeripheralManagerDelegate, @unchecked Sendable {
    private struct Guest {
        let central: CBCentral
        let side: JamEndpoint
        var outbox = JamFraming.Outbox()
        var inbox = JamFraming.Inbox()
    }

    private let queue = DispatchQueue(label: "musejrm.jam-bluetooth-host", qos: .userInitiated)
    private let driver: JamLinkDriver
    private var manager: CBPeripheralManager?
    private var card: JamBeacon
    private var toGuest: CBMutableCharacteristic?
    private var guests: [UUID: Guest] = [:]

    init(card: JamBeacon, driver: JamLinkDriver) {
        self.card = card
        self.driver = driver
        super.init()
        manager = CBPeripheralManager(delegate: self, queue: queue)
    }

    func update(_ card: JamBeacon) { queue.async { self.card = card } }

    func stop() {
        queue.async { [self] in
            manager?.stopAdvertising()
            manager?.removeAllServices()
            manager?.delegate = nil
            manager = nil
            closeAll()
        }
    }

    private func closeAll() {
        guests.values.forEach { driver.closeSide($0.side) }
        guests.removeAll()
    }

    func peripheralManagerDidUpdateState(_ manager: CBPeripheralManager) {
        closeAll()
        guard manager.state == .poweredOn else { return }
        let toGuest = CBMutableCharacteristic(type: JamGATT.toGuest, properties: .notify, value: nil, permissions: .readable)
        let service = CBMutableService(type: JamGATT.service, primary: true)
        service.characteristics = [
            CBMutableCharacteristic(type: JamGATT.card, properties: .read, value: nil, permissions: .readable),
            CBMutableCharacteristic(type: JamGATT.toHost, properties: .writeWithoutResponse, value: nil, permissions: .writeable),
            toGuest
        ]
        self.toGuest = toGuest
        manager.removeAllServices()
        manager.add(service)
    }

    func peripheralManager(_ manager: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard error == nil else { return }
        manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [JamGATT.service]])
    }

    func peripheralManager(_ manager: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        let data = card.encoded
        guard request.offset <= data.count else { return manager.respond(to: request, withResult: .invalidOffset) }
        request.value = data.dropFirst(request.offset)
        manager.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ manager: CBPeripheralManager, central: CBCentral,
                           didSubscribeTo characteristic: CBCharacteristic) {
        let id = central.identifier
        if let old = guests[id] { driver.closeSide(old.side) }
        // Who it is shows with the first packet.
        let side = driver.openSide(port: JamLinkCore.bluetoothPort, peer: nil) { [weak self] packet in
            guard let self else { return }
            queue.async {
                self.guests[id]?.outbox.add(packet)
                self.pump(id)
            }
        }
        guests[id] = Guest(central: central, side: side)
    }

    func peripheralManager(_ manager: CBPeripheralManager, central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        if let guest = guests.removeValue(forKey: central.identifier) { driver.closeSide(guest.side) }
    }

    func peripheralManager(_ manager: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for request in requests {
            let id = request.central.identifier
            guard let piece = request.value, var guest = guests[id] else { continue }
            let packet = guest.inbox.add(piece)
            guests[id] = guest
            if let packet {
                driver.sideReceived(packet, from: guest.side)
            }
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers manager: CBPeripheralManager) {
        for id in guests.keys { pump(id) }
    }

    private func pump(_ id: UUID) {
        guard let manager, let toGuest, let central = guests[id]?.central else { return }
        while let piece = guests[id]?.outbox.next(size: central.maximumUpdateValueLength) {
            // False means Bluetooth is busy. It calls back when there's room.
            guard manager.updateValue(piece, for: toGuest, onSubscribedCentrals: [central]) else { return }
            guests[id]?.outbox.sent(piece)
        }
    }
}

// MARK: - The friend's side

final class JamBluetoothGuest: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    private struct Phone {
        let peripheral: CBPeripheral
        var card: JamBeacon?
        var cardReadAt: Date = .distantPast
        var lastSeen: Date
        var toHost: CBCharacteristic?
        var side: JamEndpoint?
        var outbox = JamFraming.Outbox()
        var inbox = JamFraming.Inbox()
    }

    private let queue = DispatchQueue(label: "musejrm.jam-bluetooth-guest", qos: .userInitiated)
    private var manager: CBCentralManager?
    private var phones: [UUID: Phone] = [:]
    /// The Jam this phone is in.
    private var joined: (code: String, driver: JamLinkDriver)?
    private var isBrowsing = false
    private var searchUntil = Date.distantPast
    private var round = 0

    /// Jams around this phone. Called on Bluetooth's own queue.
    var onFound: ([JamBeacon]) -> Void = { _ in }

    /// Shows Jams nearby for as long as the join screen is open.
    func setBrowsing(_ on: Bool) {
        queue.async { [self] in
            isBrowsing = on
            startIfNeeded()
            scan()
        }
    }

    /// Links this phone to the host of its Jam whenever the two are close.
    func join(code: String, driver: JamLinkDriver) {
        queue.async { [self] in
            if joined?.driver !== driver { leaveNow() }
            joined = (code, driver)
            startIfNeeded()
            look()
        }
    }

    /// Does nothing when this phone has moved on to another Jam by now.
    func leave(_ driver: JamLinkDriver) { queue.async { if self.joined?.driver === driver { self.leaveNow() } } }

    /// Searches again for a moment: the app is back on screen, or the host just went out of reach.
    func lookAgain() { queue.async { self.look() } }

    private func leaveNow() {
        joined = nil
        for (id, phone) in phones {
            close(id)
            manager?.cancelPeripheralConnection(phone.peripheral)
        }
        if !isBrowsing {
            phones.removeAll()
            report()
        }
        scan()
    }

    private func startIfNeeded() {
        guard manager == nil else { return }
        manager = CBCentralManager(delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    private var isLinked: Bool { phones.values.contains { $0.side != nil } }

    private func look() {
        guard let joined, !isLinked else { return }
        // Waiting for a phone Bluetooth already knows costs next to nothing and never gives up.
        for phone in phones.values where phone.card?.code == joined.code { connect(phone.peripheral) }
        searchUntil = Date().addingTimeInterval(20)
        scan()
    }

    private func connect(_ peripheral: CBPeripheral) {
        if peripheral.state == .connected {
            peripheral.discoverServices([JamGATT.service])
        } else if manager?.state == .poweredOn, peripheral.state == .disconnected {
            manager?.connect(peripheral)
        }
    }

    /// Searching is what uses power, so it stops as soon as there's a link, or after a short while without one.
    private func scan() {
        round += 1
        guard let manager, manager.state == .poweredOn else { return }
        manager.stopScan()
        // Keep a pending CoreBluetooth connection to any known host peripheral so reunited locked phones reconnect automatically.
        if let joined, !isLinked {
            for phone in phones.values where phone.card?.code == joined.code && phone.peripheral.state == .disconnected {
                manager.connect(phone.peripheral)
            }
        }
        let isSearching = joined != nil && !isLinked && Date() < searchUntil
        guard isBrowsing || isSearching else { return }
        manager.scanForPeripherals(withServices: [JamGATT.service])
        let current = round
        queue.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, round == current else { return }
            // Each new search reports every phone again, which is how the ones that left fall off the list.
            let old = phones.filter { $0.value.side == nil && Date().timeIntervalSince($0.value.lastSeen) > 20
                && $0.value.card?.code != self.joined?.code }
            for (id, phone) in old {
                self.manager?.cancelPeripheralConnection(phone.peripheral)
                phones[id] = nil
            }
            if !old.isEmpty { report() }
            scan()
        }
    }

    private func report() {
        var seen: Set<String> = []
        onFound(phones.values.compactMap(\.card).filter { seen.insert($0.code).inserted })
    }

    private func close(_ id: UUID) {
        if let side = phones[id]?.side { joined?.driver.closeSide(side) }
        phones[id]?.side = nil
        phones[id]?.toHost = nil
        phones[id]?.outbox = .init()
        phones[id]?.inbox = .init()
    }

    // MARK: Finding

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            look()
            scan()
        } else {
            phones.keys.forEach(close)
            phones.removeAll()
            report()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        let id = peripheral.identifier
        if var phone = phones[id] {
            phone.lastSeen = .now
            let isMine = joined != nil && phone.card?.code == joined?.code
            let staleWhileBrowsing = isBrowsing && Date().timeIntervalSince(phone.cardReadAt) > 15
            phones[id] = phone
            if phone.card != nil, !staleWhileBrowsing, !isMine || isLinked { return }
        } else {
            phones[id] = Phone(peripheral: peripheral, lastSeen: .now)
        }
        if peripheral.state == .disconnected { central.connect(peripheral) }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        peripheral.discoverServices([JamGATT.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        lost(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        lost(peripheral)
    }

    private func lost(_ peripheral: CBPeripheral) {
        let wasLinked = phones[peripheral.identifier]?.side != nil
        let isKnownHost = joined != nil && phones[peripheral.identifier]?.card?.code == joined?.code
        close(peripheral.identifier)
        if wasLinked {
            look()
        } else if isKnownHost, !isLinked {
            connect(peripheral)
        }
    }

    // MARK: Linking

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        close(peripheral.identifier)
        peripheral.discoverServices([JamGATT.service])
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == JamGATT.service }) else {
            manager?.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics([JamGATT.card, JamGATT.toHost, JamGATT.toGuest], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let card = service.characteristics?.first(where: { $0.uuid == JamGATT.card }) else {
            manager?.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.readValue(for: card)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let id = peripheral.identifier
        if characteristic.uuid == JamGATT.toGuest {
            guard error == nil, let value = characteristic.value, var phone = phones[id], let side = phone.side else { return }
            let packet = phone.inbox.add(value)
            phones[id] = phone
            if let packet {
                joined?.driver.sideReceived(packet, from: side)
            }
            return
        }
        guard characteristic.uuid == JamGATT.card else { return }
        guard error == nil, let value = characteristic.value, let card = JamBeacon(encoded: value) else {
            if phones[id]?.side == nil { manager?.cancelPeripheralConnection(peripheral) }
            return
        }
        phones[id]?.card = card
        phones[id]?.cardReadAt = .now
        report()
        guard let joined, joined.code == card.code, phones[id]?.side == nil,
              JamInvite(encoded: card.link)?.key == joined.driver.key,
              let toGuest = characteristic.service?.characteristics?.first(where: { $0.uuid == JamGATT.toGuest }) else {
            // Only here to read what the Jam is called.
            if phones[id]?.side == nil { manager?.cancelPeripheralConnection(peripheral) }
            return
        }
        peripheral.setNotifyValue(true, for: toGuest)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        let id = peripheral.identifier
        guard error == nil, characteristic.isNotifying, let joined, let link = phones[id]?.card?.link,
              let invite = JamInvite(encoded: link), phones[id]?.side == nil,
              let toHost = characteristic.service?.characteristics?.first(where: { $0.uuid == JamGATT.toHost }) else {
            if (error != nil || !characteristic.isNotifying), phones[id]?.side == nil {
                manager?.cancelPeripheralConnection(peripheral)
            }
            return
        }
        guard var phone = phones[id] else { return }
        phone.toHost = toHost
        phone.side = joined.driver.openSide(port: JamLinkCore.bluetoothPort, peer: invite.peerID) { [weak self] packet in
            guard let self else { return }
            queue.async {
                self.phones[id]?.outbox.add(packet)
                self.pump(id)
            }
        }
        phones[id] = phone
        // Also learn the host's internet address, so the Jam carries on when the phones move apart.
        joined.driver.add(invite)
        scan()
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) { pump(peripheral.identifier) }

    private func pump(_ id: UUID) {
        guard let phone = phones[id], let toHost = phone.toHost else { return }
        let size = phone.peripheral.maximumWriteValueLength(for: .withoutResponse)
        while phone.peripheral.canSendWriteWithoutResponse, let piece = phones[id]?.outbox.next(size: size) {
            phone.peripheral.writeValue(piece, for: toHost, type: .withoutResponse)
            phones[id]?.outbox.sent(piece)
        }
    }
}
