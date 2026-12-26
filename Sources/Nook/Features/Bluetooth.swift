import AppKit
import Combine
import IOBluetooth
import CoreBluetooth

struct BluetoothDeviceInfo: Identifiable, Equatable {
    let id: String
    let name: String
    let icon: String
    let isConnected: Bool
    /// The last known level; it can be stale while the device is disconnected
    let battery: String?
}

/// Lists paired Bluetooth devices and connects or disconnects them.
/// IOBluetooth supplies the pairings and the connect and disconnect calls, the
/// system report says what is connected, and CoreBluetooth is only used for the
/// power and permission state. Fallback battery levels rely on undocumented
/// IOBluetoothDevice selectors, so they're checked before use.
final class BluetoothManager: NSObject, ObservableObject {
    enum Availability: Equatable {
        case loading
        case ready
        case poweredOff
        /// macOS hasn't asked yet; `requestAccess()` shows the prompt
        case notAsked
        case unauthorized
    }

    @Published private(set) var availability: Availability = .loading
    @Published private(set) var devices: [BluetoothDeviceInfo] = []
    @Published private(set) var busyDevices: Set<String> = []
    @Published private(set) var errorMessage: String?

    /// A connect or disconnect in progress. The device stays busy until the system
    /// report shows the result, or the call has finished and had time to show up.
    private struct Attempt {
        /// Tells this attempt from a later one for the same device
        let token = UUID()
        let name: String
        let wantsConnected: Bool
        /// The result of the IOBluetooth call, or nil while it is still running
        var status: IOReturn?
        var isOverdue = false
    }
    private var attempts: [String: Attempt] = [:] {
        didSet {
            let busy = Set(attempts.keys)
            if busyDevices != busy { busyDevices = busy }
        }
    }

    /// macOS queues connects, and a device that is off or out of range holds up
    /// the ones behind it. A queued connect can't be cancelled (`closeConnection()`
    /// claims to, but bluetoothd keeps trying), so only one runs at a time.
    var isConnecting: Bool { attempts.values.contains { $0.wantsConnected } }

    /// Refreshes regularly while the island is open: macOS doesn't always notify
    /// Nook when a device connects or disconnects.
    var isIslandShown = false { didSet { updateTimer() } }
    private var timer: Timer?
    /// Reports queued or running, so a slow one isn't superseded by the timer
    private var pendingReports = 0

    /// Created only once Bluetooth access is allowed or the user asks for it,
    /// since creating it is what shows the permission prompt
    private var central: CBCentralManager?
    private var connectNotification: IOBluetoothUserNotification?
    private var disconnectNotifications: [String: IOBluetoothUserNotification] = [:]
    private var isRefreshScheduled = false
    private var refreshGeneration = 0 {
        didSet { latestGeneration.set(refreshGeneration) }
    }
    /// `refreshGeneration` readable off the main thread, so a queued refresh
    /// that a newer one superseded can skip the slow report entirely.
    private let latestGeneration = LockedValue(0)
    private let reportQueue = DispatchQueue(label: "com.nook.bluetooth.report", qos: .userInitiated)
    private let connectionQueue = DispatchQueue(label: "com.nook.bluetooth.connection", qos: .userInitiated)

    private func updateTimer() {
        guard isIslandShown != (timer != nil) else { return }
        timer?.invalidate()
        timer = nil
        guard isIslandShown else {
            // An old error shouldn't still be there next time
            clearError()
            return
        }
        // Not `refresh()`: the work must not delay the island appearing
        scheduleRefresh()
        let timer = Timer(timeInterval: Constants.Bluetooth.refreshInterval, repeats: true) { [weak self] _ in
            guard let self = self, self.pendingReports == 0 else { return }
            self.refresh()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Refreshes on the next main-loop turn, collapsing bursts into one. Callbacks
    /// must use this rather than `refresh()`: registering for connect
    /// notifications calls back synchronously once per connected device, and
    /// refreshing inside that call re-enters `refresh()` and deadlocks the
    /// ObservableObject publisher.
    private func scheduleRefresh() {
        guard !isRefreshScheduled else { return }
        isRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.isRefreshScheduled = false
            self?.refresh()
        }
    }

    /// Refreshes now and once more shortly after: the system's report can lag
    /// behind the connection callbacks.
    private func refreshAfterConnectionChange() {
        scheduleRefresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + Constants.Bluetooth.refreshDelay) { [weak self] in
            self?.scheduleRefresh()
        }
    }

    private func refresh() {
        guard let central = central else {
            guard CBManager.authorization != .notDetermined else {
                setUnavailable(.notAsked)
                return
            }
            // The delegate's state callback triggers the first real refresh
            self.central = CBCentralManager(delegate: self, queue: .main)
            return
        }

        switch central.state {
        case .unauthorized:
            setUnavailable(.unauthorized)
        case .poweredOff:
            setUnavailable(.poweredOff)
        case .poweredOn:
            // Publishing re-renders the whole island, so skip it when nothing changed
            if availability != .ready { availability = .ready }
            watchConnections()
            refreshGeneration += 1
            let generation = refreshGeneration
            // Each IOBluetooth property read is a round trip to bluetoothd; doing
            // them on the main thread held up the island every time it opened
            pendingReports += 1
            reportQueue.async { [weak self, latestGeneration] in
                defer { DispatchQueue.main.async { self?.pendingReports -= 1 } }
                // Opening and closing the island quickly queues several refreshes;
                // only the newest one is worth a system_profiler run
                guard generation == latestGeneration.get() else { return }
                let paired = ((IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []).compactMap(Self.info)
                let report = SystemBluetoothReport.load()
                let devices = Self.merge(paired, with: report).sorted {
                    if $0.isConnected != $1.isConnected { return $0.isConnected }
                    return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                DispatchQueue.main.async {
                    // A newer refresh (or Bluetooth turning off) supersedes this one
                    guard let self = self, generation == self.refreshGeneration else { return }
                    if self.devices != devices { self.devices = devices }
                    self.settleAttempts()
                }
            }
        default:
            // .unknown / .resetting / .unsupported: keep what we have until it settles
            break
        }
    }

    // MARK: Actions

    /// Shows the Bluetooth permission prompt; the island must be closed first
    /// or it covers the prompt
    func requestAccess() {
        guard central == nil else { return }
        availability = .loading
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func toggleConnection(_ info: BluetoothDeviceInfo) {
        guard attempts[info.id] == nil, info.isConnected || !isConnecting,
              let device = IOBluetoothDevice(addressString: info.id) else { return }
        errorMessage = nil
        // Do what the button said, which follows the system's state
        attempts[info.id] = Attempt(name: info.name, wantsConnected: !info.isConnected)

        if info.isConnected {
            // Blocks until the connection is closed, so keep it off the main thread
            connectionQueue.async { [weak self] in
                let status = device.closeConnection()
                DispatchQueue.main.async { self?.callFinished(for: info.id, status: status) }
            }
        } else {
            // With a target the call returns at once and reports to connectionComplete(_:status:)
            let status = device.openConnection(self)
            giveUpIfUnanswered(info.id)
            if status != kIOReturnSuccess {
                callFinished(for: info.id, status: status)
            }
        }
    }

    private func clearError() {
        if errorMessage != nil { errorMessage = nil }
    }

    /// Bluetooth settings, for turning it on or pairing; permission lives on the Permissions page
    func openSettings() {
        if let url = URL(string: Constants.Bluetooth.settingsURL) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Connection Callbacks

    @objc func connectionComplete(_ device: IOBluetoothDevice, status: IOReturn) {
        guard let address = device.addressString else { return }
        callFinished(for: address, status: status)
    }

    /// Without this, a connect macOS never answers would block every later one
    private func giveUpIfUnanswered(_ id: String) {
        guard let token = attempts[id]?.token else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Constants.Bluetooth.connectTimeout) { [weak self] in
            guard let self = self, let attempt = self.attempts[id],
                  attempt.token == token, attempt.status == nil else { return }
            self.callFinished(for: id, status: kIOReturnTimeout)
        }
    }

    /// The call can return before the change happens: a speaker took over two
    /// seconds to disconnect. Only a connect that failed is known to be over.
    private func callFinished(for id: String, status: IOReturn) {
        guard let attempt = attempts[id] else { return scheduleRefresh() }
        attempts[id]?.status = status
        let hasFailed = attempt.wantsConnected && status != kIOReturnSuccess
        let grace = hasFailed ? Constants.Bluetooth.refreshDelay : Constants.Bluetooth.settleTimeout
        recheck(id, token: attempt.token, until: Date().addingTimeInterval(grace))
    }

    /// Refreshes until the attempt settles or `deadline` passes. macOS doesn't
    /// always notify Nook of a disconnect, so it has to look.
    private func recheck(_ id: String, token: UUID, until deadline: Date) {
        scheduleRefresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + Constants.Bluetooth.refreshDelay) { [weak self] in
            guard let self = self, self.attempts[id]?.token == token else { return }
            if Date() >= deadline {
                self.attempts[id]?.isOverdue = true
                self.scheduleRefresh()
            } else {
                self.recheck(id, token: token, until: deadline)
            }
        }
    }

    /// Ends the attempts whose result is known. The device list decides, not the
    /// call's status: IOBluetooth can fail for a device that is already connected,
    /// or report success without disconnecting it.
    private func settleAttempts() {
        for (id, attempt) in attempts {
            let isConnected = devices.first { $0.id == id }?.isConnected ?? false
            if isConnected == attempt.wantsConnected {
                attempts[id] = nil
            } else if attempt.isOverdue {
                attempts[id] = nil
                if !attempt.wantsConnected {
                    errorMessage = "Couldn't disconnect \(attempt.name)"
                } else if attempt.status != kIOReturnSuccess {
                    errorMessage = "Couldn't connect to \(attempt.name) — is it on and nearby?"
                }
            }
        }
    }

    private func watchConnections() {
        guard connectNotification == nil else { return }
        // Fires right away for devices that are already connected, too
        connectNotification = IOBluetoothDevice.register(
            forConnectNotifications: self,
            selector: #selector(deviceConnected(_:device:))
        )
    }

    @objc private func deviceConnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        if let address = device.addressString, disconnectNotifications[address] == nil {
            disconnectNotifications[address] = device.register(
                forDisconnectNotification: self,
                selector: #selector(deviceDisconnected(_:device:))
            )
        }
        refreshAfterConnectionChange()
    }

    @objc private func deviceDisconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        notification.unregister()
        if let address = device.addressString {
            disconnectNotifications[address] = nil
        }
        refreshAfterConnectionChange()
    }

    private func setUnavailable(_ state: Availability) {
        refreshGeneration += 1
        if availability != state { availability = state }
        if !devices.isEmpty { devices = [] }
        if !attempts.isEmpty { attempts = [:] }
        clearError()
    }

    // MARK: Device Details

    /// Keeps only devices macOS itself lists (IOBluetooth also returns stale
    /// pairing records, which showed up as duplicates) and prefers the system's
    /// name, connection state and battery levels, which include the AirPods case.
    /// IOBluetooth's own `isConnected()` can miss a connected device.
    private static func merge(_ paired: [BluetoothDeviceInfo], with report: [String: SystemBluetoothReport.Entry]) -> [BluetoothDeviceInfo] {
        var seen: Set<String> = []
        return paired.compactMap { device in
            let address = SystemBluetoothReport.normalize(device.id)
            guard seen.insert(address).inserted else { return nil }
            // An empty report means system_profiler failed; show everything rather than nothing
            guard !report.isEmpty else { return device }
            guard let entry = report[address] else { return nil }
            return BluetoothDeviceInfo(
                id: device.id,
                name: entry.name,
                icon: device.icon == genericIcon ? (entry.icon ?? genericIcon) : device.icon,
                isConnected: entry.isConnected,
                battery: entry.batteryText ?? device.battery
            )
        }
    }

    /// Nil for a record without an address, which can't be matched or connected.
    private static func info(for device: IOBluetoothDevice) -> BluetoothDeviceInfo? {
        guard let address = device.addressString else { return nil }
        return BluetoothDeviceInfo(
            id: address,
            name: device.name ?? address,
            icon: icon(for: device),
            isConnected: device.isConnected(),
            battery: batteryText(for: device)
        )
    }

    /// Reads an undocumented numeric property, or nil if this macOS lacks it.
    private static func number(_ key: String, of device: IOBluetoothDevice) -> Int? {
        guard device.responds(to: NSSelectorFromString(key)) else { return nil }
        return (device.value(forKey: key) as? NSNumber)?.intValue
    }

    private static func batteryText(for device: IOBluetoothDevice) -> String? {
        // 0 means "not reported", so only 1–100 counts as a reading
        func percent(_ key: String) -> Int? {
            guard let value = number(key, of: device), (1...100).contains(value) else { return nil }
            return value
        }

        let parts = [("L", "batteryPercentLeft"), ("R", "batteryPercentRight"), ("Case", "batteryPercentCase")]
            .compactMap { label, key in percent(key).map { "\(label) \($0)%" } }
        if !parts.isEmpty {
            return parts.joined(separator: " · ")
        }
        return (percent("batteryPercentSingle") ?? percent("batteryPercentCombined")).map { "\($0)%" }
    }

    private static let genericIcon = "dot.radiowaves.left.and.right"

    private static func icon(for device: IOBluetoothDevice) -> String {
        let name = (device.name ?? "").lowercased()
        if name.contains("airpods") { return "airpods" }
        if name.contains("ipad") { return "ipad" }
        if name.contains("iphone") { return "iphone" }
        if name.contains("watch") { return "applewatch" }
        if number("isLowEnergyKeyboard", of: device) == 1 || name.contains("keyboard") { return "keyboard" }
        if number("isLowEnergyPointer", of: device) == 1 || name.contains("mouse") { return "computermouse" }
        if name.contains("trackpad") { return "rectangle.and.hand.point.up.left" }

        // Bluetooth Class of Device major/minor values
        switch device.deviceClassMajor {
        case 0x01: return "laptopcomputer"
        case 0x02: return "iphone"
        case 0x04:
            return device.deviceClassMinor == 0x05 ? "hifispeaker" : "headphones"
        case 0x05:
            if device.deviceClassMinor & 0x10 != 0 { return "keyboard" }
            if device.deviceClassMinor & 0x20 != 0 { return "computermouse" }
            return "gamecontroller"
        default:
            return genericIcon
        }
    }
}

/// The Bluetooth section of `system_profiler`: the same device list and battery
/// levels System Settings shows. Takes well under a second, so it runs on each refresh.
private enum SystemBluetoothReport {
    struct Entry {
        let name: String
        let isConnected: Bool
        let icon: String?
        let batteryText: String?
    }

    /// Devices keyed by normalized address, or empty if the report couldn't be read.
    static func load() -> [String: Entry] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["SPBluetoothDataType", "-json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            NSLog("Nook: couldn't run system_profiler: \(error.localizedDescription)")
            return [:]
        }
        // A hung system_profiler must not hold up every later refresh
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
            if process.isRunning { process.terminate() }
        }
        // Read before waiting so a full pipe can't block the process
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sections = root["SPBluetoothDataType"] as? [[String: Any]] else { return [:] }

        var entries: [String: Entry] = [:]
        for section in sections {
            for (group, isConnected) in [("device_connected", true), ("device_not_connected", false)] {
                for item in section[group] as? [[String: Any]] ?? [] {
                    for (name, value) in item {
                        guard let info = value as? [String: Any],
                              let address = info["device_address"] as? String else { continue }
                        entries[normalize(address)] = Entry(
                            name: name,
                            isConnected: isConnected,
                            icon: icon(info["device_minorType"] as? String),
                            batteryText: batteryText(info)
                        )
                    }
                }
            }
        }
        return entries
    }

    /// IOBluetooth uses "b4-59-76-…", system_profiler "B4:59:76:…".
    static func normalize(_ address: String) -> String {
        address.uppercased().replacingOccurrences(of: "-", with: ":")
    }

    private static func icon(_ minorType: String?) -> String? {
        switch minorType {
        case "Mouse": return "computermouse"
        case "Keyboard": return "keyboard"
        case "Speaker": return "hifispeaker"
        case "Headphones", "Headset": return "headphones"
        default: return nil
        }
    }

    private static func batteryText(_ info: [String: Any]) -> String? {
        func percent(_ key: String) -> Int? {
            (info[key] as? String).flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "% "))) }
        }
        let parts = [("L", "device_batteryLevelLeft"), ("R", "device_batteryLevelRight"), ("Case", "device_batteryLevelCase")]
            .compactMap { label, key in percent(key).map { "\(label) \($0)%" } }
        if !parts.isEmpty {
            return parts.joined(separator: " · ")
        }
        return percent("device_batteryLevelMain").map { "\($0)%" }
    }
}

extension BluetoothManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        // Called from inside CoreBluetooth's own state update, so refresh after it returns
        scheduleRefresh()
    }
}
