import SwiftUI
import Combine
import CoreBluetooth
import MediaPlayer
import UIKit
import Darwin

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

    // Nordic UART service used by the Yamaha CCU
    static let uartService = "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
    static let uartRX = "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"   // phone -> bike (write)
    static let uartTX = "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"   // bike -> phone (notify)

    @Published var state: CBManagerState = .unknown
    @Published var devices: [DiscoveredDevice] = []
    @Published var isScanning = false
    @Published var connectedID: UUID?
    @Published var services: [ServiceInfo] = []
    @Published var log: [String] = []
    @Published var sendText = "00"
    @Published var autoReconnect = false
    @Published var keepAlive = false
    @Published var lastError = ""

    private var central: CBCentralManager!
    private var connected: CBPeripheral?
    private var charByID: [String: CBCharacteristic] = [:]
    private var txChar: CBCharacteristic?
    private var lastDevice: DiscoveredDevice?
    private var keepAliveTimer: Timer?
    private var reconnectPending = false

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
        lastDevice = nil
        stopKeepAlive()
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
        if isScanning {
            central.stopScan()
            isScanning = false
            note("Scan stopped before connect")
        }
        if let old = connected {
            central.cancelPeripheralConnection(old)
        }
        stopKeepAlive()
        reconnectPending = false
        connected = nil
        connectedID = nil
        services.removeAll()
        charByID.removeAll()
        txChar = nil
        lastDevice = device
        device.peripheral.delegate = self
        note("Connecting to \(device.name)...")
        // Short pause after scan stop and old-link cancel, so the bike sees a clean request.
        let wantedID = device.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            Task { @MainActor in
                guard let self, self.lastDevice?.id == wantedID, self.connected == nil else { return }
                guard let target = self.lastDevice else { return }
                self.connected = target.peripheral
                self.central.connect(target.peripheral, options: nil)
            }
        }
    }

    func disconnect() {
        lastDevice = nil
        reconnectPending = false
        stopKeepAlive()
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

    func sendTyped() {
        send(hexOrText: sendText)
    }

    func send(hexOrText: String) {
        guard let connected, let tx = txChar else {
            note("Send failed: not connected to the bike data channel yet")
            return
        }
        let bytes = Self.parseHex(hexOrText)
        guard !bytes.isEmpty else {
            note("Send failed: nothing to send. Type hex, for example 00 01 A5")
            return
        }
        let type: CBCharacteristicWriteType = tx.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        connected.writeValue(bytes, for: tx, type: type)
        note("Sent \(bytes.map { String(format: "%02X", $0) }.joined(separator: " "))")
    }

    static func parseHex(_ text: String) -> Data {
        let clean = text.replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
        let parts = clean.split(whereSeparator: { " ,;-:\n".contains($0) })
        var data = Data()
        for part in parts {
            if part.count == 1 {
                if let v = UInt8(String(part) + "0", radix: 16) { data.append(v) }
            } else {
                var i = part.startIndex
                while i < part.endIndex {
                    let j = part.index(i, offsetBy: 2, limitedBy: part.endIndex) ?? part.endIndex
                    if let v = UInt8(part[i..<j], radix: 16) { data.append(v) }
                    i = j
                }
            }
        }
        return data
    }

    // MARK: Keep-alive

    private func startKeepAlive() {
        stopKeepAlive()
        guard keepAlive, txChar != nil else { return }
        note("Keep-alive started (1 byte every 2 s)")
        keepAliveTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let connected = self.connected, let tx = self.txChar else { return }
                guard connected.state == .connected else { return }
                let type: CBCharacteristicWriteType = tx.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
                connected.writeValue(Data([0x00]), for: tx, type: type)
            }
        }
    }

    private func stopKeepAlive() {
        keepAliveTimer?.invalidate()
        keepAliveTimer = nil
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
        case uartService: return "Yamaha UART (serial)"
        case uartRX: return "UART RX (write to bike)"
        case uartTX: return "UART TX (bike sends data)"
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
            stopKeepAlive()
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
        if isScanning {
            central.stopScan()
            isScanning = false
            note("Scan stopped while connected")
        }
        reconnectPending = false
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
        scheduleReconnect()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        stopKeepAlive()
        txChar = nil
        let reason = error?.localizedDescription ?? "bike closed the link"
        note("Disconnected from \(peripheral.name ?? "device") (\(reason))")
        connectedID = nil
        connected = nil
        services.removeAll()
        charByID.removeAll()
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard autoReconnect, let device = lastDevice, state == .poweredOn, !reconnectPending else { return }
        reconnectPending = true
        note("Will reconnect in 10 s...")
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.reconnectPending = false
                guard self.autoReconnect, self.state == .poweredOn, self.connected == nil, let d = self.lastDevice else { return }
                self.connect(d)

            }
        }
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
            if char.uuid.uuidString == Self.uartRX {
                txChar = char
                note("Found write channel (RX)")
            }
            if char.uuid.uuidString == Self.uartTX, char.properties.contains(.notify) || char.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: char)
            }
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
        if characteristic.uuid.uuidString == Self.uartTX {
            note("Bike sent: \(hex)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            note("Listen failed: \(error.localizedDescription)")
            return
        }
        updateListening(characteristic.isNotifying, for: characteristic.uuid)
        note(characteristic.isNotifying ? "Listening to \(characteristic.uuid.uuidString)" : "Stopped listening to \(characteristic.uuid.uuidString)")
        if characteristic.isNotifying && characteristic.uuid.uuidString == Self.uartTX {
            startKeepAlive()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            note("Send failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Music controls (works with Spotify and other players)

@MainActor
final class NowPlayingController: ObservableObject {
    // MediaRemote is an Apple system framework. Sideloaded apps can use it to send
    // play/pause/next/previous to the app that is playing music (for example Spotify).
    private typealias SendCommand = @convention(c) (UInt32, UnsafeMutableRawPointer?) -> Bool
    private var sendFn: SendCommand?

    @Published var status = ""
    @Published var lastCommand = ""

    init() {
        let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
        if let handle = dlopen(path, RTLD_NOW), let sym = dlsym(handle, "MRMediaRemoteSendCommand") {
            sendFn = unsafeBitCast(sym, to: SendCommand.self)
            status = "Music control is ready. Start music in Spotify first."
        } else {
            status = "Music control is not available on this iOS version."
        }
    }

    private func send(_ command: UInt32, _ name: String) {
        guard let sendFn else {
            lastCommand = "\(name): not available"
            return
        }
        let ok = sendFn(command, nil)
        lastCommand = ok ? "\(name): sent" : "\(name): failed"
    }

    func previous() { send(5, "Previous") }
    func togglePlayPause() { send(2, "Play/Pause") }
    func next() { send(4, "Next") }

    func openSpotify() {
        if let url = URL(string: "spotify://"), UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url)
        } else if let web = URL(string: "https://open.spotify.com") {
            UIApplication.shared.open(web)
        }
    }
}

// MARK: - Screen

struct ContentView: View {
    @StateObject private var scanner = BikeScanner()
    @StateObject private var music = NowPlayingController()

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

                Section {
                    HStack(spacing: 12) {
                        Button {
                            music.previous()
                        } label: {
                            Label("Previous", systemImage: "backward.fill")
                                .labelStyle(.iconOnly)
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)

                        Button {
                            music.togglePlayPause()
                        } label: {
                            Label("Play / Pause", systemImage: "playpause.fill")
                                .labelStyle(.iconOnly)
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            music.next()
                        } label: {
                            Label("Next", systemImage: "forward.fill")
                                .labelStyle(.iconOnly)
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.vertical, 4)
                    Button("Open Spotify") {
                        music.openSpotify()
                    }
                    if !music.lastCommand.isEmpty {
                        Text(music.lastCommand).font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Music (Spotify)")
                } footer: {
                    Text(music.status + " Turn the volume up on the phone before you test.")
                }

                if let id = scanner.connectedID, let device = scanner.devices.first(where: { $0.id == id }) {
                    Section("Connected: \(device.name)") {
                        Button("Disconnect", role: .destructive) {
                            scanner.disconnect()
                        }
                        Toggle("Auto reconnect", isOn: $scanner.autoReconnect)
                        Toggle("Keep-alive (send 00 every 2 s)", isOn: $scanner.keepAlive)
                            .onChange(of: scanner.keepAlive) { _, on in
                                if on { scanner.send(hexOrText: "00") }
                            }
                        HStack {
                            TextField("Hex to send, e.g. 00 01", text: $scanner.sendText)
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .font(.system(.body, design: .monospaced))
                            Button("Send") {
                                scanner.sendTyped()
                            }
                            .buttonStyle(.borderedProminent)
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
