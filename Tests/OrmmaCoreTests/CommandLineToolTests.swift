import Foundation
import OrmmaCore
import XCTest

/// The `ormma` command-line tool and the lock that keeps it and the app from writing to one index together.
final class CommandLineToolTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OrmmaCLITests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private var databasePath: String { tempDir.appendingPathComponent("index.sqlite").path }

    // MARK: the lock

    func testSecondWriterIsRefusedWhileFirstHoldsTheLock() throws {
        guard case .acquired(let appLock) = IndexWriteLock.acquire(databasePath: databasePath, owner: .app) else {
            return XCTFail("first writer should get the lock")
        }
        switch IndexWriteLock.acquire(databasePath: databasePath, owner: .cli) {
        case .busy(let holder):
            XCTAssertTrue(holder.contains("Ormma app"), "message should say who holds the index: \(holder)")
            XCTAssertTrue(holder.contains("pid \(getpid())"))
        default:
            XCTFail("second writer must be refused")
        }
        appLock.release()
        guard case .acquired(let cliLock) = IndexWriteLock.acquire(databasePath: databasePath, owner: .cli) else {
            return XCTFail("the lock should be free after release")
        }
        cliLock.release()
    }

    func testLockIsFreedWhenHolderIsDropped() {
        do {
            guard case .acquired = IndexWriteLock.acquire(databasePath: databasePath, owner: .cli) else {
                return XCTFail("should acquire")
            }
        }
        guard case .acquired = IndexWriteLock.acquire(databasePath: databasePath, owner: .cli) else {
            return XCTFail("a dropped lock must not stay held")
        }
    }

    // MARK: the tool

    /// `ormma` is built next to the test bundle. Skip when it was not built.
    private func ormmaBinary() throws -> URL {
        let dir = Bundle(for: CommandLineToolTests.self).bundleURL.deletingLastPathComponent()
        let url = dir.appendingPathComponent("ormma")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw XCTSkip("ormma was not built next to the tests")
        }
        return url
    }

    private func run(_ arguments: [String]) throws -> (status: Int32, out: String, err: String) {
        let process = Process()
        process.executableURL = try ormmaBinary()
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["ORMMA_DB_PATH"] = nil
        process.environment = environment
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: outData, as: UTF8.self), String(decoding: errData, as: UTF8.self))
    }

    func testAddIsRefusedWhileTheAppOwnsTheIndexAndNothingIsWritten() throws {
        _ = try ormmaBinary()
        let folder = tempDir.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "The kiln was serviced on 4 March.".write(to: folder.appendingPathComponent("kiln.md"), atomically: true, encoding: .utf8)

        guard case .acquired(let appLock) = IndexWriteLock.acquire(databasePath: databasePath, owner: .app) else {
            return XCTFail("test setup: could not take the lock")
        }
        defer { appLock.release() }

        let result = try run(["add", folder.path, "--share", "--db", databasePath])
        XCTAssertEqual(result.status, 3, "exit code 3 means the index is in use")
        XCTAssertTrue(result.err.contains("Ormma app"), result.err)
        XCTAssertTrue(result.err.contains("Nothing was changed"), result.err)
        XCTAssertFalse(FileManager.default.fileExists(atPath: databasePath), "a refused write must not create the index")
    }

    func testListAndShareBehaveWhileTheAppOwnsTheIndex() async throws {
        _ = try ormmaBinary()
        let folder = tempDir.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            let db = try OrmmaDatabase(path: databasePath)
            _ = try await db.addFolder(path: folder.path)
        }
        guard case .acquired(let appLock) = IndexWriteLock.acquire(databasePath: databasePath, owner: .app) else {
            return XCTFail("test setup: could not take the lock")
        }
        defer { appLock.release() }

        let listing = try run(["list", "--json", "--db", databasePath])
        XCTAssertEqual(listing.status, 0, listing.err)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(listing.out.utf8)) as? [String: Any])
        XCTAssertEqual((object["folders"] as? [[String: Any]])?.count, 1)

        let share = try run(["share", folder.path, "on", "--db", databasePath])
        XCTAssertEqual(share.status, 3, "changing sharing is a write")

        let reader = try OrmmaDatabase(path: databasePath, readOnly: true)
        let shared = try await reader.sharedFolderIds()
        XCTAssertTrue(shared.isEmpty, "the refused share command must not have changed the index")
    }

    /// Core ML can print diagnostics to stdout. `--json` output must still be one clean JSON document.
    func testSearchJSONIsNotPollutedByLibraryOutput() async throws {
        _ = try ormmaBinary()
        let folder = tempDir.appendingPathComponent("kilns", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "The pottery kiln elements were replaced on 4 March 2024.".write(
            to: folder.appendingPathComponent("kiln.md"), atomically: true, encoding: .utf8
        )
        do {
            let db = try OrmmaDatabase(path: databasePath)
            _ = try await LibraryIndexer(database: db).addAndIndexFolder(at: folder)
        }
        let result = try run(["search", "kiln elements replaced", "--json", "--db", databasePath])
        XCTAssertEqual(result.status, 0, result.err)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.out.utf8)) as? [String: Any], result.out)
        XCTAssertEqual(object["count"] as? Int, 1)
    }

    func testMCPConfigPrintsValidJSONWithRealPaths() throws {
        let binary = try ormmaBinary()
        let sibling = binary.deletingLastPathComponent().appendingPathComponent("ormma-mcp").path
        guard FileManager.default.isExecutableFile(atPath: sibling) else { throw XCTSkip("ormma-mcp was not built") }
        let result = try run(["mcp-config", "cursor", "--db", databasePath])
        XCTAssertEqual(result.status, 0, result.err)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.out.utf8)) as? [String: Any])
        let server = try XCTUnwrap(((object["mcpServers"] as? [String: Any])?["ormma"]) as? [String: Any])
        XCTAssertEqual((server["command"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent }, "ormma-mcp")
        XCTAssertEqual(server["args"] as? [String], ["--db", databasePath])
        XCTAssertTrue(result.err.contains("no index yet") || result.err.contains("No folder is shared"), "should warn that nothing is shared yet")

        let code = try run(["mcp-config", "claude-code", "--db", databasePath])
        XCTAssertTrue(code.out.hasPrefix("claude mcp add"), code.out)
    }

    func testUsageErrorsUseExitCodeTwo() throws {
        XCTAssertEqual(try run([]).status, 2)
        XCTAssertEqual(try run(["frobnicate"]).status, 2)
        XCTAssertEqual(try run(["share", "x"]).status, 2)
        XCTAssertEqual(try run(["search"]).status, 2)
        XCTAssertEqual(try run(["add", "--nope"]).status, 2)
    }

    func testSearchWithoutAnIndexSaysSoAndExitsWithError() throws {
        let result = try run(["search", "anything", "--db", databasePath])
        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.err.contains("ormma add"), result.err)
    }
}
