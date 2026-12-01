//
//  reader.swift
//  Kit
//
//  Created by Serhiy Mytrovtsiy on 10/04/2020.
//  Using Swift 5.0.
//  Running on macOS 10.15.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa

public func corvusStatsHeadless() -> Bool {
    ProcessInfo.processInfo.environment["CORVUS_STATS_DIRECTORY"]?.hasPrefix("/") == true
}

public func corvusStatsNotificationsMuted() -> Bool {
    corvusStatsHeadless() || ProcessInfo.processInfo.environment["NOTIFY"] == "off" ||
        FileManager.default.fileExists(atPath: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".corvus/notify.off").path)
}

final class StatsSnapshotExporter {
    static let shared = StatsSnapshotExporter()

    private static let kinds = [
        "CPU@LoadReader": "cpu",
        "GPU@InfoReader": "gpu",
        "RAM@UsageReader": "ram",
        "Disk@CapacityReader": "disk",
        "Network@UsageReader": "network"
    ]

    static func accepts(_ key: String) -> Bool { kinds[key] != nil }

    private static func projected(_ input: [String: Any], kind: String) -> [String: Any] {
        func numbers(_ row: [String: Any], _ keys: [String]) -> [String: Any] {
            row.filter { keys.contains($0.key) && $0.value is NSNumber }
        }
        switch kind {
        case "cpu": return numbers(input, ["totalUsage"])
        case "ram": return numbers(input, ["total", "free"])
        case "disk":
            let disks = input["array"] as? [[String: Any]] ?? []
            return ["array": disks.filter { $0["root"] as? Bool == true }.map { numbers($0, ["root", "size", "free"]) }]
        case "gpu":
            let devices = input["list"] as? [[String: Any]] ?? []
            return ["list": devices.map { numbers($0, ["state", "utilization"]) }]
        case "network":
            return ["bandwidth": numbers(input["bandwidth"] as? [String: Any] ?? [:], ["download", "upload"])]
        default: return [:]
        }
    }

    private let queue: DispatchQueue
    private let directory: () -> String?
    private let logError: (String) -> Void
    private let slots = DispatchSemaphore(value: 5)

    init(
        queue: DispatchQueue = DispatchQueue(label: "eu.exelban.statsSnapshotExporter", qos: .background),
        directory: @escaping () -> String? = {
            ProcessInfo.processInfo.environment["CORVUS_STATS_DIRECTORY"]
        },
        logError: @escaping (String) -> Void = { error($0) }
    ) {
        self.queue = queue
        self.directory = directory
        self.logError = logError
    }

    func submit<Sample: Encodable>(key: String, sample: Sample) {
        guard let kind = Self.kinds[key], let path = self.directory(), path.hasPrefix("/") else { return }
        // Bound queued work so a slow destination cannot build up a backlog.
        guard self.slots.wait(timeout: .now()) == .success else { return }
        let sampledAt = Date().timeIntervalSince1970
        // Some readers reuse mutable sample objects, so capture the JSON before returning.
        let encoded = Result { try JSONEncoder().encode(sample) }

        self.queue.async {
            defer { self.slots.signal() }
            guard self.directory() == path else { return }
            let destination = URL(fileURLWithPath: path, isDirectory: true)
                .appendingPathComponent("\(kind).json")
            do {
                let folder = destination.deletingLastPathComponent()
                let attributes = try FileManager.default.attributesOfItem(atPath: folder.path)
                guard attributes[.type] as? FileAttributeType == .typeDirectory,
                      (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                      let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue,
                      mode & 0o077 == 0 else {
                    throw CocoaError(.fileWriteNoPermission)
                }
                let object = try JSONSerialization.jsonObject(with: encoded.get(), options: [.fragmentsAllowed])
                let payload = Self.projected(object as? [String: Any] ?? [:], kind: kind)
                let data = try JSONSerialization.data(withJSONObject: ["kind": kind, "sampled_at": sampledAt, "sample": payload])
                try data.write(to: destination, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            } catch {
                self.logError("Stats snapshot export failed for \(kind): \(error.localizedDescription)")
            }
        }
    }
}

public protocol Reader_p {
    var popup: Bool { get }
    var preview: Bool { get }
    var sleep: Bool { get }
    
    func setup()
    func read()
    func terminate()
    
    func start()
    func pause()
    func stop()
    
    func lock()
    func unlock()
    
    func initStoreValues(title: String)
    func setInterval(_ value: Int)
    func sleepMode(state: Bool)
}

public protocol ReaderInternal_p {
    associatedtype T
    
    var value: T? { get }
    func read()
}

open class Reader<T: Codable>: NSObject, ReaderInternal_p {
    public var log: NextLog {
        NextLog.shared.copy(category: "\(String(describing: self))")
    }
    private let valueQueue = DispatchQueue(label: "eu.exelban.readerActiveQueue")
    private var _value: T?
    public var value: T? {
        get { self.valueQueue.sync { self._value } }
        set { self.valueQueue.sync { self._value = newValue } }
    }
    public var name: String {
        String(NSStringFromClass(type(of: self)).split(separator: ".").last ?? "unknown")
    }
    
    public var interval: Double? = nil
    public var defaultInterval: Int = 1
    public var popup: Bool = false
    public var preview: Bool = false
    public var sleep: Bool = false
    
    public var alignToSecondBoundary: Bool = false
    public var alignOffset: TimeInterval = 0
    
    public var callbackHandler: (T?) -> Void
    
    private let module: ModuleType
    private var history: Bool
    private var repeatTask: Repeater?
    private var locked: Bool = true
    private var initlizalized: Bool = false
    
    private let activeQueue = DispatchQueue(label: "eu.exelban.readerActiveQueue")
    private var _active: Bool = false
    public var active: Bool {
        get { self.activeQueue.sync { self._active } }
        set { self.activeQueue.sync { self._active = newValue } }
    }
    
    private var lastDBWrite: Date? = nil
    private let historyQueue = DispatchQueue(label: "eu.exelban.readerHistoryQueue")
    private var lastHistoryRead: (uptime: TimeInterval, date: Date)? = nil
    
    private var alignGeneration: UInt = 0
    private let alignQueue = DispatchQueue(label: "eu.exelban.readerAlignQueue")
    
    public init(_ module: ModuleType, popup: Bool = false, preview: Bool = false, history: Bool = false, callback: @escaping (T?) -> Void = {_ in }) {
        self.popup = popup
        self.preview = preview
        self.module = module
        self.history = history
        self.callbackHandler = callback
        
        super.init()
        DB.shared.setup(T.self, "\(module.stringValue)@\(self.name)")
        if let lastValue = DB.shared.findOne(T.self, key: "\(module.stringValue)@\(self.name)") {
            self.value = lastValue
            callback(lastValue)
        }
        self.setup()
        
        debug("Successfully initialize reader", log: self.log)
    }
    
    deinit {
        DB.shared.insert(key: "\(self.module.stringValue)@\(self.name)", value: self.value)
    }
    
    public func initStoreValues(title: String) {
        guard self.interval == nil else { return }
        let updateInterval = Store.shared.int(key: "\(title)_updateInterval", defaultValue: self.defaultInterval)
        self.interval = Double(updateInterval)
    }
    
    public func callback(_ value: T?) {
        let moduleKey = "\(self.module.stringValue)@\(self.name)"
        self.value = value
        if let value {
            self.recordHistory(value)
            self.callbackHandler(value)
            SystemStats.shared.send(key: moduleKey, value: value)
            if let ts = self.lastDBWrite, let interval = self.interval, Date().timeIntervalSince(ts) > interval * 10 {
                DB.shared.insert(key: moduleKey, value: value)
                self.lastDBWrite = Date()
            } else if self.lastDBWrite == nil {
                DB.shared.insert(key: moduleKey, value: value)
                self.lastDBWrite = Date()
            }
            StatsSnapshotExporter.shared.submit(key: moduleKey, sample: value)
        }
    }
    
    open func read() {}
    open func setup() {}
    open func terminate() {}
    
    private func recordHistory(_ value: T) {
        guard self.history, self.active else { return }
        
        self.historyQueue.sync {
            guard self.active else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let date = Date()
            let interval = self.interval ?? Double(self.defaultInterval)
            let previous = self.lastHistoryRead
            self.lastHistoryRead = (now, date)
            guard let previous else { return }
            
            let elapsed = now - previous.uptime
            guard elapsed > 0, elapsed <= interval * 3 else { return }
            guard abs(date.timeIntervalSince(previous.date) - elapsed) < max(interval, 1) else { return }
            
            DB.shared.recordHistory(key: "\(self.module.stringValue)@\(self.name)", value: value, at: date, duration: elapsed)
        }
    }
    
    open func start() {
        if (self.popup || self.preview || self.sleep) && self.locked {
            DispatchQueue.global(qos: .background).async {
                self.read()
            }
            return
        }
        
        self.active = true
        self.alignQueue.sync {
            if self.alignToSecondBoundary {
                if self.repeatTask == nil {
                    self.startAlignedRepeater()
                } else {
                    self.repeatTask?.start()
                }
            } else if !self.initlizalized {
                self.startNormalRepeater()
                DispatchQueue.global(qos: .background).async { self.read() }
                self.repeatTask?.start()
                self.initlizalized = true
            } else {
                self.repeatTask?.start()
            }
        }
    }
    
    open func pause() {
        self.alignQueue.sync {
            self.alignGeneration &+= 1
            self.repeatTask?.pause()
        }
        self.active = false
        self.historyQueue.sync { self.lastHistoryRead = nil }
    }
    
    open func stop() {
        self.alignQueue.sync {
            self.alignGeneration &+= 1
            self.repeatTask?.pause()
            self.repeatTask = nil
            self.initlizalized = false
        }
        self.active = false
        self.historyQueue.sync { self.lastHistoryRead = nil }
    }
    
    public func setInterval(_ value: Int) {
        debug("Set update interval: \(value) sec", log: self.log)
        self.interval = Double(value)
        
        self.alignQueue.sync {
            if self.alignToSecondBoundary {
                self.alignGeneration &+= 1
                self.repeatTask?.pause()
                self.repeatTask = nil
                if self.active {
                    self.startAlignedRepeater()
                }
            } else {
                self.repeatTask?.reset(seconds: value, restart: self.active)
            }
        }
    }
    
    public func save(_ value: T) {
        DB.shared.insert(key: "\(self.module.stringValue)@\(self.name)", value: value, force: true)
    }
    
    private func delayToNextSecondBoundary() -> TimeInterval {
        let now = Date().addingTimeInterval(self.alignOffset)
        let fractional = now.timeIntervalSince1970.truncatingRemainder(dividingBy: 1.0)
        let baseDelay = (fractional == 0) ? 0.0 : (1.0 - fractional)
        let safety: TimeInterval = 0.005 // 5ms past the boundary
        return baseDelay + safety
    }
    
    private func startNormalRepeater() {
        guard let interval = self.interval, self.repeatTask == nil else { return }
        
        if !self.popup && !self.preview {
            debug("Set up update interval: \(Int(interval)) sec", log: self.log)
        }
        
        self.repeatTask = Repeater(seconds: Int(interval)) { [weak self] in
            self?.read()
        }
    }
    
    private func startAlignedRepeater() {
        guard let interval = self.interval, self.repeatTask == nil else { return }
        
        if !self.popup && !self.preview {
            debug("Set up update interval: \(Int(interval)) sec (aligned)", log: self.log)
        }
        
        self.alignGeneration &+= 1
        let generation = self.alignGeneration
        self.alignQueue.asyncAfter(deadline: .now() + self.delayToNextSecondBoundary()) { [weak self] in
            guard let self, self.alignGeneration == generation, self.repeatTask == nil else { return }
            
            DispatchQueue.global(qos: .background).async { self.read() }
            self.repeatTask = Repeater(seconds: Int(interval)) { [weak self] in
                self?.read()
            }
            self.repeatTask?.start()
        }
    }
    
    public func sleepMode(state: Bool) {
        guard state != self.sleep else { return }
        
        debug("Sleep mode: \(state ? "on" : "off")", log: self.log)
        self.sleep = state
        
        if state {
            if self.locked {
                self.pause()
            }
        } else {
            self.start()
        }
    }
}

extension Reader: Reader_p {
    public func lock() {
        self.locked = true
    }
    
    public func unlock() {
        self.locked = false
    }
}
