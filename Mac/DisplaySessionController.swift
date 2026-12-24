import CoreGraphics
import Darwin
import Foundation
import IOKit.pwr_mgt
import Security

/// Main-actor session ownership; the native child keeps recovery alive beyond this process.
@MainActor
final class DisplaySessionController {
  static let shared = DisplaySessionController()

  private struct Session {
    var remote: Bool
    var display: UInt32?
  }

  var onStatus: ((String?) -> Void)?
  private var sessions: [ObjectIdentifier: Session] = [:]
  private var process: Process?
  private var commands: FileHandle?
  private var responses = Data()
  private var sequence: UInt64 = 0
  private var waiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
  private var restorationWaiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
  private var teardowns: [ObjectIdentifier: Task<Void, Never>] = [:]
  private(set) var fallbackDisplayID: CGDirectDisplayID?
  private var fallbackSuspended = false
  private var shuttingDown = false
  private var physicalControlFailed = false
  private var recoveryRestarted = false
  private var recovering = false

  func start() {
    guard process == nil, !shuttingDown, !recovering else { return }
    do {
      guard let executable = Bundle.main.url(forAuxiliaryExecutable: "OpenDisplayDisplayAgent")
      else { throw DisplayControlError.unavailableSymbol }
      let appInfo = try validateSignature(Bundle.main.bundleURL)
      let agentInfo = try validateSignature(executable)
      let identifier = Bundle.main.bundleIdentifier ?? ""
      let base = identifier.hasSuffix(".debug") ? String(identifier.dropLast(6)) : identifier
      let team = appInfo[kSecCodeInfoTeamIdentifier as String] as? String
      guard agentInfo[kSecCodeInfoIdentifier as String] as? String == base + ".display-agent",
        agentInfo[kSecCodeInfoTeamIdentifier as String] as? String == team,
        team != nil || identifier.hasSuffix(".debug") else {
        throw DisplayControlError.invalidIntent
      }
      let child = Process()
      let input = Pipe()
      let output = Pipe()
      let errors = Pipe()
      guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
        throw DisplayControlError.journalUnavailable
      }
      child.executableURL = executable
      child.arguments = ["--state-directory", stateDirectory.path]
      child.standardInput = input
      child.standardOutput = output
      child.standardError = errors
      output.fileHandleForReading.readabilityHandler = { [weak self, weak child] handle in
        let data = handle.availableData
        if data.isEmpty { handle.readabilityHandler = nil }
        Task { @MainActor in
          guard let self, let child, self.process === child else { return }
          if data.isEmpty, child.isRunning, !self.shuttingDown {
            self.report("Display-agent connection closed; restoring local displays")
            child.terminate()
            return
          }
          self.receive(data)
        }
      }
      errors.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        if data.isEmpty { handle.readabilityHandler = nil }
        if !data.isEmpty, let message = String(data: data, encoding: .utf8) {
          Log.info("display agent: \(message.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
      }
      child.terminationHandler = { [weak self] child in
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
        Task { @MainActor in
          guard let self, self.process === child else { return }
          self.process = nil
          self.commands = nil
          self.fallbackDisplayID = nil
          self.responses.removeAll()
          self.finishWaiters(through: UInt64.max)
          guard !self.shuttingDown else { return }
          self.physicalControlFailed = true
          self.report("Display agent stopped; restoring local displays")
          await self.recoverAfterAgentExit()
          self.finishRestorationWaiters()
        }
      }
      try child.run()
      // Only this writer owns the lifetime lease; no inherited spare writer keeps EOF away.
      try input.fileHandleForReading.close()
      try output.fileHandleForWriting.close()
      try errors.fileHandleForWriting.close()
      commands = input.fileHandleForWriting
      process = child
      responses.removeAll()
      _ = send()
    } catch {
      report("Native display control unavailable: \(error)")
    }
  }

  func prepare(session: ObjectIdentifier, remote: Bool) async {
    for task in Array(teardowns.values) { await task.value }
    guard !shuttingDown else { return }
    if sessions.isEmpty {
      physicalControlFailed = false
      recoveryRestarted = false
    }
    sessions[session] = Session(remote: remote)
    start()
    let priorFallback = fallbackDisplayID
    guard let submitted = send() else { return }
    await withCheckedContinuation { continuation in
      waiters[submitted] = continuation
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(3))
        guard let self, let pending = self.waiters.removeValue(forKey: submitted) else { return }
        self.physicalControlFailed = true
        self.report("Native display preparation timed out; keeping local displays available")
        pending.resume()
        _ = self.send()
      }
    }
    if remote, let priorFallback, fallbackDisplayID == nil {
      await DisplayUnits.waitUntilOffline([priorFallback])
    }
  }

  /// Temporarily drop the recovery fallback so a clashing session display can
  /// be recreated on the lowest virtual unit number (#391).
  func suspendFallbackForRenumbering() async -> CGDirectDisplayID? {
    let prior = fallbackDisplayID
    fallbackSuspended = true
    guard let submitted = send() else { return prior }
    await withCheckedContinuation { continuation in
      waiters[submitted] = continuation
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(2))
        guard let self, let pending = self.waiters.removeValue(forKey: submitted) else { return }
        pending.resume()
      }
    }
    return prior
  }

  func resumeFallbackAfterRenumbering() {
    guard fallbackSuspended else { return }
    fallbackSuspended = false
    _ = send()
  }

  /// macOS refuses display configuration while a panel sleeps: the session display never settles
  /// and the receiver waits on "Connected" with no frames. A panel is woken only if it sleeps, and
  /// the declaration expires by itself, so its display-sleep timeout stays in charge afterwards.
  static func wakeSleepingPanel(
    isAsleep: () -> Bool = anyDisplayAsleep,
    declareActivity: () -> Bool = declareBriefUserActivity,
    pause: () async -> Void = { try? await Task.sleep(for: .milliseconds(100)) }
  ) async {
    guard isAsleep() else { return }
    Log.info("sleeping panel: waking it before changing displays")
    guard declareActivity() else {
      Log.info("sleeping panel: could not declare user activity")
      return
    }
    var polls = 0
    while isAsleep(), polls < 50 {
      await pause()
      polls += 1
    }
  }

  private nonisolated static func anyDisplayAsleep() -> Bool {
    // Online, not active: a sleeping panel leaves the active list.
    let online = (try? NativeDisplayBackend().online()) ?? []
    return online.contains { CGDisplayIsAsleep($0) != 0 }
  }

  private nonisolated static func declareBriefUserActivity() -> Bool {
    var assertion = IOPMAssertionID(0)
    guard IOPMAssertionDeclareUserActivity("OpenDisplay session starting" as CFString,
      kIOPMUserActiveLocal, &assertion) == kIOReturnSuccess else { return false }
    // Left alone it would hold the panel awake for the whole display-sleep setting.
    let timeout = IOPMAssertionSetProperty(assertion, kIOPMAssertionTimeoutKey as CFString,
      60 as CFNumber)
    if timeout != kIOReturnSuccess { IOPMAssertionRelease(assertion) }
    return true
  }

  func captureReady(session: ObjectIdentifier, display: UInt32, remote: Bool) {
    guard !shuttingDown else { return }
    sessions[session] = Session(remote: remote, display: display)
    _ = send()
  }

  func end(session: ObjectIdentifier) {
    sessions.removeValue(forKey: session)
    _ = send()
  }

  func endAndRestore(session: ObjectIdentifier) async {
    let removed = sessions.removeValue(forKey: session)
    let submitted = send()
    guard removed?.remote == true, let submitted,
      !sessions.values.contains(where: \.remote) else { return }
    await withCheckedContinuation { continuation in
      restorationWaiters[submitted] = continuation
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(3))
        guard let self, let pending = self.restorationWaiters.removeValue(forKey: submitted)
        else { return }
        self.report("Display restoration is still pending; finishing session teardown")
        pending.resume()
      }
    }
  }

  func trackTeardown(_ task: Task<Void, Never>, session: ObjectIdentifier) {
    teardowns[session] = task
    Task { @MainActor [weak self] in
      await task.value
      guard self?.teardowns[session] == task else { return }
      self?.teardowns.removeValue(forKey: session)
    }
  }

  func captureReleased(session: ObjectIdentifier, display: UInt32) {
    guard sessions[session]?.display == display else { return }
    sessions[session]?.display = nil
    _ = send()
  }

  func shutdown() {
    guard !shuttingDown else { return }
    shuttingDown = true
    fallbackDisplayID = nil
    sessions.removeAll()
    _ = send()
    try? commands?.close()
    commands = nil
  }

  private var stateDirectory: URL {
    let bundle = Bundle.main.bundleIdentifier ?? "com.peetzweg.opensidecar.mac.debug"
    if bundle.hasSuffix(".debug") {
      return DisplayRecoveryStore.defaultDirectory.deletingLastPathComponent()
        .appendingPathComponent("Debug Display Recovery", isDirectory: true)
    }
    return DisplayRecoveryStore.defaultDirectory
  }

  private func validateSignature(_ url: URL) throws -> [String: Any] {
    var code: SecStaticCode?
    let create = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
    guard create == errSecSuccess, let code else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(create))
    }
    let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures
      | kSecCSCheckNestedCode)
    let result = SecStaticCodeCheckValidity(code, flags, nil)
    guard result == errSecSuccess else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(result))
    }
    var info: CFDictionary?
    let copied = SecCodeCopySigningInformation(code,
      SecCSFlags(rawValue: kSecCSSigningInformation), &info)
    guard copied == errSecSuccess, let values = info as? [String: Any] else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(copied))
    }
    return values
  }

  @discardableResult
  private func send() -> UInt64? {
    guard let commands else { return nil }
    sequence += 1
    let entries = Array(sessions.values)
    let intent = DisplayIntent(sequence: sequence,
      preparing: entries.contains(where: \.remote),
      captures: entries.compactMap(\.display).sorted(),
      remotes: physicalControlFailed ? [] : entries.filter(\.remote).compactMap(\.display).sorted(),
      suspendFallback: fallbackSuspended,
      shutdown: shuttingDown)
    do {
      try intent.validate()
      try commands.write(contentsOf: JSONEncoder().encode(intent) + Data([10]))
      return sequence
    } catch {
      physicalControlFailed = true
      report("Native display command failed: \(error)")
      return nil
    }
  }

  private func receive(_ data: Data) {
    guard !data.isEmpty else { return }
    responses.append(data)
    guard responses.count <= 65_536 else {
      report("Invalid display-agent response")
      process?.terminate()
      return
    }
    while let end = responses.firstIndex(of: 10) {
      do {
        let status = try JSONDecoder().decode(DisplayAgentStatus.self,
          from: responses.prefix(upTo: end))
        guard status.sequence <= sequence, status.disabled.count <= 32 else {
          throw DisplayControlError.invalidIntent
        }
        fallbackDisplayID = status.fallback
        finishWaiters(through: status.sequence)
        if status.disabled.isEmpty { finishRestorationWaiters(through: status.sequence) }
        if let error = status.error {
          physicalControlFailed = true
          Log.info("native display control: \(error)")
          onStatus?("Local displays remain on because their connection could not be changed.")
        } else if physicalControlFailed {
          onStatus?("Local displays kept on after a display-control failure")
        } else {
          onStatus?(nil)
        }
        Log.info("native displays: off=\(status.disabled) fallback=\(status.fallback ?? 0)")
      } catch {
        report("Invalid display-agent response: \(error)")
        process?.terminate()
      }
      responses.removeSubrange(...end)
    }
  }

  private func finishWaiters(through sequence: UInt64) {
    for key in waiters.keys.filter({ $0 <= sequence }) {
      waiters.removeValue(forKey: key)?.resume()
    }
  }

  private func finishRestorationWaiters(through sequence: UInt64 = .max) {
    for key in restorationWaiters.keys.filter({ $0 <= sequence }) {
      restorationWaiters.removeValue(forKey: key)?.resume()
    }
  }

  private func report(_ message: String) {
    onStatus?(message)
    Log.info(message)
  }

  private func recoverAfterAgentExit() async {
    guard !recovering else { return }
    recovering = true
    do {
      let store = DisplayRecoveryStore(directory: stateDirectory)
      try store.acquire()
      let backend = try NativeDisplayBackend()
      for attempt in 0..<4 {
        if try backend.recover(store).isEmpty { break }
        try await Task.sleep(for: .milliseconds(250 * (attempt + 1)))
      }
    } catch { report("Local display recovery pending: \(error)") }
    recovering = false
    // One recovery-only restart also restores the headless fallback; do not repeat a crash loop.
    if process == nil, !shuttingDown, !recoveryRestarted {
      recoveryRestarted = true
      start()
    }
  }
}
