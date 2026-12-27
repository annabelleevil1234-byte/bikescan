import SwiftUI
import Combine
import CoreBluetooth

// MARK: - Data shown on screen

struct DiscoveredDevice: Identifiable {
    let id: UUID
    let peripheral: CBPeripheral
    var name: String
    var rssi: Int
}

struct CharacteristicInfo: Identifiable {
    let id: String
    let uuid: String
    let name: String
    let properties: String
    let canRead: Bool
    let canNotify: Bool
    var value: String
    var isListening: Bool
}

struct ServiceInfo: Identifiable {
    let id: String
    let uuid: String
    let name: String
    var characteristics: [CharacteristicInfo]
}

// MARK: - Bluetooth scanner

@MainActor
final class BikeScanner: NSObject, ObservableObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {

    @Published var state: CBManagerState = .unknown
    @Published var devices: [DiscoveredDevice] = []
    @Published var isScanning = false
    @Published var connectedID: UUID?
    @Published var services: [ServiceInfo] = []
    @Published var log: [String] = []

    private var central: CBCentralManager!
    private var connected: CBPeripheral?
    private var charByID: [String: CBCharacteristic] = [:]

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    var stateText: String {
        switch state {
        case .poweredOn:
            return "Bluetooth is on."
        case .poweredOff:
            return "Bluetooth is off. Turn it on in Settings."
        case .unauthorized:
            return "Bluetooth permission is off. Allow it in Settings."
        case .unsupported:
            return "This device has no Bluetooth."
        default:
            return "Waiting for Bluetooth..."
        }
    }

    // MARK: Actions from the screen

    func startScan() {
        guard state == .poweredOn else { return }
        devices.removeAll()
        services.removeAll()
        charByID.removeAll()
        connectedID = nil
        connected = nil
        note("Scan started")
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        isScanning = true
    }

    func stopScan() {
        central.stopScan()
        isScanning = false
        note("Scan stopped")
    }

    func toggleScan() {
        if isScanning {
            stopScan()
        } else {
            startScan()
        }
    }

    func connect(_ device: DiscoveredDevice) {
        if let connected {
            central.cancelPeripheralConnection(connected)
        }
        connected = nil
        connectedID = nil
        services.removeAll()
        charByID.removeAll()
        connected = device.peripheral
        device.peripheral.delegate = self
        central.connect(device.peripheral, options: nil)
        note("Connecting to \(device.name)...")
    }

    func disconnect() {
        if let connected {
            central.cancelPeripheralConnection(connected)
        }
    }

    func read(id: String) {
        guard let connected, let char = charByID[id] else { return }
        connected.readValue(for: char)
        note("Read \(char.uuid.uuidString)")
    }

    func toggleListen(id: String) {
        guard let connected, let char = charByID[id] else { return }
        connected.setNotifyValue(!char.isNotifying, for: char)
    }

    // MARK: Helpers

    private func note(_ text: String) {
        let time = Date().formatted(date: .omitted, time: .standard)
        log.insert("\(time)  \(text)", at: 0)
        if log.count > 100 {
            log.removeLast(log.count - 100)
        }
    }

    private func updateValue(_ hex: String, for uuid: CBUUID) {
        for s in services.indices {
            for c in services[s].characteristics.indices where services[s].characteristics[c].uuid == uuid.uuidString {
                services[s].characteristics[c].value = hex
            }
        }
    }

    private func updateListening(_ listening: Bool, for uuid: CBUUID) {
        for s in services.indices {
            for c in services[s].characteristics.indices where services[s].characteristics[c].uuid == uuid.uuidString {
                services[s].characteristics[c].isListening = listening
            }
        }
    }

    static func name(for uuid: CBUUID) -> String {
        switch uuid.uuidString {
        case "1800": return "Generic Access"
        case "1801": return "Generic Attribute"
        case "180A": return "Device Information"
        case "180F": return "Battery"
        case "180D": return "Heart Rate"
        case "1812": return "HID"
        case "1809": return "Health Thermometer"
        default: return "Unknown"
        }
    }

    static func describe(_ p: CBCharacteristicProperties) -> String {
        var parts: [String] = []
        if p.contains(.read) { parts.append("read") }
        if p.contains(.write) { parts.append("write") }
        if p.contains(.writeWithoutResponse) { parts.append("write no reply") }
        if p.contains(.notify) { parts.append("notify") }
        if p.contains(.indicate) { parts.append("indicate") }
        return parts.isEmpty ? "other" : parts.joined(separator: ", ")
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        state = central.state
        note("Bluetooth state: \(stateText)")
        if state != .poweredOn {
            isScanning = false
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = peripheral.name ?? advertisedName ?? "No name"
        let rssi = RSSI.intValue
        if let i = devices.firstIndex(where: { $0.id == peripheral.identifier }) {
            devices[i].rssi = rssi
            if devices[i].name == "No name" && name != "No name" {
                devices[i].name = name
            }
        } else {
            devices.append(DiscoveredDevice(id: peripheral.identifier, peripheral: peripheral, name: name, rssi: rssi))
            note("Found \(name)  ID \(peripheral.identifier.uuidString.prefix(8))  signal \(rssi)")
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectedID = peripheral.identifier
        connected = peripheral
        peripheral.delegate = self
        note("Connected to \(peripheral.name ?? "device"). Looking for services...")
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        note("Could not connect: \(error?.localizedDescription ?? "unknown error")")
        connectedID = nil
        connected = nil
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        note("Disconnected from \(peripheral.name ?? "device")")
        connectedID = nil
        connected = nil
        services.removeAll()
        charByID.removeAll()
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            note("Service search failed: \(error.localizedDescription)")
            return
        }
        let found = peripheral.services ?? []
        note("Found \(found.count) service(s)")
        services = found.map {
            ServiceInfo(id: $0.uuid.uuidString, uuid: $0.uuid.uuidString, name: Self.name(for: $0.uuid), characteristics: [])
        }
        for service in found {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            note("Characteristic search failed: \(error.localizedDescription)")
            return
        }
        let raw = service.characteristics ?? []
        for char in raw {
            charByID[char.uuid.uuidString] = char
        }
        let chars = raw.map { char in
            CharacteristicInfo(
                id: char.uuid.uuidString,
                uuid: char.uuid.uuidString,
                name: Self.name(for: char.uuid),
                properties: Self.describe(char.properties),
                canRead: char.properties.contains(.read),
                canNotify: char.properties.contains(.notify) || char.properties.contains(.indicate),
                value: "-",
                isListening: char.isNotifying
            )
        }
        if let i = services.firstIndex(where: { $0.id == service.uuid.uuidString }) {
            services[i].characteristics = chars
        }
        note("Service \(Self.name(for: service.uuid)): \(chars.count) characteristic(s)")
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            note("Read failed: \(error.localizedDescription)")
            return
        }
        let hex = characteristic.value?.map { String(format: "%02X", $0) }.joined(separator: " ") ?? "empty"
        updateValue(hex, for: characteristic.uuid)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            note("Listen failed: \(error.localizedDescription)")
            return
        }
        updateListening(characteristic.isNotifying, for: characteristic.uuid)
        note(characteristic.isNotifying ? "Listening to \(characteristic.uuid.uuidString)" : "Stopped listening to \(characteristic.uuid.uuidString)")
    }
}

// MARK: - Screen

struct ContentView: View {
    @StateObject private var scanner = BikeScanner()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(scanner.stateText)
                    Button(scanner.isScanning ? "Stop Scan" : "Start Scan") {
                        scanner.toggleScan()
                    }
                    .disabled(scanner.state != .poweredOn)
                } header: {
                    Text("Bluetooth")
                } footer: {
                    Text("This test app shows Bluetooth Low Energy (BLE) devices only. Calls, music and volume use classic Bluetooth. Those do not appear in this list.")
                }

                if let id = scanner.connectedID, let device = scanner.devices.first(where: { $0.id == id }) {
                    Section("Connected: \(device.name)") {
                        Button("Disconnect", role: .destructive) {
                            scanner.disconnect()
                        }
                    }
                }

                Section("Nearby devices (\(scanner.devices.count))") {
                    if scanner.devices.isEmpty {
                        Text("No devices yet. Turn the bike key on and press Start Scan.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(scanner.devices) { device in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(device.name).font(.headline)
                                Text("ID \(device.id.uuidString.prefix(8))  signal \(device.rssi)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if scanner.connectedID == device.id {
                                Text("Connected").foregroundStyle(.green)
                            } else {
                                Button("Connect") {
                                    scanner.connect(device)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }

                if !scanner.services.isEmpty {
                    Section("Services (\(scanner.services.count))") {
                        ForEach(scanner.services) { service in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(service.name).font(.headline)
                                Text(service.uuid).font(.caption).foregroundStyle(.secondary)
                                ForEach(service.characteristics) { ch in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("\(ch.name)  \(ch.uuid)").font(.subheadline)
                                        Text(ch.properties).font(.caption).foregroundStyle(.secondary)
                                        Text("Value: \(ch.value)").font(.caption).monospaced()
                                        HStack {
                                            if ch.canRead {
                                                Button("Read") {
                                                    scanner.read(id: ch.id)
                                                }
                                                .buttonStyle(.bordered)
                                            }
                                            if ch.canNotify {
                                                Button(ch.isListening ? "Stop listening" : "Listen") {
                                                    scanner.toggleListen(id: ch.id)
                                                }
                                                .buttonStyle(.bordered)
                                            }
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                }

                Section("Log") {
                    ForEach(Array(scanner.log.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption).monospaced()
                    }
                }
            }
            .navigationTitle("BikeScan")
        }
    }
}
