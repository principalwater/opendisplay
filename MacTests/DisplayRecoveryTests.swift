import Foundation
import XCTest

final class DisplayRecoveryTests: XCTestCase {
  func testRestoreGeometryUsesSavedPositionsAndPreservesUnrestoredPanels() {
    let original = PhysicalDisplay(id: 1, uuid: UUID(), x: 0, y: 0, mode: 1)
    let unrelated = CGRect(x: -1920, y: -300, width: 1920, height: 1080)
    let current: [UInt32: CGRect] = [
      1: CGRect(x: 1194, y: 0, width: 2048, height: 1152),
      2: unrelated
    ]
    let planned = NativeDisplayBackend.restorationBounds(current: current, restoring: [original])
    XCTAssertTrue(planned.contains(CGRect(x: 0, y: 0, width: 2048, height: 1152)))
    XCTAssertTrue(planned.contains(unrelated))
    let capture = CGRect(x: 0, y: 0, width: 1194, height: 834)
    XCTAssertTrue(planned.contains(where: { $0.intersects(capture) }),
      "The retained capture must be moved out of the restored main panel's way")
    XCTAssertEqual(planned.map(\.maxX).max(), 2048)
    XCTAssertFalse(planned.contains(where: {
      $0.intersects(CGRect(x: 6000, y: 0, width: 1000, height: 800))
    }), "An unrelated distant virtual display needs no movement")
  }

  func testJournalSurvivesOwnerExitAndRejectsRecycledBootIDs() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "display-recovery-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let original = PhysicalDisplay(id: 42, uuid: UUID(), x: -1920, y: 120, mode: 17)
    do {
      let store = DisplayRecoveryStore(directory: directory)
      try store.acquire()
      try store.write([original])
    }
    let replacement = DisplayRecoveryStore(directory: directory)
    try replacement.acquire()
    XCTAssertEqual(try replacement.read(), [original])
    let stale = DisplayRecovery(boot: "a-different-boot", displays: [original])
    try JSONEncoder().encode(stale).write(
      to: directory.appendingPathComponent("physical-displays.json"), options: .atomic)
    XCTAssertEqual(try replacement.read(), [])
  }

  func testSecondOwnerCannotOverwriteRecoveryAndSymlinkIsRejected() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "display-recovery-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let owner = DisplayRecoveryStore(directory: directory)
    try owner.acquire()
    let contender = DisplayRecoveryStore(directory: directory)
    XCTAssertThrowsError(try contender.acquire())
    let target = directory.appendingPathComponent("unrelated.json")
    let bytes = Data("unrelated user file".utf8)
    try bytes.write(to: target)
    try FileManager.default.createSymbolicLink(
      at: directory.appendingPathComponent("physical-displays.json"),
      withDestinationURL: target)
    XCTAssertThrowsError(try owner.read())
    XCTAssertEqual(try Data(contentsOf: target), bytes)
  }

  func testMalformedJournalCannotAuthorizeDisplayChanges() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "display-recovery-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let owner = DisplayRecoveryStore(directory: directory)
    try owner.acquire()
    let panel = PhysicalDisplay(id: 42, uuid: UUID(), x: 0, y: 0, mode: 17)
    try owner.write([panel])
    XCTAssertThrowsError(try owner.write([panel, panel]))
    XCTAssertEqual(try owner.read(), [panel])
    let duplicate = DisplayRecovery(boot: try DisplayRecoveryStore.bootSession(),
      displays: [panel, panel])
    try JSONEncoder().encode(duplicate).write(
      to: directory.appendingPathComponent("physical-displays.json"), options: .atomic)
    XCTAssertThrowsError(try owner.read())
  }

  func testRemoteIntentMustReferenceUniqueLiveCaptureCandidates() throws {
    let accepted = DisplayIntent(preparing: true, captures: [41, 42], remotes: [42])
    XCTAssertNoThrow(try accepted.validate())
    for rejected in [
      DisplayIntent(captures: [0]),
      DisplayIntent(captures: [41, 41]),
      DisplayIntent(captures: [41], remotes: [42]),
      DisplayIntent(captures: [41], remotes: [41, 41]),
      DisplayIntent(captures: Array(1...33))
    ] {
      XCTAssertThrowsError(try rejected.validate())
    }
  }

  func testFallbackPolicyHeadlessRemoteAndSleepReconnectCycle() {
    XCTAssertTrue(DisplayFallbackPolicy.shouldHoldFallback(
      remote: false, headed: false, hasPhysicalTargets: false, hasDisabledPhysical: false,
      preparing: false, hasActiveSessionDisplay: false, suspendFallback: false, stopping: false),
      "Headless idle Mac needs a recovery desktop")
    XCTAssertFalse(DisplayFallbackPolicy.shouldHoldFallback(
      remote: false, headed: false, hasPhysicalTargets: false, hasDisabledPhysical: false,
      preparing: true, hasActiveSessionDisplay: false, suspendFallback: false, stopping: false),
      "Release fallback before a headless session creates its display")
    XCTAssertFalse(DisplayFallbackPolicy.shouldHoldFallback(
      remote: true, headed: false, hasPhysicalTargets: false, hasDisabledPhysical: false,
      preparing: true, hasActiveSessionDisplay: true, suspendFallback: false, stopping: false),
      "Headless remote session must not hold a second ghost display")
    XCTAssertFalse(DisplayFallbackPolicy.shouldHoldFallback(
      remote: false, headed: false, hasPhysicalTargets: false, hasDisabledPhysical: false,
      preparing: false, hasActiveSessionDisplay: true, suspendFallback: false, stopping: false),
      "Wait until the previous virtual display leaves online list before recreating fallback")
    XCTAssertTrue(DisplayFallbackPolicy.shouldHoldFallback(
      remote: false, headed: false, hasPhysicalTargets: false, hasDisabledPhysical: false,
      preparing: false, hasActiveSessionDisplay: false, suspendFallback: false, stopping: false),
      "Recreate fallback on the lowest unit once session display is offline")
    XCTAssertFalse(DisplayFallbackPolicy.shouldHoldFallback(
      remote: false, headed: false, hasPhysicalTargets: false, hasDisabledPhysical: false,
      preparing: false, hasActiveSessionDisplay: false, suspendFallback: true, stopping: false),
      "Explicit suspendFallback drops fallback for renumbering")
  }

  func testFallbackPolicyHeadedRemotePreservesPhysicalSafety() {
    XCTAssertFalse(DisplayFallbackPolicy.shouldHoldFallback(
      remote: false, headed: true, hasPhysicalTargets: true, hasDisabledPhysical: false,
      preparing: false, hasActiveSessionDisplay: false, suspendFallback: false, stopping: false))
    XCTAssertFalse(DisplayFallbackPolicy.shouldHoldFallback(
      remote: false, headed: true, hasPhysicalTargets: true, hasDisabledPhysical: false,
      preparing: true, hasActiveSessionDisplay: false, suspendFallback: false, stopping: false))
    XCTAssertTrue(DisplayFallbackPolicy.shouldHoldFallback(
      remote: true, headed: true, hasPhysicalTargets: true, hasDisabledPhysical: false,
      preparing: true, hasActiveSessionDisplay: true, suspendFallback: false, stopping: false))
    XCTAssertTrue(DisplayFallbackPolicy.shouldHoldFallback(
      remote: true, headed: false, hasPhysicalTargets: false, hasDisabledPhysical: true,
      preparing: true, hasActiveSessionDisplay: false, suspendFallback: false, stopping: false),
      "Hold fallback while physical panels remain disabled during a capture gap")
    XCTAssertTrue(DisplayFallbackPolicy.shouldHoldFallback(
      remote: false, headed: false, hasPhysicalTargets: false, hasDisabledPhysical: true,
      preparing: false, hasActiveSessionDisplay: false, suspendFallback: false, stopping: true),
      "Keep fallback during shutdown until physical panels return")
    XCTAssertFalse(DisplayFallbackPolicy.shouldHoldFallback(
      remote: false, headed: true, hasPhysicalTargets: true, hasDisabledPhysical: false,
      preparing: false, hasActiveSessionDisplay: false, suspendFallback: false, stopping: true))
  }

  func testDisplayIntentSuspendFallbackCodableCompatibility() throws {
    let encoded = try JSONEncoder().encode(DisplayIntent(sequence: 7, preparing: true,
      suspendFallback: true))
    let decoded = try JSONDecoder().decode(DisplayIntent.self, from: encoded)
    XCTAssertTrue(decoded.suspendFallback)
    XCTAssertEqual(decoded.sequence, 7)

    let legacy = Data(#"{"sequence":3,"preparing":false,"captures":[],"remotes":[],"shutdown":false}"#.utf8)
    let fromLegacy = try JSONDecoder().decode(DisplayIntent.self, from: legacy)
    XCTAssertFalse(fromLegacy.suspendFallback)
    XCTAssertEqual(fromLegacy.sequence, 3)
  }

  func testSystemVirtualPlaceholderDetection() {
    XCTAssertTrue(NativeDisplayBackend.isSystemVirtualPlaceholder(
      vendor: 0x756e_6b6e, model: 0x7669_7274))
    XCTAssertFalse(NativeDisplayBackend.isSystemVirtualPlaceholder(
      vendor: 0x5043, model: 0x4f53))
    XCTAssertFalse(NativeDisplayBackend.isSystemVirtualPlaceholder(
      vendor: 0x5043, model: 0x4f54))
  }
}
