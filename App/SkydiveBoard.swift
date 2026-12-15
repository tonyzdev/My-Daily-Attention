import AppKit
import MDACore
import SwiftUI

/// Kept separate from the 3/15 second dashboard refresh. The reader never
/// accesses the external store until explicitly enabled in this installation.
@MainActor @Observable
final class SkydiveBoard {
  private(set) var tasks = [Delegation]()
  private(set) var status = "未连接"
  private(set) var issue: String?
  private(set) var enabled = false
  private(set) var useAI = false
  var showing = false
  var filter: String? { didSet { focusedTask = nil } }
  var focusedTask: String?
  private weak var owner: AppModel?
  private var loop: Task<Void, Never>?
  private var matching: Task<Void, Never>?
  private var current: SkydiveFrame?
  private var generation = 0
  private var locked = false
  private var sleeping = false
  private var observers = [NSObjectProtocol]()
  private var workspaceObservers = [NSObjectProtocol]()
  private let defaults = UserDefaults.standard
  private let enableKey = "sky.read.enabled", aiKey = "sky.match.enabled",
    fromKey = "sky.read.start"

  func primary(for line: String?) -> Delegation? {
    let relevant = tasks.filter { !$0.phase.ended && (line == nil || $0.line == line) }
    return relevant.first { $0.phase == .active } ?? relevant.first { $0.phase == .queued }
      ?? relevant.last
  }

  #if HIERARCHY_PREVIEW
  func seedPreview(_ model: AppModel) throws {
    guard model.isDemo,let core=model.core else{return}
    let time=model.now()
    let sample=DemoFragmentedDay.delegationSample(now:time)
    owner=model
    enabled=true
    current=sample
    status="离线示例"
    try DemoFragmentedDay.seedDelegations(core.db, sample: sample, time: time)
    try reload(sample)
  }
  #endif

  func start(_ model: AppModel) {
    guard owner == nil, !model.isDemo, ProcessInfo.processInfo.environment["MDA_SUPPORT_DIR"] == nil
    else { return }
    owner = model
    enabled = defaults.bool(forKey: enableKey)
    useAI = defaults.bool(forKey: aiKey)
    for (name, value) in [
      ("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false),
    ] {
      observers.append(
        DistributedNotificationCenter.default().addObserver(
          forName: .init(name), object: nil, queue: .main
        ) { [weak self] _ in
          MainActor.assumeIsolated {
            self?.locked = value
            self?.restart()
          }
        })
    }
    let ws = NSWorkspace.shared.notificationCenter
    for (name, value) in [
      (NSWorkspace.willSleepNotification, true), (NSWorkspace.didWakeNotification, false),
    ] {
      workspaceObservers.append(
        ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated {
            self?.sleeping = value
            self?.restart()
          }
        })
    }
    for name in [
      NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
    ] {
      workspaceObservers.append(
        ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
          guard
            (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
              .bundleIdentifier == "com.openai.sky.dive"
          else { return }
          MainActor.assumeIsolated { self?.restart() }
        })
    }
    restart()
  }
  func enable(_ value: Bool) {
    guard owner != nil else { return }
    defaults.set(value, forKey: enableKey)
    enabled = value
    issue = nil
    if !value {
      useAI = false
      defaults.set(false, forKey: aiKey)
      if let core = owner?.core {
        do { try core.db.writer.write { try SkydiveStore.disconnect($0) } } catch {
          issue = "关闭委托归线失败"
        }
      }
      showing = false
      filter = nil
    }
    restart()
    Task { await owner?.refresh() }
  }

  func automatic(_ value: Bool) {
    useAI = value
    defaults.set(value, forKey: aiKey)
    retry()
  }

  func stop() {
    generation += 1
    loop?.cancel()
    matching?.cancel()
    loop = nil
    matching = nil
    current = nil
    tasks = []
  }
  private var suspended: Bool { locked || sleeping || owner?.recordingPaused != false }

  func restart() {
    stop()
    guard enabled, let core = owner?.core else {
      status = "未连接"
      return
    }
    if suspended {
      defaults.set(true, forKey: "sky.skipped")
      status = "同步已暂停"
      return
    }
    if defaults.bool(forKey: "sky.skipped") {
      defaults.set(Date().timeIntervalSince1970, forKey: fromKey)
      defaults.set(false, forKey: "sky.skipped")
    }
    status = "正在连接"
    let ticket = generation
    loop = Task { [weak self] in
      var reader = SkydiveReader()
      var failures = 0
      while let self, !Task.isCancelled, ticket == generation {
        let apps = NSRunningApplication.runningApplications(
          withBundleIdentifier: "com.openai.sky.dive"
        ).filter { !$0.isTerminated }
        guard apps.count == 1, let app = apps.first else {
          status = apps.isEmpty ? "等待 Skydive 启动" : "无法确认当前进程"
          return
        }
        do {
          let since = TodayReader.dayStart(for: Date()).timeIntervalSince1970
          let read = try await reader.poll(
            pid: app.processIdentifier, since: since, force: failures > 0,
            eventFloor: defaults.double(forKey: fromKey))
          try Task.checkCancellation()
          if let frame = read {
            if let prior = current, prior.source != frame.source {
              matching?.cancel()
              matching = nil
              filter = nil
              tasks = []
            }
            if frame.tasks != current?.tasks || !frame.events.isEmpty {
              let linked = try await core.db.writer.write { db in
                try Task.checkCancellation()
                try SkydiveStore.ingest(db, frame)
                return try SkydiveStore.linked(db, frame.tasks, source: frame.source)
              }
              try Task.checkCancellation()
              current = frame
              if tasks != linked { tasks = linked }
            }
            if status != "已连接" { status = "已连接" }
            failures = 0
            scheduleMatch()
          }
        } catch is CancellationError { return } catch {
          guard ticket == generation else { return }
          failures += 1
          reader = SkydiveReader()
          if failures >= 2 || current == nil {
            status = "无法确认 Skydive 数据，等待重连"
            tasks = []
            current = nil
            matching?.cancel()
            matching = nil
          }
        }
        try? await Task.sleep(for: .milliseconds(failures > 0 ? 1500 : 350))
      }
    }
  }

  func retry() {
    issue = nil
    if !useAI || owner?.aiPaused == true {
      matching?.cancel()
      matching = nil
    } else {
      scheduleMatch()
    }
  }
  private func scheduleMatch() {
    guard useAI, matching == nil, issue == nil, let core = owner?.core, owner?.aiPaused == false,
      current != nil
    else { return }
    let ticket = generation
    matching = Task {
      defer { if ticket == generation && !Task.isCancelled { matching = nil } }
      do {
        try await Task.sleep(for: .seconds(1))
        while let frame = current, useAI, owner?.aiPaused == false, ticket == generation {
          try Task.checkCancellation()
          let contextual = owner?.digests.contextual == true
          if contextual && owner?.blurWidgetContent != false { return }
          let evidence = contextual ? owner?.digests.context : nil
          if contextual && evidence == nil { return }
          let changed = try await DelegationMatch.run(
            db: core.db, runner: core.runner, tasks: frame.tasks, source: frame.source, evidence:evidence)
          guard changed else { return }
          try Task.checkCancellation()
          if let latest = current { try reload(latest) }
          await owner?.refresh()
        }
      } catch {
        if !Task.isCancelled, ticket == generation { issue = "AI 归线暂不可用，任务仍会同步" }
      }
    }
  }
  private func reload(_ frame: SkydiveFrame) throws {
    guard let core = owner?.core else { return }
    tasks = try core.db.writer.read {
      try SkydiveStore.linked($0, frame.tasks, source: frame.source)
    }
  }
  func assign(_ task: Delegation, to line: String?, create: Bool = false, group: Bool = false) {
    guard let frame = current, let core = owner?.core, tasks.contains(where: { $0.id == task.id })
    else { return }
    let targets =
      group && task.temporary != nil ? tasks.filter { $0.temporary == task.temporary } : [task]
    do {
      try core.db.writer.write { db in
        if create {
          try SkydiveStore.promote(
            db, id: task.id, title: task.temporary ?? task.displayTitle, now: Date())
          if targets.count > 1 {
            let created = try SkydiveStore.linked(db, [task], source: frame.source).first?.line
            guard let created else { throw SphereStore.Failure.notFound }
            for other in targets where other.id != task.id {
              try SkydiveStore.assign(db, id: other.id, line: created)
            }
          }
        } else {
          for t in targets { try SkydiveStore.assign(db, id: t.id, line: line) }
        }
      }
      try reload(frame)
      issue = nil
      Task { await owner?.refresh() }
    } catch { issue = "归入失败，请检查是否已有同名工作线" }
  }
}
