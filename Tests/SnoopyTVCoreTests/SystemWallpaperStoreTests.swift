import Foundation
import XCTest
@testable import SnoopyTVCore

final class SystemWallpaperStoreTests: XCTestCase {
    private func slot(_ provider: String, _ seconds: TimeInterval) -> [String: Any] {
        ["LastSet": Date(timeIntervalSince1970: seconds), "LastUse": Date(timeIntervalSince1970: seconds),
         "Content": ["Choices": [["Provider": provider]]]]
    }
    private func providers(_ slots: [[String: Any]]) -> [String] {
        slots.flatMap(SystemWallpaperStore.providers)
    }

    func testNewestSectionForAConnectedDisplayWins() {
        let store: [String: Any] = [
            "AllSpacesAndDisplays": ["Type": "individual", "Desktop": slot("snoopy", 10), "Idle": slot("other", 10)],
            // A display that is gone still has its entry.
            "Displays": ["gone-display": ["Type": "individual", "Desktop": slot("stale", 99), "Idle": slot("stale", 99)]],
            "Spaces": ["SPACE": [
                "Default": ["Type": "individual", "Desktop": slot("image", 5), "Idle": slot("image", 5)],
                "Displays": ["main-display": ["Type": "individual", "Desktop": slot("photo", 20), "Idle": slot("idle", 1)]],
            ]],
        ]
        let slots = SystemWallpaperStore.activeSlots(store: store, displays: ["MAIN-DISPLAY"])
        XCTAssertEqual(providers(slots.desktop), ["photo"])
        XCTAssertEqual(providers(slots.idle), ["other"])
    }

    func testLinkedSectionCountsForBoth() {
        let store: [String: Any] = [
            "AllSpacesAndDisplays": ["Type": "linked", "Linked": slot("snoopy", 10), "Desktop": slot("old", 1)],
        ]
        let slots = SystemWallpaperStore.activeSlots(store: store, displays: ["A", "B"])
        XCTAssertEqual(providers(slots.desktop), ["snoopy", "snoopy"])
        XCTAssertEqual(providers(slots.idle), ["snoopy", "snoopy"])
    }

    func testNoDisplaysMeansNothing() {
        let store: [String: Any] = ["AllSpacesAndDisplays": ["Type": "linked", "Linked": slot("snoopy", 10)]]
        XCTAssertTrue(SystemWallpaperStore.activeSlots(store: store, displays: []).desktop.isEmpty)
    }
}
