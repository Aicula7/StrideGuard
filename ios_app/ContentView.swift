import SwiftUI
import Charts
import Combine
import CoreBluetooth
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Design System & Theme
enum StrideTheme {
    static let primaryBlue = Color(red: 0.0, green: 0.33, blue: 0.65)     // Duke Royal Blue
    static let navyBlue = Color(red: 0.0, green: 0.10, blue: 0.34)        // Deep Navy
    static let accentOrange = Color(red: 0.95, green: 0.45, blue: 0.13)   // Warm Orange Accent
    static let successGreen = Color(red: 0.16, green: 0.68, blue: 0.38)
    static let warningAmber = Color(red: 0.95, green: 0.65, blue: 0.10)
    static let alertRed = Color(red: 0.85, green: 0.20, blue: 0.22)
    static let rollPurple = Color(red: 0.56, green: 0.18, blue: 0.78)

    #if canImport(UIKit)
    static let cardBackground = Color(uiColor: .secondarySystemGroupedBackground)
    static let background = Color(uiColor: .systemGroupedBackground)
    #else
    static let cardBackground = Color(nsColor: .windowBackgroundColor)
    static let background = Color(nsColor: .underPageBackgroundColor)
    #endif
}

// MARK: - Units, Sensitivity & Formatting
enum SpeedUnit: String, CaseIterable, Identifiable, Codable {
    case mph = "mph"
    case kmh = "km/h"

    var id: String { rawValue }

    var distanceUnit: String {
        self == .mph ? "mi" : "km"
    }

    func formatSpeed(fromMph mph: Double) -> String {
        let converted = self == .mph ? mph : (mph * 1.60934)
        return String(format: "%.1f %@", converted, rawValue)
    }

    func convertSpeed(fromMph mph: Double) -> Double {
        return self == .mph ? mph : (mph * 1.60934)
    }

    func formatDistance(fromMeters meters: Double) -> String {
        if self == .mph {
            let miles = meters / 1609.344
            return String(format: "%.2f mi", miles)
        } else {
            let km = meters / 1000.0
            return String(format: "%.2f km", km)
        }
    }
}

enum DetectionSensitivity: String, CaseIterable, Identifiable {
    case conservative = "Conservative"
    case balanced = "Balanced"
    case sensitive = "Sensitive"

    var id: String { rawValue }

    var commandByte: UInt8 {
        switch self {
        case .conservative: return UInt8(ascii: "1")
        case .balanced:     return UInt8(ascii: "2")
        case .sensitive:    return UInt8(ascii: "3")
        }
    }

    var descriptionText: String {
        switch self {
        case .conservative: return "Requires heavy stomps & deep ankle rolls (+22% margin)"
        case .balanced:     return "Default walking thresholds tuned for shoe-lace mounts"
        case .sensitive:    return "Flags lighter heel shocks & earlier lateral tilts (-20% margin)"
        }
    }
}

// MARK: - Gait V2 Binary Protocol Definitions
enum StrideGaitV2 {
    static let magic: UInt16 = 0x5347 // ASCII "SG"
    static let version: UInt8 = 2

    enum Kind: UInt8 {
        case raw = 1
        case contact = 2
        case baseline = 3
        case status = 4
        case timing = 5
        case hardLanding = 6
        case suddenRoll = 7
        case ack = 8
    }
}

// Safe, owned little-endian packet reader. Never capture borrowed pointers.
struct V2PacketReader {
    let bytes: [UInt8]
    init?(_ data: Data) {
        let b = Array(data)
        guard b.count == 20, b[0] == 0x47, b[1] == 0x53,
              b[2] == 2, (1...8).contains(b[3]) else { return nil }
        bytes = b
    }
    func u8(_ i: Int) -> UInt8 { bytes[i] }
    func u16(_ i: Int) -> UInt16 {
        UInt16(bytes[i]) | (UInt16(bytes[i+1]) << 8)
    }
    func i16(_ i: Int) -> Int16 { Int16(bitPattern: u16(i)) }
    func u32(_ i: Int) -> UInt32 {
        UInt32(u16(i)) | (UInt32(u16(i+2)) << 16)
    }
}

struct V2AlertDeduplicator {
    private var latest: [UInt32: UInt32] = [:]
    mutating func accept(boot: UInt32, sequence: UInt32) -> Bool {
        if let previous = latest[boot] {
            let advance = sequence &- previous
            guard advance != 0 && advance < 0x80000000 else { return false }
        }
        latest[boot] = sequence
        return true
    }
}

struct V2ContactSample: Codable {
    let receivedAt: Date
    let footTimestampMs: UInt32
    let bootSession: UInt32
    let strideMs: UInt16
    let peakCentiG: UInt16
    let rollDps: UInt16
    let rollDeciDeg: Int16
    let flags: UInt16
}

struct V2AlertEvent: Identifiable, Codable {
    let id: UUID
    let timestampMs: UInt32
    let kindRaw: UInt8
    let bootSession: UInt32
    let sequence: UInt32
    let primary: UInt16
    let secondary: Int16
    let date: Date
    let cadenceAtEvent: Double

    init(timestampMs: UInt32, kind: StrideGaitV2.Kind, bootSession: UInt32, sequence: UInt32, primary: UInt16, secondary: Int16, cadenceAtEvent: Double = 0.0) {
        self.id = UUID()
        self.timestampMs = timestampMs
        self.kindRaw = kind.rawValue
        self.bootSession = bootSession
        self.sequence = sequence
        self.primary = primary
        self.secondary = secondary
        self.date = Date()
        self.cadenceAtEvent = cadenceAtEvent
    }

    var kind: StrideGaitV2.Kind? {
        StrideGaitV2.Kind(rawValue: kindRaw)
    }

    var title: String {
        switch kind {
        case .timing: return "Stride Timing Deviation"
        case .hardLanding: return "Hard Landing Impact"
        case .suddenRoll: return "Suspected Ankle Roll"
        default: return "Gait Alert"
        }
    }

    var voicePrompt: String {
        switch kind {
        case .hardLanding: return "Hard landing detected"
        case .suddenRoll: return "Suspected ankle roll"
        case .timing: return "Timing deviation"
        default: return "Gait alert"
        }
    }

    var detailText: String {
        switch kind {
        case .hardLanding:
            let peakG = Double(primary) / 100.0
            let threshG = Double(secondary) / 100.0
            return String(format: "Acceleration magnitude %.2fg (limit %.2fg)", peakG, threshG)
        case .suddenRoll:
            let angleDeg = Double(secondary) / 10.0
            return String(format: "Ankle tilt %.1f° at %u°/s roll rate", angleDeg, primary)
        case .timing:
            let actualSec = Double(primary) / 1000.0
            let baseSec = Double(secondary) / 1000.0
            return String(format: "Stride %.2fs vs %.2fs baseline", actualSec, baseSec)
        default:
            return ""
        }
    }

    var iconName: String {
        switch kind {
        case .hardLanding: return "arrow.down.to.line.compact"
        case .suddenRoll: return "exclamationmark.octagon.fill"
        case .timing: return "metronome.fill"
        default: return "exclamationmark.triangle.fill"
        }
    }

    var accentColor: Color {
        switch kind {
        case .hardLanding: return StrideTheme.alertRed
        case .suddenRoll: return StrideTheme.rollPurple
        case .timing: return StrideTheme.primaryBlue
        default: return StrideTheme.accentOrange
        }
    }

    var pulses: Int {
        switch kind {
        case .timing: return 0
        case .hardLanding: return 2
        case .suddenRoll: return 3
        default: return 0
        }
    }
}

// MARK: - App Data Models (Codable for Disk Persistence)
enum ActivityType: String, CaseIterable, Identifiable, Codable {
    case walking = "Walking"
    case running = "Running"
    var id: String { rawValue }

    var icon: String {
        self == .walking ? "figure.walk" : "figure.run"
    }
}

enum SessionState {
    case idle
    case active
    case paused
    case completed
}

enum GaitMovementStatus: Equatable {
    case calibrating(collected: Int, target: Int)
    case calibratedReady
    case walking
    case stoppedStanding

    var badgeText: String {
        switch self {
        case .calibrating(let collected, let target):
            return collected > 0 ? "CALIBRATING (\(collected)/\(target))" : "CALIBRATING"
        case .calibratedReady:
            return "CALIBRATED"
        case .walking:
            return "CALIBRATED • WALKING"
        case .stoppedStanding:
            return "CALIBRATED • STOPPED"
        }
    }

    var badgeColor: Color {
        switch self {
        case .calibrating:
            return StrideTheme.accentOrange
        case .calibratedReady, .walking:
            return StrideTheme.successGreen
        case .stoppedStanding:
            return StrideTheme.primaryBlue
        }
    }
}

enum LiveChartScale: String, CaseIterable, Identifiable {
    case thirtySec = "30s"
    case oneMin = "1m"
    case fiveMin = "5m"
    case fullSession = "All"

    var id: String { rawValue }

    var windowSeconds: TimeInterval? {
        switch self {
        case .thirtySec: return 30
        case .oneMin: return 60
        case .fiveMin: return 300
        case .fullSession: return nil
        }
    }
}

enum TrendTimeRange: String, CaseIterable, Identifiable {
    case daily = "Daily"
    case weekly = "Weekly"
    case fourWeeks = "4 Weeks"
    case monthly = "Monthly"
    case sixMonths = "6 Months"
    case yearly = "Yearly"
    var id: String { rawValue }

    var daysBack: Int {
        switch self {
        case .daily: return 1
        case .weekly: return 7
        case .fourWeeks: return 28
        case .monthly: return 30
        case .sixMonths: return 180
        case .yearly: return 365
        }
    }
}

enum TrendMetric: String, CaseIterable, Identifiable {
    case cadence = "Cadence"
    case speed = "Speed"
    case strideTime = "Stride Time"
    case symmetry = "Symmetry"
    var id: String { rawValue }

    func unit(speedUnit: SpeedUnit) -> String {
        switch self {
        case .cadence: return "SPM"
        case .speed: return speedUnit.rawValue
        case .strideTime: return "s"
        case .symmetry: return "%"
        }
    }
}

struct CadenceTimePoint: Identifiable, Codable {
    let id: UUID
    let timestamp: Date
    let cadence: Double

    init(timestamp: Date, cadence: Double) {
        self.id = UUID()
        self.timestamp = timestamp
        self.cadence = cadence
    }
}

struct TrendDataPoint: Identifiable {
    let id = UUID()
    let date: Date
    let value: Double
}

struct StrideSession: Identifiable, Codable {
    let id: UUID
    let date: Date
    let activity: ActivityType
    let durationSec: Int
    let avgCadence: Int
    let avgStrideTime: Double
    let symmetry: Int
    let steps: Int
    let distanceMeters: Double
    let avgSpeedMph: Double
    let topSpeedMph: Double
    let ankleContactAngleDeg: Double
    let timingAlerts: Int
    let hardLandings: Int
    let suddenRolls: Int
    let alertsLog: [V2AlertEvent]
    let contactSamples: [V2ContactSample]

    init(
        id: UUID = UUID(),
        date: Date,
        activity: ActivityType,
        durationSec: Int,
        avgCadence: Int,
        avgStrideTime: Double,
        symmetry: Int,
        steps: Int,
        distanceMeters: Double = 0.0,
        avgSpeedMph: Double,
        topSpeedMph: Double,
        ankleContactAngleDeg: Double,
        timingAlerts: Int,
        hardLandings: Int,
        suddenRolls: Int,
        alertsLog: [V2AlertEvent] = [],
        contactSamples: [V2ContactSample] = []
    ) {
        self.id = id
        self.date = date
        self.activity = activity
        self.durationSec = durationSec
        self.avgCadence = avgCadence
        self.avgStrideTime = avgStrideTime
        self.symmetry = symmetry
        self.steps = steps
        self.distanceMeters = distanceMeters
        self.avgSpeedMph = avgSpeedMph
        self.topSpeedMph = topSpeedMph
        self.ankleContactAngleDeg = ankleContactAngleDeg
        self.timingAlerts = timingAlerts
        self.hardLandings = hardLandings
        self.suddenRolls = suddenRolls
        self.alertsLog = alertsLog
        self.contactSamples = contactSamples
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        date = try c.decode(Date.self, forKey: .date)
        activity = try c.decode(ActivityType.self, forKey: .activity)
        durationSec = try c.decode(Int.self, forKey: .durationSec)
        avgCadence = try c.decode(Int.self, forKey: .avgCadence)
        avgStrideTime = try c.decode(Double.self, forKey: .avgStrideTime)
        symmetry = try c.decode(Int.self, forKey: .symmetry)
        steps = try c.decode(Int.self, forKey: .steps)
        distanceMeters = try c.decodeIfPresent(Double.self, forKey: .distanceMeters) ?? (Double(steps) * 0.65)
        avgSpeedMph = try c.decode(Double.self, forKey: .avgSpeedMph)
        topSpeedMph = try c.decode(Double.self, forKey: .topSpeedMph)
        ankleContactAngleDeg = try c.decode(Double.self, forKey: .ankleContactAngleDeg)
        timingAlerts = try c.decode(Int.self, forKey: .timingAlerts)
        hardLandings = try c.decode(Int.self, forKey: .hardLandings)
        suddenRolls = try c.decode(Int.self, forKey: .suddenRolls)
        alertsLog = try c.decodeIfPresent([V2AlertEvent].self, forKey: .alertsLog) ?? []
        contactSamples = try c.decodeIfPresent([V2ContactSample].self, forKey: .contactSamples) ?? []
    }

    func exportCSV(speedUnit: SpeedUnit) -> String {
        let iso = ISO8601DateFormatter()
        var lines: [String] = []
        lines.append("StrideGuard Session Report")
        lines.append("Date,Activity,Duration_Sec,Steps,Distance_\(speedUnit.distanceUnit),Avg_Cadence_SPM,Avg_Stride_Sec,Avg_Speed_\(speedUnit.rawValue),Top_Speed_\(speedUnit.rawValue),Symmetry_Pct,Last_Contact_Roll_Deg,Hard_Landings,Extreme_Rolls,Timing_Deviations")
        let distVal = speedUnit == .mph ? (distanceMeters / 1609.344) : (distanceMeters / 1000.0)
        lines.append(String(format: "%@,%@,%d,%d,%.3f,%d,%.2f,%.1f,%.1f,%d,%.1f,%d,%d,%d",
                            iso.string(from: date), activity.rawValue, durationSec, steps, distVal,
                            avgCadence, avgStrideTime,
                            speedUnit.convertSpeed(fromMph: avgSpeedMph),
                            speedUnit.convertSpeed(fromMph: topSpeedMph),
                            symmetry, ankleContactAngleDeg, hardLandings, suddenRolls, timingAlerts))
        if !alertsLog.isEmpty {
            lines.append("")
            lines.append("Alert_Timestamp,Alert_Type,Details,Requested_Wrist_Pulses")
            for alert in alertsLog.reversed() {
                lines.append("\(iso.string(from: alert.date)),\"\(alert.title)\",\"\(alert.detailText)\",\(alert.pulses)")
            }
        }
        if !contactSamples.isEmpty {
            lines.append("")
            lines.append("Received_At,Foot_Boot,Foot_Timestamp_Ms,Stride_Ms,Peak_G,Roll_Rate_Dps,Roll_Deg,Flags")
            for sample in contactSamples {
                lines.append("\(iso.string(from: sample.receivedAt)),\(sample.bootSession),\(sample.footTimestampMs),\(sample.strideMs),\(Double(sample.peakCentiG)/100.0),\(sample.rollDps),\(Double(sample.rollDeciDeg)/10.0),\(sample.flags)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

struct WeeklyActivity: Identifiable {
    let id = UUID()
    let day: String
    let date: Date
    let steps: Int
    let isToday: Bool
}

// MARK: - Disk Persistence Helper
final class SessionStorage {
    static let shared = SessionStorage()
    private let fileName = "strideguard_sessions_v2.json"

    private var fileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent(fileName)
    }

    func save(sessions: [StrideSession]) {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = .prettyPrinted
            let data = try encoder.encode(sessions)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            print("[STORAGE] Failed to save sessions: \(error.localizedDescription)")
        }
    }

    func load() -> [StrideSession] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode([StrideSession].self, from: data)
        } catch {
            print("[STORAGE] Failed to load sessions: \(error.localizedDescription)")
            return []
        }
    }

    func writeTempCSV(content: String, filename: String) -> URL? {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        do {
            try content.write(to: tempURL, atomically: true, encoding: .utf8)
            return tempURL
        } catch {
            return nil
        }
    }
}

// MARK: - Direct CoreBluetooth BLE Gateway
class StrideBLEManager: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var isBluetoothReady: Bool = false
    @Published var isWristConnected: Bool = false
    @Published var footAcquisitionRunning: Bool = false
    @Published var lastFootPacketTime: Date? = nil
    @Published var connectionStatusText: String = "Initializing..."

    private var centralManager: CBCentralManager!
    private var wristPeripheral: CBPeripheral?
    private var phoneCharacteristic: CBCharacteristic?

    let phoneServiceUUID = CBUUID(string: "87654321-4321-4321-4321-BA0987654321")
    let phoneCharUUID    = CBUUID(string: "FEDCBAFE-4321-4321-4321-FEDCBAFEDCBA")

    var onPacketReceived: ((Data) -> Void)?

    var isFootStreamingLive: Bool {
        guard isWristConnected, let last = lastFootPacketTime else { return false }
        return Date().timeIntervalSince(last) < 3.0
    }

    var footStatusLabel: String {
        if isFootStreamingLive {
            return footAcquisitionRunning ? "Streaming" : "Settling / Paused"
        } else if isWristConnected && lastFootPacketTime != nil {
            return "Connected (Weak RF)"
        } else if isWristConnected {
            return "Waiting for Foot Pod"
        } else {
            return "Offline"
        }
    }

    override init() {
        super.init()
        self.centralManager = CBCentralManager(delegate: self, queue: nil)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        DispatchQueue.main.async {
            switch central.state {
            case .poweredOn:
                self.isBluetoothReady = true
                self.connectionStatusText = "Scanning..."
                self.startScanning()
            case .poweredOff:
                self.isBluetoothReady = false
                self.isWristConnected = false
                self.footAcquisitionRunning = false
                self.connectionStatusText = "Bluetooth Off"
                self.wristPeripheral = nil
                self.phoneCharacteristic = nil
                self.lastFootPacketTime = nil
            case .unauthorized:
                self.isBluetoothReady = false
                self.isWristConnected = false
                self.connectionStatusText = "Unauthorized (Check Settings)"
            default:
                self.isBluetoothReady = false
                self.connectionStatusText = "Radio State: \(central.state.rawValue)"
            }
        }
    }

    func startScanning() {
        guard centralManager.state == .poweredOn else { return }
        guard wristPeripheral == nil else { return }
        centralManager.stopScan()
        DispatchQueue.main.async { self.connectionStatusText = "Scanning..." }
        centralManager.scanForPeripherals(withServices: [phoneServiceUUID], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    func sendCommandByte(_ byte: UInt8) {
        guard let peripheral = wristPeripheral, let char = phoneCharacteristic else { return }
        if char.properties.contains(.writeWithoutResponse) {
            peripheral.writeValue(Data([byte]), for: char, type: .withoutResponse)
        } else if char.properties.contains(.write) {
            peripheral.writeValue(Data([byte]), for: char, type: .withResponse)
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        guard wristPeripheral == nil else { return }
        let advertisedUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        if advertisedUUIDs.contains(phoneServiceUUID) {
            central.stopScan()
            self.wristPeripheral = peripheral
            self.wristPeripheral?.delegate = self
            DispatchQueue.main.async { self.connectionStatusText = "Connecting..." }
            central.connect(peripheral, options: nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        DispatchQueue.main.async {
            self.isWristConnected = false
            self.connectionStatusText = "Discovering Services..."
        }
        peripheral.discoverServices([phoneServiceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        DispatchQueue.main.async {
            self.isWristConnected = false
            self.footAcquisitionRunning = false
            self.connectionStatusText = "Failed. Retrying..."
        }
        wristPeripheral = nil
        phoneCharacteristic = nil
        startScanning()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        DispatchQueue.main.async {
            self.isWristConnected = false
            self.footAcquisitionRunning = false
            self.lastFootPacketTime = nil
            self.connectionStatusText = "Disconnected. Scanning..."
        }
        wristPeripheral = nil
        phoneCharacteristic = nil
        startScanning()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == phoneServiceUUID }) else {
            centralManager.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics([phoneCharUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let char = service.characteristics?.first(where: {
            $0.uuid == phoneCharUUID && $0.properties.contains(.notify)
        }) else {
            centralManager.cancelPeripheralConnection(peripheral)
            return
        }
        phoneCharacteristic = char
        peripheral.setNotifyValue(true, for: char)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == phoneCharUUID else { return }
        guard error == nil, characteristic.isNotifying else {
            centralManager.cancelPeripheralConnection(peripheral)
            return
        }
        isWristConnected = true
        connectionStatusText = "Subscribed"
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if error == nil, characteristic.uuid == phoneCharUUID, let data = characteristic.value {
            onPacketReceived?(data)
        }
    }
}

// MARK: - App State & V2 Telemetry Manager
class StrideGuardManager: ObservableObject {
    @Published var ble = StrideBLEManager()
    @Published var sessionState: SessionState = .idle
    @Published var selectedActivity: ActivityType = .walking

    // Live Telemetry
    @Published var sessionStartTime: Date = Date()
    @Published var elapsedSeconds: Int = 0
    @Published var currentCadence: Double = 0.0
    @Published var currentStrideTime: Double = 0.0
    @Published var currentSymmetry: Int = 100
    @Published var stepCount: Int = 0
    @Published var totalDistanceMeters: Double = 0.0

    // Kinematics & Separate Real-Time vs Previous Held Ankle Angle
    @Published var currentSpeedMph: Double = 0.0
    @Published var avgSpeedMph: Double = 0.0
    @Published var topSpeedMph: Double = 0.0
    @Published var currentLiveRollAngle: Double = 0.0
    @Published var previousHeldRollAngle: Double = 0.0
    @Published var activeRollAxis: String = "X"
    @Published var isDemoRunning: Bool = false

    // One-way permanent calibration latch
    @Published var isCalibrationLocked: Bool = false
    @Published var baselineCollectedCount: Int = 0
    @Published var baselineTargetCount: Int = 20
    @Published var movementStatus: GaitMovementStatus = .calibrating(collected: 0, target: 20)
    @Published var baselineStrideMs: UInt16 = 0
    @Published var baselineToleranceMs: UInt16 = 0
    @Published var baselineImpactThresholdG: Double = 0.0

    // Alert Counters & Active Banner
    @Published var timingAlerts: Int = 0
    @Published var hardLandings: Int = 0
    @Published var suddenRolls: Int = 0
    @Published var recentAlerts: [V2AlertEvent] = []
    @Published var activeBannerAlert: V2AlertEvent? = nil
    @Published var cadenceTimeSeries: [CadenceTimePoint] = []

    // User Preferences & Personal Stride Calibration
    @AppStorage("wristVibrationEnabled") var wristVibrationEnabled: Bool = true
    @AppStorage("appAudioAlertsEnabled") var appAudioAlertsEnabled: Bool = true
    @AppStorage("speedUnit") var speedUnitRaw: String = SpeedUnit.mph.rawValue
    @AppStorage("sensitivityLevel") var sensitivityRaw: String = DetectionSensitivity.balanced.rawValue
    @AppStorage("userHeightInches") var userHeightInches: Double = 69.0

    var speedUnit: SpeedUnit {
        get { SpeedUnit(rawValue: speedUnitRaw) ?? .mph }
        set { speedUnitRaw = newValue.rawValue }
    }

    var sensitivity: DetectionSensitivity {
        get { DetectionSensitivity(rawValue: sensitivityRaw) ?? .balanced }
        set {
            sensitivityRaw = newValue.rawValue
            ble.sendCommandByte(newValue.commandByte)
        }
    }

    var personalHeightMeters: Double {
        userHeightInches * 0.0254
    }

    @Published var sessions: [StrideSession] = [] {
        didSet {
            SessionStorage.shared.save(sessions: sessions)
        }
    }

    private var timer: AnyCancellable?
    private var halfStepWorkItem: DispatchWorkItem?
    private var bannerDismissItem: DispatchWorkItem?
    private var pendingOppositeStep: Bool = false
    private var alertDeduplicator = V2AlertDeduplicator()
    private var bleObservation: AnyCancellable?
    @Published private(set) var contactSamples: [V2ContactSample] = []
    private var currentBootSession: UInt32?
    private var speedSamples: [Double] = []
    private var lastStepContactDate: Date? = nil
    private var lastValidStrideMs: Double? = nil
    private var smoothedCadence: Double = 0.0
    private var lastRawPacketTimestampMs: UInt32 = 0
    private var lastManualAxisChangeDate: Date = .distantPast
    private let speechSynthesizer = AVSpeechSynthesizer()

    init() {
        self.sessions = SessionStorage.shared.load()
        bleObservation = ble.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        ble.onPacketReceived = { [weak self] data in
            self?.parseV2Packet(data)
        }
    }

    func setManualRollAxis(_ axis: String) {
        activeRollAxis = axis
        lastManualAxisChangeDate = Date()
        currentLiveRollAngle = 0.0
        previousHeldRollAngle = 0.0
        if let ascii = axis.lowercased().utf8.first {
            ble.sendCommandByte(ascii)
        }
    }

    var weeklySteps: [WeeklyActivity] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEEE"

        return (0..<7).reversed().map { offset in
            let dayDate = cal.date(byAdding: .day, value: -offset, to: today)!
            let stepsForDay = sessions
                .filter { cal.isDate($0.date, inSameDayAs: dayDate) }
                .reduce(0) { $0 + $1.steps }
            return WeeklyActivity(
                day: formatter.string(from: dayDate),
                date: dayDate,
                steps: stepsForDay,
                isToday: offset == 0
            )
        }
    }

    func triggerRemoteRecalibration() {
        isCalibrationLocked = false
        baselineCollectedCount = 0
        baselineStrideMs = 0
        baselineImpactThresholdG = 0.0
        movementStatus = .calibrating(collected: 0, target: baselineTargetCount)
        ble.sendCommandByte(UInt8(ascii: "r"))
    }

    func runSystemDemoSequence() {
        guard !isDemoRunning, sessionState == .idle else { return }
        isDemoRunning = true
        // App-only synthetic demonstration; never commands the physical motor.

        let demoAlerts: [V2AlertEvent] = [
            V2AlertEvent(timestampMs: 1000, kind: .timing, bootSession: 1, sequence: 1, primary: 1420, secondary: 1080, cadenceAtEvent: 98),
            V2AlertEvent(timestampMs: 2500, kind: .hardLanding, bootSession: 1, sequence: 2, primary: 285, secondary: 255, cadenceAtEvent: 112),
            V2AlertEvent(timestampMs: 4000, kind: .suddenRoll, bootSession: 1, sequence: 3, primary: 260, secondary: 245, cadenceAtEvent: 104)
        ]

        for (idx, alert) in demoAlerts.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(idx) * 2.2) { [weak self] in
                guard let self = self, self.sessionState == .idle else { return }
                if alert.kind == .suddenRoll {
                    withAnimation(.spring()) {
                        self.currentLiveRollAngle = 24.5
                        self.previousHeldRollAngle = 24.5
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        withAnimation(.easeOut) { self.currentLiveRollAngle = 0.0 }
                    }
                }
                self.playAlertFeedback(for: alert, forceBanner: true)
                if idx == demoAlerts.count - 1 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                        self.isDemoRunning = false
                    }
                }
            }
        }
    }

    func startSession() {
        guard !isDemoRunning else { return }
        sessionState = .active
        sessionStartTime = Date()
        elapsedSeconds = 0
        stepCount = 0
        totalDistanceMeters = 0.0
        timingAlerts = 0
        hardLandings = 0
        suddenRolls = 0
        currentCadence = 0.0
        currentStrideTime = 0.0
        currentSpeedMph = 0.0
        avgSpeedMph = 0.0
        topSpeedMph = 0.0
        currentSymmetry = 100
        previousHeldRollAngle = 0.0
        activeBannerAlert = nil
        lastStepContactDate = nil
        lastValidStrideMs = nil
        smoothedCadence = 0.0
        pendingOppositeStep = false
        halfStepWorkItem?.cancel()
        bannerDismissItem?.cancel()
        speedSamples.removeAll()
        cadenceTimeSeries.removeAll()
        recentAlerts.removeAll()
        contactSamples.removeAll()

        if isCalibrationLocked {
            movementStatus = .calibratedReady
        } else {
            movementStatus = .calibrating(collected: baselineCollectedCount, target: baselineTargetCount)
        }

        timer?.cancel()
        timer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            self?.tick()
        }
    }

    func pauseSession() {
        sessionState = .paused
        pendingOppositeStep = false
        halfStepWorkItem?.cancel()
        timer?.cancel()
    }

    func resumeSession() {
        sessionState = .active
        timer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            self?.tick()
        }
    }

    func endSession() {
        sessionState = .completed
        pendingOppositeStep = false
        halfStepWorkItem?.cancel()
        bannerDismissItem?.cancel()
        activeBannerAlert = nil
        timer?.cancel()
    }

    var averageStrideTime: Double {
        let valid = contactSamples.filter { ($0.flags & 16) != 0 && ($0.flags & 1) == 0 && $0.strideMs >= 480 && $0.strideMs <= 1800 }
        guard !valid.isEmpty else { return 0 }
        return valid.reduce(0.0) { $0 + Double($1.strideMs) } / Double(valid.count) / 1000.0
    }

    func saveSession() {
        let avgCad = cadenceTimeSeries.isEmpty
            ? Int(currentCadence)
            : Int(cadenceTimeSeries.map { $0.cadence }.reduce(0, +) / Double(cadenceTimeSeries.count))
        let computedAvgSpeed = speedSamples.isEmpty
            ? currentSpeedMph
            : (speedSamples.reduce(0, +) / Double(speedSamples.count))

        let newSession = StrideSession(
            date: sessionStartTime,
            activity: selectedActivity,
            durationSec: max(1, elapsedSeconds),
            avgCadence: avgCad,
            avgStrideTime: averageStrideTime,
            symmetry: currentSymmetry,
            steps: stepCount,
            distanceMeters: totalDistanceMeters,
            avgSpeedMph: Double(round(10.0 * computedAvgSpeed) / 10.0),
            topSpeedMph: max(topSpeedMph, currentSpeedMph),
            ankleContactAngleDeg: previousHeldRollAngle,
            timingAlerts: timingAlerts,
            hardLandings: hardLandings,
            suddenRolls: suddenRolls,
            alertsLog: recentAlerts,
            contactSamples: contactSamples
        )
        sessions.insert(newSession, at: 0)
        resetToIdle()
    }

    func deleteSession(id: UUID) {
        sessions.removeAll { $0.id == id }
    }

    func discardSession() { resetToIdle() }

    private func resetToIdle() {
        sessionState = .idle
        elapsedSeconds = 0
        stepCount = 0
        totalDistanceMeters = 0.0
        activeBannerAlert = nil
        pendingOppositeStep = false
        halfStepWorkItem?.cancel()
        bannerDismissItem?.cancel()
        cadenceTimeSeries.removeAll()
        timer?.cancel()
    }

    private func tick() {
        elapsedSeconds += 1

        if isCalibrationLocked, let lastStep = lastStepContactDate {
            if Date().timeIntervalSince(lastStep) > 2.5 {
                if movementStatus != .stoppedStanding {
                    movementStatus = .stoppedStanding
                }
                currentCadence = 0.0
                currentSpeedMph = 0.0
                smoothedCadence = 0.0
            }
        }
    }

    private func lockCalibrationPermanent() {
        if !isCalibrationLocked {
            isCalibrationLocked = true
        }
        baselineCollectedCount = baselineTargetCount
        if case .calibrating = movementStatus {
            movementStatus = .calibratedReady
        }
    }

    private func playAlertFeedback(for alert: V2AlertEvent, forceBanner: Bool = false) {
        guard alert.kind != .timing, (sessionState == .active || forceBanner) else { return }

        bannerDismissItem?.cancel()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) {
            activeBannerAlert = alert
        }
        let item = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.25)) {
                self?.activeBannerAlert = nil
            }
        }
        bannerDismissItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: item)

        guard appAudioAlertsEnabled else { return }
        #if canImport(UIKit)
        let style: UIImpactFeedbackGenerator.FeedbackStyle = alert.pulses >= 2 ? .heavy : .medium
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare()
        generator.impactOccurred()
        if alert.pulses >= 2 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                generator.impactOccurred()
            }
        }
        #endif

        if !speechSynthesizer.isSpeaking {
            let utterance = AVSpeechUtterance(string: alert.voicePrompt)
            utterance.rate = 0.54
            utterance.volume = 0.9
            speechSynthesizer.speak(utterance)
        }
    }

    private func recordStrideSteps(halfStrideDelaySec: Double, singleStepDistanceMeters: Double) {
        halfStepWorkItem?.cancel()

        if pendingOppositeStep {
            stepCount += 1
            totalDistanceMeters += singleStepDistanceMeters
            pendingOppositeStep = false
        }

        stepCount += 1
        totalDistanceMeters += singleStepDistanceMeters

        pendingOppositeStep = true
        let clampedDelay = min(1.1, max(0.25, halfStrideDelaySec))
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.sessionState == .active, self.pendingOppositeStep else { return }
            self.stepCount += 1
            self.totalDistanceMeters += singleStepDistanceMeters
            self.pendingOppositeStep = false
        }
        halfStepWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + clampedDelay, execute: item)
    }

    private func observeFootBoot(_ boot: UInt32) {
        guard currentBootSession != boot else { return }
        currentBootSession = boot
        isCalibrationLocked = false
        baselineCollectedCount = 0
        baselineStrideMs = 0
        baselineToleranceMs = 0
        baselineImpactThresholdG = 0
        movementStatus = .calibrating(collected: 0, target: baselineTargetCount)
        lastRawPacketTimestampMs = 0
        lastStepContactDate = nil
        lastValidStrideMs = nil
        smoothedCadence = 0
        pendingOppositeStep = false
        halfStepWorkItem?.cancel()
    }

    private func parseV2Packet(_ data: Data) {
        guard data.count == 20 else { return }

        guard let packet = V2PacketReader(data),
              let kind = StrideGaitV2.Kind(rawValue: packet.u8(3)) else { return }
        let timestampMs = packet.u32(4)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }

                self.ble.lastFootPacketTime = Date()

                switch kind {
                case .raw:
                    let axMilliG = Double(packet.i16(8)) / 1000.0
                    let ayMilliG = Double(packet.i16(10)) / 1000.0
                    let azMilliG = Double(packet.i16(12)) / 1000.0
                    let gxDeciDps = Double(packet.i16(14)) / 10.0
                    let gyDeciDps = Double(packet.i16(16)) / 10.0
                    let gzDeciDps = Double(packet.i16(18)) / 10.0

                    let rollRateDps: Double
                    let tiltRad: Double
                    if self.activeRollAxis == "Y" {
                        rollRateDps = gyDeciDps
                        tiltRad = atan2(axMilliG, sqrt(ayMilliG * ayMilliG + azMilliG * azMilliG))
                    } else if self.activeRollAxis == "Z" {
                        rollRateDps = gzDeciDps
                        tiltRad = atan2(axMilliG, sqrt(ayMilliG * ayMilliG + azMilliG * azMilliG))
                    } else {
                        rollRateDps = gxDeciDps
                        tiltRad = atan2(ayMilliG, sqrt(axMilliG * axMilliG + azMilliG * azMilliG))
                    }

                    let gravityAngleDeg = tiltRad * (180.0 / .pi)
                    let dtSec: Double
                    if self.lastRawPacketTimestampMs > 0 && timestampMs > self.lastRawPacketTimestampMs {
                        dtSec = min(0.25, Double(timestampMs - self.lastRawPacketTimestampMs) / 1000.0)
                    } else {
                        dtSec = 0.10
                    }
                    self.lastRawPacketTimestampMs = timestampMs

                    let gyroIntegrated = self.currentLiveRollAngle + (rollRateDps * dtSec)
                    let blended = 0.72 * gyroIntegrated + 0.28 * gravityAngleDeg
                    self.currentLiveRollAngle = abs(blended) < 1.2 ? 0.0 : Double(round(10.0 * blended) / 10.0)

                case .contact:
                    let strideMs = packet.u16(8)
                    let rollDeciDeg = packet.i16(14)
                    let flags = packet.u16(16)
                    let baselineCount = Int(packet.u8(18))

                    let packetCalibrated = (flags & 64) != 0
                    let validInterval = (flags & 16) != 0

                    if !self.isCalibrationLocked {
                        let clampedCount = min(self.baselineTargetCount, max(self.baselineCollectedCount, baselineCount))
                        self.baselineCollectedCount = clampedCount
                        if packetCalibrated || clampedCount >= self.baselineTargetCount {
                            self.lockCalibrationPermanent()
                        } else {
                            let nextStatus = GaitMovementStatus.calibrating(
                                collected: clampedCount,
                                target: self.baselineTargetCount
                            )
                            if self.movementStatus != nextStatus {
                                self.movementStatus = nextStatus
                            }
                        }
                    }

                    guard self.sessionState == .active else { return }
                    self.contactSamples.append(V2ContactSample(
                        receivedAt: Date(), footTimestampMs: timestampMs,
                        bootSession: self.currentBootSession ?? 0, strideMs: strideMs,
                        peakCentiG: packet.u16(10), rollDps: packet.u16(12),
                        rollDeciDeg: rollDeciDeg, flags: flags))
                    guard (flags & 1) == 0 else { return } // clipped: record, not metrics
                    self.lastStepContactDate = Date()

                    let minStrideMs: UInt16 = 480
                    let maxStrideMs: UInt16 = 1800

                    if validInterval && strideMs >= minStrideMs && strideMs <= maxStrideMs {
                        if self.isCalibrationLocked && self.movementStatus != .walking {
                            self.movementStatus = .walking
                        }

                        let strideSeconds = Double(strideMs) / 1000.0
                        let instantCadence = 120.0 / strideSeconds

                        if self.smoothedCadence == 0.0 {
                            self.smoothedCadence = instantCadence
                        } else {
                            self.smoothedCadence = (0.65 * instantCadence) + (0.35 * self.smoothedCadence)
                        }

                        self.currentCadence = self.smoothedCadence
                        self.currentStrideTime = Double(round(100.0 * strideSeconds) / 100.0)

                        let baseTwoStepMeters = self.personalHeightMeters * 0.83
                        let cadenceScale = min(1.30, max(0.70, self.currentCadence / 110.0))
                        let activityMult = self.selectedActivity == .running ? 1.45 : 1.0
                        let twoStepStrideMeters = baseTwoStepMeters * cadenceScale * activityMult

                        if self.sessionState == .active {
                            self.recordStrideSteps(
                                halfStrideDelaySec: strideSeconds / 2.0,
                                singleStepDistanceMeters: twoStepStrideMeters / 2.0
                            )
                        }

                        let speedMps = twoStepStrideMeters / strideSeconds
                        let mph = speedMps * 2.23694
                        self.currentSpeedMph = Double(round(10.0 * mph) / 10.0)
                        self.topSpeedMph = max(self.topSpeedMph, self.currentSpeedMph)
                        self.speedSamples.append(self.currentSpeedMph)

                        if let prevMs = self.lastValidStrideMs {
                            let avgMs = (prevMs + Double(strideMs)) / 2.0
                            let diffPct = (abs(Double(strideMs) - prevMs) / avgMs) * 100.0
                            let sym = Int(round(max(50.0, min(100.0, 100.0 - diffPct))))
                            self.currentSymmetry = sym
                        }
                        self.lastValidStrideMs = Double(strideMs)

                        self.cadenceTimeSeries.append(CadenceTimePoint(timestamp: Date(), cadence: self.currentCadence))

                    } else {
                        if self.sessionState == .active {
                            let defaultStepMeters = self.personalHeightMeters * (self.selectedActivity == .running ? 0.55 : 0.38)
                            self.stepCount += 1
                            self.totalDistanceMeters += defaultStepMeters
                        }
                        if self.isCalibrationLocked && !validInterval && self.movementStatus != .stoppedStanding {
                            self.movementStatus = .stoppedStanding
                        }
                    }

                    let rawAngle = Double(rollDeciDeg) / 10.0
                    self.previousHeldRollAngle = abs(rawAngle) < 2.0 ? 0.0 : rawAngle

                case .baseline:
                    self.observeFootBoot(packet.u32(8))
                    let strideMs = packet.u16(12)
                    let tolMs = packet.u16(14)
                    let impactCentiG = packet.u16(16)
                    self.baselineStrideMs = strideMs
                    self.baselineToleranceMs = tolMs
                    self.baselineImpactThresholdG = Double(impactCentiG) / 100.0
                    self.lockCalibrationPermanent()

                case .timing, .hardLanding, .suddenRoll:
                    let boot = packet.u32(8)
                    let seq = packet.u32(12)
                    let p1 = packet.u16(16)
                    let p2 = packet.i16(18)

                    self.observeFootBoot(boot)
                    guard self.alertDeduplicator.accept(boot: boot, sequence: seq),
                          self.sessionState == .active else { return }
                    if kind == .suddenRoll {
                        self.previousHeldRollAngle = Double(p2) / 10.0
                    }
                    do {
                        if kind == .timing { self.timingAlerts += 1 }
                        else if kind == .hardLanding { self.hardLandings += 1 }
                        else if kind == .suddenRoll { self.suddenRolls += 1 }

                        let alert = V2AlertEvent(
                            timestampMs: timestampMs,
                            kind: kind,
                            bootSession: boot,
                            sequence: seq,
                            primary: p1,
                            secondary: p2,
                            cadenceAtEvent: self.currentCadence
                        )
                        self.recentAlerts.insert(alert, at: 0)
                        self.playAlertFeedback(for: alert)
                    }

                case .status:
                    let boot = packet.u32(8)
                    let state = packet.u16(12)

                    let reportedAxis: String
                    if (state & 64) != 0 { reportedAxis = "Z" }
                    else if (state & 32) != 0 { reportedAxis = "Y" }
                    else { reportedAxis = "X" }

                    self.observeFootBoot(boot)
                    self.activeRollAxis = reportedAxis

                    let isHandheld = (state & 8) != 0
                    self.baselineTargetCount = isHandheld ? 8 : 20
                    self.ble.footAcquisitionRunning = (state & 1) != 0 && (state & 16) == 0

                    if (state & 2) != 0 {
                        self.lockCalibrationPermanent()
                    } else if self.isCalibrationLocked {
                        self.isCalibrationLocked = false
                        self.baselineCollectedCount = 0
                        self.movementStatus = .calibrating(collected: 0, target: self.baselineTargetCount)
                    }

                case .ack:
                    self.observeFootBoot(packet.u32(8))
                    let state = packet.u16(14)
                    let bCount = Int(packet.u8(16))
                    let bTarget = Int(packet.u8(17))
                    if bTarget > 0 { self.baselineTargetCount = bTarget }
                    if !self.isCalibrationLocked {
                        self.baselineCollectedCount = min(self.baselineTargetCount, bCount)
                    }
                    if (state & 2) != 0 || bCount >= self.baselineTargetCount {
                        self.lockCalibrationPermanent()
                    }

                }
            }
    }
}

// MARK: - Root View
struct ContentView: View {
    @StateObject private var manager = StrideGuardManager()
    @State private var selectedTab: Int = 0

    var body: some View {
        ZStack {
            StrideTheme.background.ignoresSafeArea()

            VStack(spacing: 0) {
                TabView(selection: $selectedTab) {
                    HomeView()
                        .tabItem { Label("Home", systemImage: "figure.walk") }
                        .tag(0)

                    TrendsView()
                        .tabItem { Label("Trends", systemImage: "chart.line.uptrend.xyaxis") }
                        .tag(1)

                    DevicesView()
                        .tabItem { Label("Devices", systemImage: "sensor.tag.radiowaves.forward.fill") }
                        .tag(2)

                    HistoryView()
                        .tabItem { Label("History", systemImage: "list.bullet.rectangle.portrait") }
                        .tag(3)

                    ProfileView()
                        .tabItem { Label("Me", systemImage: "person.crop.circle") }
                        .tag(4)
                }
                .tint(StrideTheme.primaryBlue)
            }
            .frame(maxWidth: 540)
            .background(StrideTheme.cardBackground)
            .shadow(color: Color.black.opacity(0.06), radius: 16, x: 0, y: 4)
        }
        .environmentObject(manager)
        .onAppear {
            manager.ble.startScanning()
        }
    }
}

// MARK: - 1. Home Tab & Live Session
struct HomeView: View {
    @EnvironmentObject var manager: StrideGuardManager

    var body: some View {
        NavigationStack {
            ZStack {
                StrideTheme.background.ignoresSafeArea()

                switch manager.sessionState {
                case .idle:
                    IdleHomeDashboard()
                case .active, .paused:
                    LiveSessionView()
                case .completed:
                    SessionSummaryView()
                }
            }
            .navigationTitle("StrideGuard")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
    }
}

struct IdleHomeDashboard: View {
    @EnvironmentObject var manager: StrideGuardManager

    var todaySteps: Int {
        manager.weeklySteps.last?.steps ?? 0
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 18) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("READY FOR GAIT CAPTURE")
                                .font(.caption2.bold())
                                .tracking(1.1)
                                .foregroundColor(.white.opacity(0.8))
                            Text("StrideGuard V2")
                                .font(.title2.bold())
                                .foregroundColor(.white)
                        }
                        Spacer()
                        Image(systemName: "shoeprints.fill")
                            .font(.system(size: 32))
                            .foregroundColor(StrideTheme.accentOrange)
                    }

                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("TODAY'S STEPS")
                                .font(.caption2.bold())
                                .foregroundColor(.white.opacity(0.75))
                            Text("\(todaySteps)")
                                .font(.title3.bold())
                                .foregroundColor(.white)
                        }
                        Divider().background(.white.opacity(0.3)).frame(height: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("SAVED SESSIONS")
                                .font(.caption2.bold())
                                .foregroundColor(.white.opacity(0.75))
                            Text("\(manager.sessions.count)")
                                .font(.title3.bold())
                                .foregroundColor(.white)
                        }
                    }
                }
                .padding(18)
                .background(
                    LinearGradient(
                        colors: [StrideTheme.navyBlue, StrideTheme.primaryBlue],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .cornerRadius(20)
                .padding(.horizontal)
                .padding(.top, 8)

                VStack(alignment: .leading, spacing: 10) {
                    Text("ACTIVITY PROFILE").font(.caption.bold()).foregroundColor(.secondary)
                    Picker("Activity", selection: $manager.selectedActivity) {
                        ForEach(ActivityType.allCases) { act in
                            Label(act.rawValue, systemImage: act.icon).tag(act)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                .padding()
                .background(StrideTheme.cardBackground)
                .cornerRadius(16)
                .padding(.horizontal)

                VStack(spacing: 12) {
                    DeviceStatusRow(
                        title: "Wrist Gateway",
                        statusText: manager.ble.connectionStatusText,
                        isConnected: manager.ble.isWristConnected,
                        icon: "applewatch"
                    )
                    Divider()
                    DeviceStatusRow(
                        title: "Foot Sensor (V2)",
                        statusText: manager.ble.footStatusLabel,
                        isConnected: manager.ble.isFootStreamingLive,
                        icon: "shoe.fill"
                    )

                    if !manager.ble.isWristConnected {
                        Button(action: { manager.ble.startScanning() }) {
                            HStack {
                                Image(systemName: "arrow.clockwise")
                                Text("Scan for Wrist Unit")
                            }
                            .font(.caption.bold())
                            .foregroundColor(StrideTheme.primaryBlue)
                            .padding(.vertical, 6)
                        }
                    }
                }
                .padding()
                .background(StrideTheme.cardBackground)
                .cornerRadius(16)
                .padding(.horizontal)

                Button(action: { withAnimation { manager.startSession() } }) {
                    HStack(spacing: 8) {
                        Image(systemName: "play.fill")
                        Text("Start Live Session").font(.headline)
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(StrideTheme.primaryBlue)
                    .cornerRadius(16)
                    .shadow(color: StrideTheme.primaryBlue.opacity(0.3), radius: 8, x: 0, y: 4)
                }
                .padding(.horizontal)

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("7-DAY STEP VOLUME").font(.caption.bold()).foregroundColor(.secondary)
                        Spacer()
                        Image(systemName: "flame.fill").foregroundColor(StrideTheme.accentOrange)
                    }
                    Chart(manager.weeklySteps) { item in
                        BarMark(x: .value("Day", item.day), y: .value("Steps", item.steps))
                            .foregroundStyle(item.isToday ? StrideTheme.accentOrange : StrideTheme.primaryBlue.opacity(0.45))
                            .cornerRadius(6)
                    }
                    .frame(height: 120)
                }
                .padding()
                .background(StrideTheme.cardBackground)
                .cornerRadius(16)
                .padding(.horizontal)
            }
            .padding(.bottom, 24)
        }
    }
}

struct LiveSessionView: View {
    @EnvironmentObject var manager: StrideGuardManager
    @State private var selectedChartScale: LiveChartScale = .oneMin

    var timeFormatted: String {
        let m = manager.elapsedSeconds / 60
        let s = manager.elapsedSeconds % 60
        return String(format: "%02d:%02d", m, s)
    }

    var visibleSeries: [CadenceTimePoint] {
        guard let window = selectedChartScale.windowSeconds else {
            return manager.cadenceTimeSeries
        }
        let cutoff = Date().addingTimeInterval(-window)
        return manager.cadenceTimeSeries.filter { $0.timestamp >= cutoff }
    }

    var visibleAlertMarkers: [V2AlertEvent] {
        guard let firstTime = visibleSeries.first?.timestamp else { return [] }
        return manager.recentAlerts.filter { $0.date >= firstTime }
    }

    var dynamicYDomain: ClosedRange<Double> {
        let values = visibleSeries.map { $0.cadence }
        guard let minVal = values.min(), let maxVal = values.max(), !values.isEmpty else {
            return 60...180
        }
        let spread = maxVal - minVal
        let padding = max(8.0, spread * 0.25)
        let lower = max(0.0, floor((minVal - padding) / 5.0) * 5.0)
        let upper = ceil((maxVal + padding) / 5.0) * 5.0
        return lower == upper ? (max(0, lower - 10)...(upper + 10)) : (lower...upper)
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                HStack {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(manager.sessionState == .active ? StrideTheme.successGreen : StrideTheme.warningAmber)
                            .frame(width: 10, height: 10)
                        Text(manager.sessionState == .active ? "LIVE RECORDING" : "PAUSED")
                            .font(.caption.bold())
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Text(timeFormatted)
                        .font(.system(.title3, design: .monospaced).bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(StrideTheme.cardBackground)
                        .cornerRadius(8)
                }
                .padding(.horizontal)
                .padding(.top, 4)

                if let banner = manager.activeBannerAlert {
                    HStack(spacing: 12) {
                        Image(systemName: banner.iconName)
                            .font(.title2.bold())
                            .foregroundColor(.white)
                            .frame(width: 40, height: 40)
                            .background(Color.white.opacity(0.2))
                            .cornerRadius(10)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(banner.title.uppercased())
                                .font(.caption.bold())
                                .foregroundColor(.white)
                            Text(banner.detailText)
                                .font(.caption2)
                                .foregroundColor(.white.opacity(0.92))
                        }
                        Spacer()
                        Text("\(banner.pulses)x Pulse")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.25))
                            .foregroundColor(.white)
                            .cornerRadius(6)
                    }
                    .padding(12)
                    .background(banner.accentColor)
                    .cornerRadius(14)
                    .padding(.horizontal)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("LIVE CADENCE").font(.caption.bold()).foregroundColor(.secondary)
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text("\(Int(manager.currentCadence))")
                                    .font(.system(size: 38, weight: .bold, design: .rounded))
                                    .foregroundColor(StrideTheme.primaryBlue)
                                Text("SPM")
                                    .font(.subheadline.bold())
                                    .foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                        Text(manager.movementStatus.badgeText)
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(manager.movementStatus.badgeColor.opacity(0.15))
                            .foregroundColor(manager.movementStatus.badgeColor)
                            .cornerRadius(8)
                    }

                    if !manager.isCalibrationLocked {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(
                                value: Double(manager.baselineCollectedCount),
                                total: Double(max(1, manager.baselineTargetCount))
                            )
                            .tint(StrideTheme.accentOrange)
                            Text("Baseline Progress: \(manager.baselineCollectedCount) of \(manager.baselineTargetCount) strides (impact and roll alerts enabled after startup settling)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    } else if manager.baselineStrideMs > 0 {
                        HStack(spacing: 12) {
                            Label(String(format: "Baseline: %.2fs stride", Double(manager.baselineStrideMs) / 1000.0), systemImage: "checkmark.seal.fill")
                            if manager.baselineImpactThresholdG > 0 {
                                Text(String(format: "• %.2fg impact limit", manager.baselineImpactThresholdG))
                            }
                        }
                        .font(.caption2.bold())
                        .foregroundColor(StrideTheme.successGreen)
                    }

                    Picker("Time Scale", selection: $selectedChartScale) {
                        ForEach(LiveChartScale.allCases) { scale in
                            Text(scale.rawValue).tag(scale)
                        }
                    }
                    .pickerStyle(.segmented)

                    if visibleSeries.isEmpty {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(Color.gray.opacity(0.06))
                                .frame(height: 170)
                            Text(manager.isCalibrationLocked
                                 ? "Calibrated — baseline locked, waiting for next step..."
                                 : "Walk steadily to collect \(manager.baselineTargetCount) baseline strides...")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal)
                        }
                    } else {
                        Chart {
                            ForEach(visibleSeries) { pt in
                                LineMark(x: .value("Time", pt.timestamp), y: .value("Cadence", pt.cadence))
                                    .interpolationMethod(.linear)
                                    .foregroundStyle(StrideTheme.primaryBlue)
                                    .lineStyle(StrokeStyle(lineWidth: 2.5))

                                AreaMark(x: .value("Time", pt.timestamp), y: .value("Cadence", pt.cadence))
                                    .interpolationMethod(.linear)
                                    .foregroundStyle(
                                        LinearGradient(
                                            colors: [StrideTheme.primaryBlue.opacity(0.28), .clear],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        )
                                    )
                            }

                            ForEach(visibleAlertMarkers) { alert in
                                PointMark(
                                    x: .value("Alert Time", alert.date),
                                    y: .value("Alert Cadence", alert.cadenceAtEvent)
                                )
                                .foregroundStyle(alert.accentColor)
                                .symbolSize(80)
                            }
                        }
                        .frame(height: 170)
                        .chartYScale(domain: dynamicYDomain)
                        .animation(.easeInOut(duration: 0.25), value: selectedChartScale)
                        .chartXAxis {
                            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                                AxisGridLine()
                                AxisTick()
                                AxisValueLabel(format: .dateTime.minute().second())
                            }
                        }
                    }
                }
                .padding()
                .background(StrideTheme.cardBackground)
                .cornerRadius(18)
                .padding(.horizontal)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                    MetricCard(title: "CURRENT SPEED", value: manager.speedUnit.formatSpeed(fromMph: manager.currentSpeedMph), icon: "speedometer", tint: StrideTheme.primaryBlue)
                    MetricCard(title: "TOTAL DISTANCE", value: manager.speedUnit.formatDistance(fromMeters: manager.totalDistanceMeters), icon: "point.topleft.down.curvedto.point.bottomright.up", tint: StrideTheme.successGreen)
                    MetricCard(title: "TOTAL STEPS", value: "\(manager.stepCount)", icon: "shoeprints.fill", tint: StrideTheme.accentOrange)
                    MetricCard(title: "STRIDE TIME", value: String(format: "%.2fs", manager.currentStrideTime), icon: "timer", tint: .indigo)
                    MetricCard(title: "CURRENT ANGLE", value: "N/A (USB only)", icon: "angle", tint: .teal)
                    MetricCard(title: "PREVIOUS ANGLE", value: String(format: "%.1f°", manager.previousHeldRollAngle), icon: "clock.arrow.circlepath", tint: .secondary)
                    MetricCard(title: "TIMING CONSISTENCY", value: "\(manager.currentSymmetry)%", icon: "arrow.left.arrow.right", tint: StrideTheme.primaryBlue)
                    MetricCard(title: "HARD LANDINGS", value: "\(manager.hardLandings)", icon: "arrow.down.to.line.compact", tint: manager.hardLandings > 0 ? StrideTheme.alertRed : .gray)
                    MetricCard(title: "EXTREME ROLLS", value: "\(manager.suddenRolls)", icon: "exclamationmark.octagon.fill", tint: manager.suddenRolls > 0 ? StrideTheme.rollPurple : .gray)
                    MetricCard(title: "TIMING ALERTS", value: "\(manager.timingAlerts)", icon: "metronome.fill", tint: manager.timingAlerts > 0 ? StrideTheme.accentOrange : .gray)
                }
                .padding(.horizontal)

                if !manager.recentAlerts.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("LIVE GAIT ALERTS LOG").font(.caption.bold()).foregroundColor(.secondary)
                        ForEach(manager.recentAlerts.prefix(5)) { alert in
                            HStack(spacing: 10) {
                                Image(systemName: alert.iconName)
                                    .font(.caption.bold())
                                    .foregroundColor(alert.accentColor)
                                    .frame(width: 24, height: 24)
                                    .background(alert.accentColor.opacity(0.14))
                                    .cornerRadius(6)

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(alert.title).font(.caption.bold())
                                    if !alert.detailText.isEmpty {
                                        Text(alert.detailText)
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                }
                                Spacer()
                                Text("\(alert.pulses) Pulse\(alert.pulses > 1 ? "s" : "")")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(alert.accentColor.opacity(0.12))
                                    .foregroundColor(alert.accentColor)
                                    .cornerRadius(4)
                            }
                            .padding(8)
                            .background(Color.gray.opacity(0.06))
                            .cornerRadius(8)
                        }
                    }
                    .padding()
                    .background(StrideTheme.cardBackground)
                    .cornerRadius(16)
                    .padding(.horizontal)
                }

                HStack(spacing: 12) {
                    if manager.sessionState == .active {
                        Button(action: { manager.pauseSession() }) {
                            Label("Pause", systemImage: "pause.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .frame(height: 50)
                                .background(StrideTheme.cardBackground)
                                .foregroundColor(.primary)
                                .cornerRadius(14)
                        }
                    } else {
                        Button(action: { manager.resumeSession() }) {
                            Label("Resume", systemImage: "play.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .frame(height: 50)
                                .background(StrideTheme.primaryBlue)
                                .foregroundColor(.white)
                                .cornerRadius(14)
                        }
                    }

                    Button(action: { manager.endSession() }) {
                        Label("End", systemImage: "stop.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .background(StrideTheme.alertRed.opacity(0.12))
                            .foregroundColor(StrideTheme.alertRed)
                            .cornerRadius(14)
                    }
                }
                .padding(.horizontal)
            }
            .padding(.bottom, 24)
        }
    }
}

struct SessionSummaryView: View {
    @EnvironmentObject var manager: StrideGuardManager

    var draftCSVURL: URL? {
        let draft = StrideSession(
            date: Date(),
            activity: manager.selectedActivity,
            durationSec: max(1, manager.elapsedSeconds),
            avgCadence: Int(manager.currentCadence),
            avgStrideTime: manager.averageStrideTime,
            symmetry: manager.currentSymmetry,
            steps: manager.stepCount,
            distanceMeters: manager.totalDistanceMeters,
            avgSpeedMph: manager.currentSpeedMph,
            topSpeedMph: max(manager.topSpeedMph, manager.currentSpeedMph),
            ankleContactAngleDeg: manager.previousHeldRollAngle,
            timingAlerts: manager.timingAlerts,
            hardLandings: manager.hardLandings,
            suddenRolls: manager.suddenRolls,
            alertsLog: manager.recentAlerts,
            contactSamples: manager.contactSamples
        )
        return SessionStorage.shared.writeTempCSV(
            content: draft.exportCSV(speedUnit: manager.speedUnit),
            filename: "StrideGuard_Session_\(Int(Date().timeIntervalSince1970)).csv"
        )
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 18) {
                VStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 46))
                        .foregroundColor(StrideTheme.successGreen)
                        .padding(.top, 14)
                    Text("Session Complete").font(.title2.bold())
                    Text("Review metrics before saving or exporting CSV").font(.caption).foregroundColor(.secondary)
                }

                VStack(spacing: 14) {
                    SummaryStatRow(label: "Activity", value: manager.selectedActivity.rawValue, icon: manager.selectedActivity.icon)
                    Divider()
                    SummaryStatRow(label: "Total Distance", value: manager.speedUnit.formatDistance(fromMeters: manager.totalDistanceMeters), icon: "point.topleft.down.curvedto.point.bottomright.up")
                    Divider()
                    SummaryStatRow(label: "Total Steps", value: "\(manager.stepCount)", icon: "shoeprints.fill")
                    Divider()
                    SummaryStatRow(label: "Avg Cadence", value: "\(Int(manager.currentCadence)) SPM", icon: "speedometer")
                    Divider()
                    SummaryStatRow(label: "Top Speed", value: manager.speedUnit.formatSpeed(fromMph: manager.topSpeedMph), icon: "bolt.fill")
                    Divider()
                    SummaryStatRow(label: "Timing Consistency (estimate)", value: "\(manager.currentSymmetry)%", icon: "arrow.left.arrow.right")
                    Divider()
                    SummaryStatRow(label: "Last Step Roll Angle", value: String(format: "%.1f°", manager.previousHeldRollAngle), icon: "angle")
                    Divider()
                    SummaryStatRow(label: "Avg Stride Time", value: String(format: "%.2fs", manager.averageStrideTime), icon: "timer")
                    Divider()
                    SummaryStatRow(label: "Hard Landings (2 Pulses)", value: "\(manager.hardLandings)", icon: "arrow.down.to.line.compact")
                    Divider()
                    SummaryStatRow(label: "Extreme Ankle Rolls (3 Pulses)", value: "\(manager.suddenRolls)", icon: "exclamationmark.octagon")
                    Divider()
                    SummaryStatRow(label: "Timing Deviations (Log Only)", value: "\(manager.timingAlerts)", icon: "metronome")
                }
                .padding()
                .background(StrideTheme.cardBackground)
                .cornerRadius(18)
                .padding(.horizontal)

                VStack(spacing: 10) {
                    Button(action: { manager.saveSession() }) {
                        Text("Save Session")
                            .font(.headline)
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(StrideTheme.primaryBlue)
                            .cornerRadius(14)
                    }

                    if let csvURL = draftCSVURL {
                        ShareLink(item: csvURL) {
                            Label("Export Session CSV", systemImage: "square.and.arrow.up")
                                .font(.subheadline.bold())
                                .foregroundColor(StrideTheme.primaryBlue)
                                .frame(maxWidth: .infinity)
                                .frame(height: 46)
                                .background(StrideTheme.primaryBlue.opacity(0.12))
                                .cornerRadius(12)
                        }
                    }

                    Button(action: { manager.discardSession() }) {
                        Text("Discard Session")
                            .font(.subheadline.bold())
                            .foregroundColor(.secondary)
                            .padding(.vertical, 6)
                    }
                }
                .padding(.horizontal)
            }
            .padding(.bottom, 24)
        }
    }
}

// MARK: - 2. Trends Tab
struct TrendsView: View {
    @EnvironmentObject var manager: StrideGuardManager
    @State private var selectedRange: TrendTimeRange = .weekly
    @State private var selectedMetric: TrendMetric = .cadence

    var filteredSessions: [StrideSession] {
        let cutoff = Calendar.current.date(byAdding: .day, value: -selectedRange.daysBack, to: Date()) ?? Date.distantPast
        return manager.sessions
            .filter { $0.date >= cutoff }
            .sorted { $0.date < $1.date }
    }

    var trendPoints: [TrendDataPoint] {
        filteredSessions.map { session in
            let val: Double
            switch selectedMetric {
            case .cadence: val = Double(session.avgCadence)
            case .speed: val = manager.speedUnit.convertSpeed(fromMph: session.avgSpeedMph)
            case .strideTime: val = session.avgStrideTime
            case .symmetry: val = Double(session.symmetry)
            }
            return TrendDataPoint(date: session.date, value: val)
        }
    }

    var trendYDomain: ClosedRange<Double> {
        let values = trendPoints.map { $0.value }
        guard let minVal = values.min(), let maxVal = values.max(), !values.isEmpty else {
            return 0...100
        }
        let spread = maxVal - minVal
        let padding = max(selectedMetric == .strideTime ? 0.1 : 4.0, spread * 0.25)
        let lower = max(0.0, minVal - padding)
        let upper = maxVal + padding
        return lower == upper ? (max(0, lower - 1)...(upper + 1)) : (lower...upper)
    }

    var averageValueText: String {
        guard !trendPoints.isEmpty else { return "--" }
        let avg = trendPoints.map { $0.value }.reduce(0, +) / Double(trendPoints.count)
        let format = selectedMetric == .strideTime ? "%.2f" : "%.1f"
        return "\(String(format: format, avg)) \(selectedMetric.unit(speedUnit: manager.speedUnit))"
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 18) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(TrendTimeRange.allCases) { range in
                                Button(action: { selectedRange = range }) {
                                    Text(range.rawValue)
                                        .font(.caption.bold())
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(selectedRange == range ? StrideTheme.primaryBlue : Color.gray.opacity(0.15))
                                        .foregroundColor(selectedRange == range ? .white : .primary)
                                        .cornerRadius(8)
                                }
                            }
                        }
                        .padding(.horizontal)
                    }

                    Picker("Metric", selection: $selectedMetric) {
                        ForEach(TrendMetric.allCases) { metric in
                            Text(metric.rawValue).tag(metric)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(selectedMetric.rawValue.uppercased()) (\(selectedRange.rawValue.uppercased()))")
                                    .font(.caption.bold())
                                    .foregroundColor(.secondary)
                                Text("Average: \(averageValueText)")
                                    .font(.headline)
                                    .foregroundColor(StrideTheme.primaryBlue)
                            }
                            Spacer()
                            Text("\(trendPoints.count) session\(trendPoints.count == 1 ? "" : "s")")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        if trendPoints.isEmpty {
                            ZStack {
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(Color.gray.opacity(0.06))
                                    .frame(height: 180)
                                Text("Record and save a session to view trends")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        } else {
                            Chart(trendPoints) { pt in
                                LineMark(x: .value("Date", pt.date), y: .value("Value", pt.value))
                                    .interpolationMethod(.linear)
                                    .foregroundStyle(StrideTheme.primaryBlue)
                                    .lineStyle(StrokeStyle(lineWidth: 2.5))

                                PointMark(x: .value("Date", pt.date), y: .value("Value", pt.value))
                                    .foregroundStyle(StrideTheme.accentOrange)
                            }
                            .frame(height: 180)
                            .chartYScale(domain: trendYDomain)
                            .chartXAxis {
                                AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                                    AxisGridLine()
                                    AxisTick()
                                    AxisValueLabel(format: .dateTime.month().day())
                                }
                            }
                        }
                    }
                    .padding()
                    .background(StrideTheme.cardBackground)
                    .cornerRadius(16)
                    .padding(.horizontal)
                }
                .padding(.top, 12)
            }
            .navigationTitle("Trends")
            .background(StrideTheme.background)
        }
    }
}

// MARK: - 3. Devices Tab
struct DevicesView: View {
    @EnvironmentObject var manager: StrideGuardManager

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    DeviceManagementCard(
                        name: "Wrist Gateway",
                        role: "Receives foot data & delivers haptic pulses",
                        statusText: manager.ble.connectionStatusText,
                        isConnected: manager.ble.isWristConnected,
                        icon: "applewatch.watchface"
                    ) {
                        manager.ble.startScanning()
                    }

                    DeviceManagementCard(
                        name: "Foot Pod (V2)",
                        role: "100 Hz detector with on-sensor baseline engine",
                        statusText: manager.ble.footStatusLabel,
                        isConnected: manager.ble.isFootStreamingLive,
                        icon: "shoe.2.fill"
                    ) {
                        manager.ble.startScanning()
                    }

                    // Live IMU Orientation with separate "current angle:" and "previous angle:" displays
                    VStack(alignment: .leading, spacing: 12) {
                        Text("LIVE IMU ORIENTATION & ROLL AXIS").font(.caption.bold()).foregroundColor(.secondary)

                        HStack(spacing: 16) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(StrideTheme.primaryBlue.opacity(0.08))
                                    .frame(width: 72, height: 72)
                                Image(systemName: "shoe.fill")
                                    .font(.system(size: 32))
                                    .foregroundColor(abs(manager.currentLiveRollAngle) >= 22.0 ? StrideTheme.rollPurple : StrideTheme.primaryBlue)
                                    .rotationEffect(.degrees(0))
                                    .animation(.easeOut(duration: 0.12), value: manager.currentLiveRollAngle)
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("current angle:")
                                        .font(.caption.bold())
                                        .foregroundColor(.secondary)
                                    Text("N/A (USB only)")
                                        .font(.subheadline.monospaced().bold())
                                        .foregroundColor(abs(manager.currentLiveRollAngle) >= 22.0 ? StrideTheme.rollPurple : StrideTheme.primaryBlue)
                                }

                                HStack {
                                    Text("previous angle:")
                                        .font(.caption.bold())
                                        .foregroundColor(.secondary)
                                    Text(String(format: "%.1f°", manager.previousHeldRollAngle))
                                        .font(.subheadline.monospaced().bold())
                                        .foregroundColor(.primary)
                                }

                                Text("Active Roll Axis: \(manager.activeRollAxis)-Axis")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                        }

                        Picker("Roll Axis", selection: Binding(
                            get: { manager.activeRollAxis },
                            set: { newAxis in
                                manager.setManualRollAxis(newAxis)
                            }
                        )) {
                            Text("X-Axis").tag("X")
                            Text("Y-Axis").tag("Y")
                            Text("Z-Axis").tag("Z")
                        }
                        .pickerStyle(.segmented)
                        .disabled(true)
                        Text("Axis reported by Foot firmware. Change via Wrist USB serial.")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                    .padding()
                    .background(StrideTheme.cardBackground)
                    .cornerRadius(16)
                    .padding(.horizontal)

                    // Remote Detection Sensitivity Control
                    VStack(alignment: .leading, spacing: 10) {
                        Text("DETECTION SENSITIVITY").font(.caption.bold()).foregroundColor(.secondary)
                        Picker("Sensitivity", selection: Binding(
                            get: { manager.sensitivity },
                            set: { manager.sensitivity = $0 }
                        )) {
                            ForEach(DetectionSensitivity.allCases) { level in
                                Text(level.rawValue).tag(level)
                            }
                        }
                        .pickerStyle(.segmented)
                        .disabled(true)
                        Text("Fixed firmware thresholds: 3.0g impact; 180°/s and 15° roll. Remote sensitivity unavailable.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding()
                    .background(StrideTheme.cardBackground)
                    .cornerRadius(16)
                    .padding(.horizontal)

                    // Calibration & System Demo / Hardware Test Card
                    VStack(alignment: .leading, spacing: 12) {
                        Text("DIAGNOSTICS & DEMO TOOLS").font(.caption.bold()).foregroundColor(.secondary)
                        HStack {
                            Text("Bluetooth Radio")
                            Spacer()
                            Text(manager.ble.isBluetoothReady ? "Powered On" : "Off / Unauthorized")
                                .font(.subheadline.bold())
                                .foregroundColor(manager.ble.isBluetoothReady ? StrideTheme.successGreen : StrideTheme.alertRed)
                        }
                        Divider()
                        HStack {
                            Text("Calibration State")
                            Spacer()
                            Text(manager.isCalibrationLocked ? "Calibrated (Locked)" : "Calibrating (\(manager.baselineCollectedCount)/\(manager.baselineTargetCount))")
                                .font(.subheadline.bold())
                                .foregroundColor(manager.isCalibrationLocked ? StrideTheme.successGreen : StrideTheme.accentOrange)
                        }

                        HStack(spacing: 10) {
                            if manager.ble.isFootStreamingLive {
                                Button(action: { manager.triggerRemoteRecalibration() }) {
                                    Label("Recalibrate (USB only)", systemImage: "arrow.counterclockwise")
                                        .font(.caption.bold())
                                        .foregroundColor(StrideTheme.primaryBlue)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 10)
                                        .background(StrideTheme.primaryBlue.opacity(0.12))
                                        .cornerRadius(10)
                                }
                                .disabled(true)
                            }

                            Button(action: { manager.runSystemDemoSequence() }) {
                                Label(manager.isDemoRunning ? "Testing App..." : "App-only Demo", systemImage: "waveform.path.ecg")
                                    .font(.caption.bold())
                                    .foregroundColor(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(manager.isDemoRunning ? Color.gray : StrideTheme.accentOrange)
                                    .cornerRadius(10)
                            }
                            .disabled(manager.isDemoRunning || manager.sessionState != .idle)
                        }
                    }
                    .padding()
                    .background(StrideTheme.cardBackground)
                    .cornerRadius(16)
                    .padding(.horizontal)
                }
                .padding(.top, 12)
            }
            .navigationTitle("Devices")
            .background(StrideTheme.background)
        }
    }
}

// MARK: - 4. History Tab
struct HistoryView: View {
    @EnvironmentObject var manager: StrideGuardManager

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    if manager.sessions.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "tray")
                                .font(.largeTitle)
                                .foregroundColor(.secondary)
                            Text("No saved sessions yet.")
                                .font(.subheadline.bold())
                                .foregroundColor(.secondary)
                            Text("Completed sessions saved from Home persist here across app restarts.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 32)
                        }
                        .padding(.top, 60)
                    } else {
                        ForEach(manager.sessions) { session in
                            HistoryCardRow(session: session, speedUnit: manager.speedUnit) {
                                withAnimation {
                                    manager.deleteSession(id: session.id)
                                }
                            }
                        }
                    }
                }
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .navigationTitle("Session History")
            .background(StrideTheme.background)
        }
    }
}

struct HistoryCardRow: View {
    let session: StrideSession
    let speedUnit: SpeedUnit
    let onDelete: () -> Void

    var durationText: String {
        let m = session.durationSec / 60
        let s = session.durationSec % 60
        return String(format: "%02d:%02d", m, s)
    }

    var csvFileURL: URL? {
        SessionStorage.shared.writeTempCSV(
            content: session.exportCSV(speedUnit: speedUnit),
            filename: "StrideGuard_\(Int(session.date.timeIntervalSince1970)).csv"
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.date.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                    Label(session.activity.rawValue, systemImage: session.activity.icon)
                        .font(.subheadline.bold())
                        .foregroundColor(StrideTheme.primaryBlue)
                }
                Spacer()
                Text(durationText)
                    .font(.subheadline.monospaced().bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.gray.opacity(0.12))
                    .cornerRadius(6)

                if let url = csvFileURL {
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.caption.bold())
                            .foregroundColor(StrideTheme.primaryBlue)
                            .padding(6)
                    }
                }

                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(6)
                }
            }
            Divider()
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Distance").font(.caption2).foregroundColor(.secondary)
                    Text(speedUnit.formatDistance(fromMeters: session.distanceMeters)).font(.subheadline.bold())
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Speed").font(.caption2).foregroundColor(.secondary)
                    Text(speedUnit.formatSpeed(fromMph: session.avgSpeedMph)).font(.subheadline.bold())
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Impacts").font(.caption2).foregroundColor(.secondary)
                    Text("\(session.hardLandings)").font(.subheadline.bold()).foregroundColor(session.hardLandings > 0 ? StrideTheme.alertRed : .primary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Rolls").font(.caption2).foregroundColor(.secondary)
                    Text("\(session.suddenRolls)").font(.subheadline.bold()).foregroundColor(session.suddenRolls > 0 ? StrideTheme.rollPurple : .primary)
                }
                Spacer()
            }
        }
        .padding()
        .background(StrideTheme.cardBackground)
        .cornerRadius(16)
        .padding(.horizontal)
    }
}

// MARK: - 5. Profile Tab ("Me")
struct ProfileView: View {
    @EnvironmentObject var manager: StrideGuardManager

    var totalAllTimeSteps: Int {
        manager.sessions.reduce(0) { $0 + $1.steps }
    }

    var totalAllTimeDistanceMeters: Double {
        manager.sessions.reduce(0.0) { $0 + $1.distanceMeters }
    }

    var formattedHeight: String {
        let totalIn = Int(manager.userHeightInches)
        let ft = totalIn / 12
        let inches = totalIn % 12
        let cm = Int(round(manager.userHeightInches * 2.54))
        return "\(ft)'\(inches)\" (\(cm) cm)"
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 18) {
                    HStack(spacing: 16) {
                        Circle()
                            .fill(StrideTheme.primaryBlue.opacity(0.15))
                            .frame(width: 60, height: 60)
                            .overlay(Text("A").font(.title.bold()).foregroundColor(StrideTheme.primaryBlue))
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Ali AlQatari").font(.headline)
                            Text("\(manager.sessions.count) Sessions • \(totalAllTimeSteps) Steps • \(manager.speedUnit.formatDistance(fromMeters: totalAllTimeDistanceMeters))")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                    .padding()
                    .background(StrideTheme.cardBackground)
                    .cornerRadius(16)
                    .padding(.horizontal)

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("STRIDE CALIBRATION (HEIGHT)").font(.caption.bold()).foregroundColor(.secondary)
                            Spacer()
                            Text(formattedHeight).font(.subheadline.bold()).foregroundColor(StrideTheme.primaryBlue)
                        }
                        Slider(value: $manager.userHeightInches, in: 54...84, step: 1)
                            .tint(StrideTheme.primaryBlue)
                        Text("Used to scale your personal step length for speed and distance calculations.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding()
                    .background(StrideTheme.cardBackground)
                    .cornerRadius(16)
                    .padding(.horizontal)

                    VStack(alignment: .leading, spacing: 14) {
                        Text("UNITS & DISPLAY").font(.caption.bold()).foregroundColor(.secondary)
                        HStack {
                            Text("Speed & Distance Units")
                            Spacer()
                            Picker("Units", selection: $manager.speedUnitRaw) {
                                ForEach(SpeedUnit.allCases) { unit in
                                    Text(unit.rawValue).tag(unit.rawValue)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 140)
                        }
                    }
                    .padding()
                    .background(StrideTheme.cardBackground)
                    .cornerRadius(16)
                    .padding(.horizontal)

                    VStack(alignment: .leading, spacing: 14) {
                        Text("FEEDBACK PREFERENCES").font(.caption.bold()).foregroundColor(.secondary)
                        Text("Wrist haptics: controlled by firmware (2 / 3 pulses)").font(.subheadline)
                        Divider()
                        Toggle("App Voice & Taptics", isOn: $manager.appAudioAlertsEnabled).tint(StrideTheme.primaryBlue)
                    }
                    .padding()
                    .background(StrideTheme.cardBackground)
                    .cornerRadius(16)
                    .padding(.horizontal)
                }
                .padding(.top, 12)
            }
            .navigationTitle("Profile")
            .background(StrideTheme.background)
        }
    }
}

// MARK: - Reusable UI Components
struct DeviceStatusRow: View {
    let title: String
    let statusText: String
    let isConnected: Bool
    let icon: String

    var body: some View {
        HStack {
            Image(systemName: icon).foregroundColor(isConnected ? StrideTheme.primaryBlue : .secondary).frame(width: 24)
            Text(title).font(.body)
            Spacer()
            Text(statusText).font(.caption.bold()).foregroundColor(isConnected ? StrideTheme.successGreen : .secondary)
            Circle().fill(isConnected ? StrideTheme.successGreen : Color.gray.opacity(0.4)).frame(width: 8, height: 8)
        }
    }
}

struct DeviceManagementCard: View {
    let name: String
    let role: String
    let statusText: String
    let isConnected: Bool
    let icon: String
    let onReconnect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: icon).font(.title2).foregroundColor(StrideTheme.primaryBlue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.headline)
                    Text(role).font(.caption).foregroundColor(.secondary)
                }
                Spacer()
            }
            Divider()
            HStack {
                Circle().fill(isConnected ? StrideTheme.successGreen : Color.red).frame(width: 8, height: 8)
                Text(statusText).font(.subheadline).foregroundColor(.secondary)
                Spacer()
                Button(action: onReconnect) {
                    Text(isConnected ? "Refresh" : "Scan")
                        .font(.caption.bold())
                        .foregroundColor(StrideTheme.primaryBlue)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(StrideTheme.primaryBlue.opacity(0.12))
                        .cornerRadius(8)
                }
            }
        }
        .padding()
        .background(StrideTheme.cardBackground)
        .cornerRadius(16)
        .padding(.horizontal)
    }
}

struct MetricCard: View {
    let title: String
    let value: String
    let icon: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon).font(.caption.bold()).foregroundColor(tint)
            Text(value).font(.system(size: 19, weight: .bold, design: .rounded))
            Text(title).font(.system(size: 10, weight: .bold)).foregroundColor(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StrideTheme.cardBackground)
        .cornerRadius(14)
    }
}

struct SummaryStatRow: View {
    let label: String
    let value: String
    let icon: String

    var body: some View {
        HStack {
            Image(systemName: icon).foregroundColor(StrideTheme.primaryBlue).frame(width: 22)
            Text(label).font(.body)
            Spacer()
            Text(value).font(.body.weight(.semibold))
        }
    }
}

