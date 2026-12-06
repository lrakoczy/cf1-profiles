import CoreBluetooth
import os

/// Connection to the fan over CoreBluetooth: Nordic UART Service, write to 6E400002, notify on 6E400003.
/// One instance lives for the whole app (creating CBCentralManager is what asks for Bluetooth permission).
final class BluetoothTransport: NSObject, FanTransport {
    static let service = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let txChar = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    static let rxChar = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    /// CYCplus F1 fans advertise as e.g. "F1_E2C6".
    static let namePrefix = FanPresence.namePrefix

    var onEvent: ((TransportEvent) -> Void)?

    private let log = Logger(subsystem: Log.subsystem, category: "Bluetooth")
    private let prefs: Preferences
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var tx: CBCharacteristic?
    private var wantsConnection = false

    init(prefs: Preferences) {
        self.prefs = prefs
        super.init()
    }

    func connect() {
        wantsConnection = true
        if let central {
            if central.state == .poweredOn { startScan() } else { reportState(central.state) }
        } else {
            central = CBCentralManager(delegate: self, queue: .main)   // state arrives in the delegate
        }
    }

    func write(_ bytes: [UInt8]) {
        guard let peripheral, let tx else { return }
        peripheral.writeValue(Data(bytes), for: tx, type: .withoutResponse)
    }

    func disconnect() {
        wantsConnection = false
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        tx = nil
    }

    private func startScan() {
        log.info("Scanning for the fan")
        // No service filter: the fan does not necessarily advertise the UART service UUID.
        central?.scanForPeripherals(withServices: nil, options: nil)
    }

    private func reportState(_ state: CBManagerState) {
        switch state {
        case .poweredOff: fail(.bluetoothOff)
        case .unauthorized: fail(.unauthorized)
        case .unsupported: fail(.unsupported("Bluetooth LE"))
        default: break   // .unknown / .resetting: wait for the next update
        }
    }

    private func fail(_ error: TransportError) {
        log.error("\(String(describing: error), privacy: .public)")
        let handler = onEvent
        disconnect()
        handler?(.failed(error))
    }
}

extension BluetoothTransport: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        log.info("Bluetooth state \(central.state.rawValue)")
        guard wantsConnection else { return }
        if central.state == .poweredOn { startScan() } else { reportState(central.state) }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? ""
        let known = peripheral.identifier == prefs.fanIdentifier
        guard wantsConnection, self.peripheral == nil, known || name.hasPrefix(Self.namePrefix) else { return }
        log.notice("Found fan \(name, privacy: .public) (\(RSSI.intValue) dBm)")
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        fail(.connectionFailed(error?.localizedDescription ?? "?"))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral == self.peripheral else { return }
        self.peripheral = nil
        tx = nil
        onEvent?(.disconnected)
    }
}

extension BluetoothTransport: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.service }) else {
            return fail(.unsupported(L("error.noUART", "the fan has no UART service")))
        }
        peripheral.discoverCharacteristics([Self.txChar, Self.rxChar], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let chars = service.characteristics ?? []
        guard let tx = chars.first(where: { $0.uuid == Self.txChar }),
              let rx = chars.first(where: { $0.uuid == Self.rxChar }) else {
            return fail(.unsupported(L("error.noUART", "the fan has no UART service")))
        }
        self.tx = tx
        peripheral.setNotifyValue(true, for: rx)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error { return fail(.connectionFailed(error.localizedDescription)) }
        guard characteristic.uuid == Self.rxChar, characteristic.isNotifying else { return }
        prefs.fanIdentifier = peripheral.identifier
        prefs.fanName = peripheral.name
        onEvent?(.ready(name: peripheral.name ?? "CYCplus F1"))
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.uuid == Self.rxChar, let value = characteristic.value else { return }
        onEvent?(.data([UInt8](value)))
    }
}
