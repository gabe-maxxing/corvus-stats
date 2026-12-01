//
//  Kit.swift
//  Tests
//
//  Created by Serhiy Mytrovtsiy on 04/07/2026.
//  Using Swift 6.0.
//  Running on macOS 26.5.
//
//  Copyright © 2026 Serhiy Mytrovtsiy. All rights reserved.
//

import XCTest
@testable import Kit

class StatsSnapshotExporterTests: XCTestCase {
    private let queue = DispatchQueue(label: "StatsSnapshotExporterTests")
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testInactiveByDefaultAndWithInvalidPaths() throws {
        let variable = "CORVUS_STATS_DIRECTORY"
        let previous = ProcessInfo.processInfo.environment[variable]
        defer {
            if let previous {
                setenv(variable, previous, 1)
            } else {
                unsetenv(variable)
            }
        }

        let exporter = StatsSnapshotExporter(queue: queue, logError: { XCTFail($0) })
        unsetenv(variable)
        exporter.submit(key: "CPU@LoadReader", sample: 1)
        setenv(variable, "", 1)
        exporter.submit(key: "CPU@LoadReader", sample: 1)
        setenv(variable, "relative", 1)
        exporter.submit(key: "CPU@LoadReader", sample: 1)
        queue.sync {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testWritesAllowlistedSnapshots() throws {
        let exporter = StatsSnapshotExporter(queue: queue, directory: { self.directory.path }, logError: { XCTFail($0) })
        let readers = [
            "CPU@LoadReader": "cpu",
            "GPU@InfoReader": "gpu",
            "RAM@UsageReader": "ram",
            "Disk@CapacityReader": "disk",
            "Network@UsageReader": "network"
        ]
        let start = Date().timeIntervalSince1970
        exporter.submit(key: "Battery@UsageReader", sample: 42)
        for key in readers.keys {
            exporter.submit(key: key, sample: ["value": 42, "totalUsage": 0.42, "ssid": "private name"])
        }
        queue.sync {}
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)),
            Set(readers.values.map { "\($0).json" })
        )
        for kind in readers.values {
            let data = try Data(contentsOf: directory.appendingPathComponent("\(kind).json"))
            let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(snapshot.keys), ["kind", "sampled_at", "sample"])
            XCTAssertEqual(snapshot["kind"] as? String, kind)
            let time = try XCTUnwrap(snapshot["sampled_at"] as? Double)
            XCTAssertGreaterThanOrEqual(time, start)
            XCTAssertLessThanOrEqual(time, Date().timeIntervalSince1970)
            let sample = try XCTUnwrap(snapshot["sample"] as? [String: Any])
            XCTAssertNil(sample["ssid"])
            XCTAssertNil(sample["value"])
            if kind == "cpu" { XCTAssertEqual(sample["totalUsage"] as? Double, 0.42) }
        }
    }

    func testRuntimeDisableSkipsQueuedAndFutureSamples() throws {
        var path: String? = directory.path
        let exporter = StatsSnapshotExporter(queue: queue, directory: { path }, logError: { XCTFail($0) })
        exporter.submit(key: "CPU@LoadReader", sample: 1)
        queue.sync {}

        let file = directory.appendingPathComponent("cpu.json")
        let first = try Data(contentsOf: file)
        queue.suspend()
        exporter.submit(key: "CPU@LoadReader", sample: 2)
        path = nil
        queue.resume()
        exporter.submit(key: "CPU@LoadReader", sample: 3)
        queue.sync {}
        XCTAssertEqual(try Data(contentsOf: file), first)
    }

    func testWriteFailureIsLoggedAndLaterWritesSucceed() throws {
        let missing = directory.appendingPathComponent("missing")
        var path = missing.path
        var errors: [String] = []
        let exporter = StatsSnapshotExporter(queue: queue, directory: { path }, logError: { errors.append($0) })
        exporter.submit(key: "CPU@LoadReader", sample: 1)
        queue.sync {}
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue(errors.first?.contains("cpu") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))

        path = directory.path
        exporter.submit(key: "CPU@LoadReader", sample: 2)
        queue.sync {}
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("cpu.json").path))
    }
}

class KitTests: XCTestCase {
    func testIsNewestVersion_release() throws {
        XCTAssertFalse(isNewestVersion(currentVersion: "v2.11.0", latestVersion: "v2.11.0"))
        XCTAssertTrue(isNewestVersion(currentVersion: "v2.11.0", latestVersion: "v2.11.1"))
        XCTAssertFalse(isNewestVersion(currentVersion: "v2.11.1", latestVersion: "v2.11.0"))
        XCTAssertTrue(isNewestVersion(currentVersion: "v2.11.0", latestVersion: "v2.12.0"))
        XCTAssertFalse(isNewestVersion(currentVersion: "v2.12.0", latestVersion: "v2.11.5"))
        XCTAssertTrue(isNewestVersion(currentVersion: "v2.11.0", latestVersion: "v3.0.0"))
        XCTAssertFalse(isNewestVersion(currentVersion: "v3.0.0", latestVersion: "v2.99.99"))
    }
    
    func testIsNewestVersion_beta() throws {
        XCTAssertFalse(isNewestVersion(currentVersion: "v2.11.0-beta1", latestVersion: "v2.11.0-beta1"))
        XCTAssertFalse(isNewestVersion(currentVersion: "v2.11.0-beta2", latestVersion: "v2.11.0-beta1"))
        XCTAssertTrue(isNewestVersion(currentVersion: "v2.11.0-beta1", latestVersion: "v2.11.0-beta2"))
        XCTAssertTrue(isNewestVersion(currentVersion: "v2.11.0-beta1", latestVersion: "v2.11.0"))
        XCTAssertFalse(isNewestVersion(currentVersion: "v2.11.0-beta1", latestVersion: "v2.10.9"))
        XCTAssertFalse(isNewestVersion(currentVersion: "v2.11.0", latestVersion: "v2.11.1-beta1"))
        XCTAssertTrue(isNewestVersion(currentVersion: "v2.11.0-beta1", latestVersion: "v2.11.1-beta1"))
    }
    
    func testIsNewestVersion_malformed() throws {
        XCTAssertFalse(isNewestVersion(currentVersion: "v3", latestVersion: "v3.0.0"))
        XCTAssertTrue(isNewestVersion(currentVersion: "v3", latestVersion: "v3.0.1"))
        XCTAssertFalse(isNewestVersion(currentVersion: "v3.0", latestVersion: "v3.0.0"))
        XCTAssertFalse(isNewestVersion(currentVersion: "", latestVersion: ""))
    }
    
    func testUnitsGetReadableSpeed_byte() throws {
        XCTAssertEqual(Units(bytes: 0).getReadableSpeed(base: .byte), "0 KB/s")
        XCTAssertEqual(Units(bytes: 999).getReadableSpeed(base: .byte), "0 KB/s")
        XCTAssertEqual(Units(bytes: 1_000).getReadableSpeed(base: .byte), "1 KB/s")
        XCTAssertEqual(Units(bytes: 500_000).getReadableSpeed(base: .byte), "500 KB/s")
        XCTAssertEqual(Units(bytes: 2_500_000).getReadableSpeed(base: .byte), "2.5 MB/s")
        XCTAssertEqual(Units(bytes: 150_000_000).getReadableSpeed(base: .byte), "150 MB/s")
        XCTAssertEqual(Units(bytes: 2_000_000_000).getReadableSpeed(base: .byte), "2.0 GB/s")
        XCTAssertEqual(Units(bytes: 2_000_000_000_000).getReadableSpeed(base: .byte), "2.0 TB/s")
        XCTAssertEqual(Units(bytes: -5).getReadableSpeed(base: .byte), "0 KB/s")
    }
    
    func testUnitsGetReadableSpeed_bit() throws {
        XCTAssertEqual(Units(bytes: 100).getReadableSpeed(base: .bit), "0 Kb/s")
        XCTAssertEqual(Units(bytes: 50_000).getReadableSpeed(base: .bit), "400 Kb/s")
        XCTAssertEqual(Units(bytes: 500_000).getReadableSpeed(base: .bit), "4.0 Mb/s")
        XCTAssertEqual(Units(bytes: 200_000_000).getReadableSpeed(base: .bit), "1.6 Gb/s")
        XCTAssertEqual(Units(bytes: 200_000_000_000).getReadableSpeed(base: .bit), "1.6 Tb/s")
    }
    
    func testUnitsGetReadableSpeed_fixedUnit() throws {
        XCTAssertEqual(Units(bytes: 500_000).getReadableSpeed(base: .byte, unit: "KB"), "500.00 KB/s")
        XCTAssertEqual(Units(bytes: 500_000).getReadableSpeed(base: .byte, unit: "MB"), "0.50 MB/s")
        XCTAssertEqual(Units(bytes: 500_000).getReadableSpeed(base: .bit, unit: "MB"), "4.00 Mb/s")
        XCTAssertEqual(Units(bytes: 1_250_000_000).getReadableSpeed(base: .byte, unit: "GB"), "1.25 GB/s")
        XCTAssertEqual(Units(bytes: 1_250_000_000_000).getReadableSpeed(base: .byte, unit: "TB"), "1.25 TB/s")
    }
    
    func testUnitsGetReadableSpeed_fixedUnitZero() throws {
        for unit in ["KB", "MB", "GB", "TB"] {
            for base in [DataSizeBase.byte, .bit] {
                XCTAssertEqual(Units(bytes: 0).getReadableSpeed(base: base, unit: unit, omitUnits: true), "0.00")
                XCTAssertEqual(Units(bytes: 1).getReadableSpeed(base: base, unit: unit, omitUnits: true), base == .bit && unit == "KB" ? "0.01" : "0.00")
            }
        }
    }
    
    func testUnitsGetReadableSpeed_fixedUnitPrecision() throws {
        XCTAssertEqual(Units(bytes: 4_900).getReadableSpeed(unit: "MB"), "0.00 MB/s")
        XCTAssertEqual(Units(bytes: 5_100).getReadableSpeed(unit: "MB"), "0.01 MB/s")
        XCTAssertEqual(Units(bytes: 10_000).getReadableSpeed(unit: "MB"), "0.01 MB/s")
        XCTAssertEqual(Units(bytes: 350_000).getReadableSpeed(unit: "MB"), "0.35 MB/s")
        XCTAssertEqual(Units(bytes: 1_260_000).getReadableSpeed(unit: "MB"), "1.26 MB/s")
        XCTAssertEqual(Units(bytes: 9_999_000).getReadableSpeed(unit: "MB"), "10.00 MB/s")
        XCTAssertEqual(Units(bytes: 12_340_000).getReadableSpeed(unit: "MB"), "12.34 MB/s")
        XCTAssertEqual(Units(bytes: 99_999_000).getReadableSpeed(unit: "MB"), "100.00 MB/s")
        XCTAssertEqual(Units(bytes: 123_450_000).getReadableSpeed(unit: "MB"), "123.45 MB/s")
        XCTAssertEqual(Units(bytes: 1_000_000_000).getReadableSpeed(unit: "KB"), "1000000.00 KB/s")
    }
}
