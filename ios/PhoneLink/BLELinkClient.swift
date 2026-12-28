import CoreBluetooth
import Foundation

/// BLE transport. The Android head unit advertises the GATT service and the
/// iPhone connects as a central, which allows iOS to rediscover it in background.
final class BLELinkClient: NSObject {

    static let serviceUUID = CBUUID(string: "7E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let gpsUUID     = CBUUID(string: "7E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    static let trackUUID   = CBUUID(string: "7E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    static let artMetaUUID = CBUUID(string: "7E400004-B5A3-F393-E0A9-E50E24DCCA9E")
    static let artDataUUID = CBUUID(string: "7E400005-B5A3-F393-E0A9-E50E24DCCA9E")

    var onTrack: ((LinkServer.Track) -> Void)?
    var onSubscriberCountChanged: ((Int) -> Void)?

    private static let frameHeaderSize = 7
    private let queue = DispatchQueue(label: "blelink.central")
    private var running = false
    private var peripheral: CBPeripheral?
    private var characteristics: [CBUUID: CBCharacteristic] = [:]
    private var ready = false
    private var nextTransferID: UInt16 = 0
    private var pendingWrites: [PendingWrite] = []
    private var lastGpsJSON: String?
    private let assembler = BLEFrameAssembler()

    private struct PendingWrite {
        let characteristic: CBUUID
        let data: Data
    }

    private lazy var central = CBCentralManager(
        delegate: self,
        queue: queue,
        options: [CBCentralManagerOptionRestoreIdentifierKey: "PhoneLinkBLECentral"]
    )

    func start() {
        queue.async { [self] in
            running = true
            _ = central
            if central.state == .poweredOn { scan() }
        }
    }

    func stop() {
        queue.async { [self] in
            running = false
            central.stopScan()
            if let peripheral { central.cancelPeripheralConnection(peripheral) }
            ready = false
            peripheral = nil
            characteristics.removeAll()
            pendingWrites.removeAll()
            onSubscriberCountChanged?(0)
        }
    }

    func sendGps(_ json: String) {
        queue.async { [self] in
            lastGpsJSON = json
            guard ready else { return }
            pendingWrites.removeAll { $0.characteristic == Self.gpsUUID }
            // Keep the newest location ahead of queued JPEG chunks.
            enqueueMessage(Data(json.utf8), to: Self.gpsUUID, atFront: true)
            pumpWrites()
        }
    }

    func sendArtwork(seq: Int, jpeg: Data?, source: String?) {
        queue.async { [self] in
            guard ready else { return }
            pendingWrites.removeAll {
                $0.characteristic == Self.artMetaUUID || $0.characteristic == Self.artDataUUID
            }

            let writeLimit = peripheral?.maximumWriteValueLength(for: .withoutResponse) ?? 20
            let jpegChunkPayload = max(1, writeLimit - Self.frameHeaderSize - 4)
            var meta: [String: Any] = ["type": "artwork", "seq": seq]

            if let jpeg {
                let totalChunks = (jpeg.count + jpegChunkPayload - 1) / jpegChunkPayload
                meta["status"] = "ok"
                meta["format"] = "image/jpeg"
                meta["bytes"] = jpeg.count
                meta["chunks"] = totalChunks
                meta["source"] = source ?? "online"

                for index in 0..<totalChunks {
                    let start = index * jpegChunkPayload
                    let end = min(start + jpegChunkPayload, jpeg.count)
                    var chunk = Data()
                    chunk.appendUInt16(UInt16(truncatingIfNeeded: seq))
                    chunk.appendUInt16(UInt16(truncatingIfNeeded: index))
                    chunk.append(jpeg[start..<end])
                    enqueueMessage(chunk, to: Self.artDataUUID)
                }
            } else {
                meta["status"] = "not_found"
            }

            guard let metaData = try? JSONSerialization.data(withJSONObject: meta) else { return }
            enqueueMessage(metaData, to: Self.artMetaUUID, atFront: true)
            pumpWrites()
        }
    }

    private func scan() {
        guard running, central.state == .poweredOn, peripheral == nil, !central.isScanning else { return }
        central.scanForPeripherals(
            withServices: [Self.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    private func enqueueMessage(_ payload: Data, to uuid: CBUUID, atFront: Bool = false) {
        guard payload.count <= Int(UInt16.max) else { return }
        nextTransferID &+= 1
        let transferID = nextTransferID
        let limit = peripheral?.maximumWriteValueLength(for: .withoutResponse) ?? 20
        let payloadLimit = max(1, limit - Self.frameHeaderSize)
        let fragmentCount = max(1, (payload.count + payloadLimit - 1) / payloadLimit)
        var frames: [PendingWrite] = []

        for index in 0..<fragmentCount {
            let start = index * payloadLimit
            let end = min(start + payloadLimit, payload.count)
            var frame = Data([0xA7])
            frame.appendUInt16(transferID)
            frame.appendUInt16(UInt16(index))
            frame.appendUInt16(UInt16(payload.count))
            if start < end { frame.append(payload[start..<end]) }
            frames.append(PendingWrite(characteristic: uuid, data: frame))
        }

        if atFront {
            pendingWrites.insert(contentsOf: frames, at: 0)
        } else {
            pendingWrites.append(contentsOf: frames)
        }
    }

    private func pumpWrites() {
        guard ready, let peripheral else { return }
        while peripheral.canSendWriteWithoutResponse, !pendingWrites.isEmpty {
            let pending = pendingWrites.removeFirst()
            guard let characteristic = characteristics[pending.characteristic] else { continue }
            peripheral.writeValue(pending.data, for: characteristic, type: .withoutResponse)
        }
    }

    private func updateReadyState() {
        let required = [Self.gpsUUID, Self.trackUUID, Self.artMetaUUID, Self.artDataUUID]
        guard let track = characteristics[Self.trackUUID],
              required.allSatisfy({ characteristics[$0] != nil }),
              track.isNotifying else { return }
        ready = true
        onSubscriberCountChanged?(1)
        if let lastGpsJSON {
            enqueueMessage(Data(lastGpsJSON.utf8), to: Self.gpsUUID)
        }
        pumpWrites()
    }

    private func connectWithTimeout(_ device: CBPeripheral) {
        central.connect(device)
        queue.asyncAfter(deadline: .now()+15) { [weak self] in
            guard let self, self.running, self.peripheral === device, !self.ready else { return }
            self.central.cancelPeripheralConnection(device)
            self.peripheral = nil
            self.characteristics.removeAll()
            self.pendingWrites.removeAll()
            self.scheduleScan()
        }
    }

    private func scheduleScan() {
        guard running else { return }
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.scan() }
    }
}

extension BLELinkClient: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else {
            ready = false
            peripheral = nil
            characteristics.removeAll()
            pendingWrites.removeAll()
            assembler.reset()
            onSubscriberCountChanged?(0)
            return
        }
        scan()
    }

    func centralManager(_ central: CBCentralManager, willRestoreState state: [String: Any]) {
        guard running,
              let restored = state[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
              let device = restored.first else { return }
        peripheral = device
        device.delegate = self
        if device.state == .connected {
            device.discoverServices([Self.serviceUUID])
        } else {
            connectWithTimeout(device)
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard running, self.peripheral == nil else { return }
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        connectWithTimeout(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        guard self.peripheral === peripheral else { return }
        self.peripheral = nil
        scheduleScan()
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        guard self.peripheral === peripheral else { return }
        ready = false
        self.peripheral = nil
        characteristics.removeAll()
        pendingWrites.removeAll()
        assembler.reset()
        onSubscriberCountChanged?(0)
        scheduleScan()
    }
}

extension BLELinkClient: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil,
              let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics(
            [Self.gpsUUID, Self.trackUUID, Self.artMetaUUID, Self.artDataUUID],
            for: service
        )
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard error == nil else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        for characteristic in service.characteristics ?? [] {
            characteristics[characteristic.uuid] = characteristic
        }
        if let track = characteristics[Self.trackUUID] {
            peripheral.setNotifyValue(true, for: track)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard characteristic.uuid == Self.trackUUID, error == nil else { return }
        updateReadyState()
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard error == nil, characteristic.uuid == Self.trackUUID,
              let value = characteristic.value,
              let message = assembler.append(value, for: characteristic.uuid),
              let object = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
              object["type"] as? String == "track" else { return }
        onTrack?(LinkServer.Track(
            seq: object["seq"] as? Int ?? -1,
            title: object["title"] as? String ?? "",
            artist: object["artist"] as? String ?? "",
            album: object["album"] as? String
        ))
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        pumpWrites()
    }
}

private extension Data {
    mutating func appendUInt16(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xFF))
    }
}

private final class BLEFrameAssembler {
    private struct Partial {
        let transferID: UInt16
        let totalBytes: Int
        var nextIndex: Int
        var data: Data
    }

    private var partials: [String: Partial] = [:]

    func reset() {
        partials.removeAll()
    }

    func append(_ frame: Data, for characteristic: CBUUID) -> Data? {
        guard frame.count >= 7, frame[frame.startIndex] == 0xA7 else { return nil }
        let bytes = [UInt8](frame)
        let transferID = UInt16(bytes[1]) << 8 | UInt16(bytes[2])
        let index = Int(UInt16(bytes[3]) << 8 | UInt16(bytes[4]))
        let totalBytes = Int(UInt16(bytes[5]) << 8 | UInt16(bytes[6]))
        let payload = Data(bytes.dropFirst(7))
        let key = characteristic.uuidString

        if index == 0 {
            guard totalBytes > 0 else { return nil }
            partials[key] = Partial(transferID: transferID, totalBytes: totalBytes,
                                    nextIndex: 0, data: Data())
        }
        guard var partial = partials[key],
              partial.transferID == transferID,
              partial.totalBytes == totalBytes,
              partial.nextIndex == index,
              partial.data.count + payload.count <= totalBytes else {
            partials.removeValue(forKey: key)
            return nil
        }

        partial.data.append(payload)
        partial.nextIndex += 1
        if partial.data.count == totalBytes {
            partials.removeValue(forKey: key)
            return partial.data
        }
        partials[key] = partial
        return nil
    }
}
