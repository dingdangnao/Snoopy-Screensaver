import Darwin
import Foundation
import XCTest
@testable import SnoopyTVCore

final class SharedDisplayCoordinatorTests: XCTestCase {
    private func temporary(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }

    func testSingleLeaderAndJoiningFollowerWaitsForRestart() throws {
        try temporary { directory in
            let leader = try SharedDisplayCoordinator(directory: directory, group: "screensaver")
            defer { leader.stop() }
            XCTAssertTrue(leader.isLeader)
            XCTAssertEqual(try leader.poll()?.restartRequested, true)
            XCTAssertNil(try leader.poll())
            try leader.publish(Data("old scene".utf8))

            let follower = try SharedDisplayCoordinator(directory: directory, group: "screensaver")
            defer { follower.stop() }
            XCTAssertFalse(follower.isLeader)
            XCTAssertNil(try follower.poll(), "Joining must not replay the old session")
            XCTAssertEqual(try leader.poll()?.restartRequested, true)
            XCTAssertNil(try follower.poll(), "Wait for the leader to publish the fresh session")

            let payload = Data("same scene".utf8)
            let revision = try leader.publish(payload)
            let update = try XCTUnwrap(follower.poll())
            XCTAssertEqual(update.payload, payload)
            XCTAssertEqual(update.revision, revision)
            XCTAssertFalse(update.restartRequested)
            XCTAssertFalse(update.isLeader)
            XCTAssertNil(try leader.poll(), "The leader must not replay its own snapshot")
            XCTAssertNil(try follower.poll(), "An unchanged revision must not be replayed")
            XCTAssertThrowsError(try follower.publish(payload))
        }
    }

    func testFollowerTakesLeadershipAfterLeaderStops() throws {
        try temporary { directory in
            let leader = try SharedDisplayCoordinator(directory: directory, group: "screensaver")
            let follower = try SharedDisplayCoordinator(directory: directory, group: "screensaver")
            defer { follower.stop() }
            _ = try leader.poll()
            try leader.publish(Data("before stop".utf8))
            XCTAssertNotNil(try follower.poll())
            leader.stop()
            leader.stop()
            XCTAssertFalse(leader.isLeader)
            XCTAssertNil(try leader.poll())
            XCTAssertThrowsError(try leader.publish(Data()))

            let takeover = try XCTUnwrap(follower.poll())
            XCTAssertTrue(follower.isLeader)
            XCTAssertTrue(takeover.isLeader)
            XCTAssertTrue(takeover.restartRequested)
            XCTAssertNil(takeover.payload)
            XCTAssertNil(try follower.poll())
            try follower.publish(Data("after stop".utf8))
        }
    }

    func testRestartRequestsAreCoalescedAndAllFollowersReceiveOneRevision() throws {
        try temporary { directory in
            let leader = try SharedDisplayCoordinator(directory: directory, group: "wallpaper")
            let first = try SharedDisplayCoordinator(directory: directory, group: "wallpaper")
            let second = try SharedDisplayCoordinator(directory: directory, group: "wallpaper")
            defer { leader.stop(); first.stop(); second.stop() }
            try first.requestRestart()
            try second.requestRestart()
            XCTAssertEqual(try leader.poll()?.restartRequested, true)
            XCTAssertNil(try leader.poll())
            let revision = try leader.publish(Data("together".utf8))
            XCTAssertEqual(try first.poll()?.revision, revision)
            XCTAssertEqual(try second.poll()?.revision, revision)

            try first.requestRestart()
            XCTAssertNil(try first.poll())
            XCTAssertEqual(try leader.poll()?.restartRequested, true)
            let nextRevision = try leader.publish(Data("next scene".utf8))
            XCTAssertNotEqual(revision, nextRevision)
            XCTAssertEqual(try first.poll()?.revision, nextRevision)
            XCTAssertEqual(try second.poll()?.revision, nextRevision)
        }
    }

    func testFollowerCanRenewARestartItMissed() throws {
        try temporary { directory in
            let leader = try SharedDisplayCoordinator(directory: directory, group: "wallpaper")
            let follower = try SharedDisplayCoordinator(directory: directory, group: "wallpaper")
            defer { leader.stop(); follower.stop() }
            XCTAssertTrue(follower.hasPendingRestartRequest(), "Joining asks for a restart")
            XCTAssertEqual(try leader.poll()?.restartRequested, true)
            XCTAssertFalse(follower.hasPendingRestartRequest(), "The leader consumed it")

            // The leader publishes twice before the follower looks; the
            // follower only sees a continuation of a session it never began.
            try leader.publish(Data("fresh session".utf8))
            let latest = try leader.publish(Data("continuation".utf8))
            XCTAssertEqual(try follower.poll()?.revision, latest)

            try follower.requestRestart()
            XCTAssertTrue(follower.hasPendingRestartRequest())
            XCTAssertNil(try follower.poll(), "Wait for the renewed restart")
            XCTAssertEqual(try leader.poll()?.restartRequested, true)
            XCTAssertFalse(follower.hasPendingRestartRequest())
            let restarted = try leader.publish(Data("fresh again".utf8))
            XCTAssertEqual(try follower.poll()?.revision, restarted)
        }
    }

    func testGroupsAreIndependentAndRuntimeFilesArePrivate() throws {
        try temporary { directory in
            let wallpaper = try SharedDisplayCoordinator(directory: directory, group: "wallpaper")
            let saver = try SharedDisplayCoordinator(directory: directory, group: "screensaver")
            defer { wallpaper.stop(); saver.stop() }
            XCTAssertTrue(wallpaper.isLeader)
            XCTAssertTrue(saver.isLeader)
            _ = try wallpaper.poll()
            _ = try saver.poll()
            try wallpaper.publish(Data("desktop".utf8))
            try saver.publish(Data("saver".utf8))
            try saver.requestRestart()
            let paths = try XCTUnwrap(FileManager.default.enumerator(at: directory,
                includingPropertiesForKeys: [.isDirectoryKey]))
            for case let url as URL in paths {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                let expected = attributes[.type] as? FileAttributeType == .typeDirectory ? 0o700 : 0o600
                XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, expected, url.lastPathComponent)
            }
            XCTAssertThrowsError(try SharedDisplayCoordinator(directory: directory, group: "../escape"))
        }
    }

    func testSeparateProcessReceivesUpdatesAndTakesOverAfterLeaderIsKilled() throws {
        try temporary { directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/SnoopyTVCore/SharedDisplayCoordinator.swift")
            let workerSource = directory.appendingPathComponent("Worker.swift")
            let executable = directory.appendingPathComponent("worker")
            let ready = directory.appendingPathComponent("ready")
            let runtime = directory.appendingPathComponent("runtime")
            try """
            import Foundation
            @main enum Worker {
                static func main() throws {
                    let coordinator = try SharedDisplayCoordinator(
                        directory: URL(fileURLWithPath: CommandLine.arguments[1]), group: "cross-process")
                    while true {
                        if let update = try coordinator.poll(), update.restartRequested {
                            try coordinator.publish(Data("worker scene".utf8))
                            try Data().write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
                        }
                        Thread.sleep(forTimeInterval: 0.01)
                    }
                }
            }
            """.write(to: workerSource, atomically: true, encoding: .utf8)
            let compiler = Process()
            compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            compiler.arguments = ["swiftc", source.path, workerSource.path, "-o", executable.path]
            let errors = Pipe()
            compiler.standardError = errors
            try compiler.run()
            compiler.waitUntilExit()
            XCTAssertEqual(compiler.terminationStatus, 0,
                           String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            guard compiler.terminationStatus == 0 else { return }

            let worker = Process()
            worker.executableURL = executable
            worker.arguments = [runtime.path, ready.path]
            try worker.run()
            defer {
                if worker.isRunning { kill(worker.processIdentifier, SIGKILL) }
                worker.waitUntilExit()
            }
            let readyDeadline = Date().addingTimeInterval(10)
            while !FileManager.default.fileExists(atPath: ready.path),
                  worker.isRunning, Date() < readyDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path))
            let follower = try SharedDisplayCoordinator(directory: runtime, group: "cross-process")
            defer { follower.stop() }
            XCTAssertFalse(follower.isLeader, "A lock held by another process must prevent election")
            var received: SharedDisplayCoordinator.Update?
            let deadline = Date().addingTimeInterval(5)
            while received == nil, worker.isRunning, Date() < deadline {
                received = try follower.poll()
                Thread.sleep(forTimeInterval: 0.01)
            }
            let update = try XCTUnwrap(received)
            XCTAssertEqual(update.payload, Data("worker scene".utf8))
            XCTAssertFalse(update.isLeader)
            XCTAssertNil(try follower.poll())

            // SIGKILL bypasses stop() and deinit, proving the OS releases flock.
            XCTAssertEqual(kill(worker.processIdentifier, SIGKILL), 0)
            worker.waitUntilExit()
            XCTAssertEqual(worker.terminationReason, .uncaughtSignal)
            let takeover = try XCTUnwrap(follower.poll())
            XCTAssertTrue(takeover.isLeader)
            XCTAssertTrue(takeover.restartRequested)
            XCTAssertNil(takeover.payload)
            XCTAssertNil(try follower.poll())
            try follower.publish(Data("new leader scene".utf8))
        }
    }
}
