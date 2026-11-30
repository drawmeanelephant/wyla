import Foundation
import GRDB
import Testing
import WylaCore

private let main = "27.3-26C5035r"

/// The main capture recorded into a store, and its sessions.
private struct Recorded {
    let temporary: TemporaryStore
    let sessions: [Session]

    init() throws {
        let capture = try CaptureFixture(main)
        temporary = try TemporaryStore()
        try Recorder(store: temporary.store, startingAt: capture.recorderInputs[0].time).record(capture.recorderInputs)
        sessions = SessionMerger.merge(try temporary.store.activations())
    }
}

@Test func activationsOverlapTheTimeRange() throws {
    let recorded = try Recorded()
    let all = try recorded.temporary.store.activations()
    let start = all[2].start
    let end = all[all.count - 3].start

    let filtered = try recorded.temporary.store.activations(from: start, to: end)
    let expected = all.filter { $0.start <= end && ($0.end ?? .distantFuture) >= start }
    #expect(summaries(filtered) == summaries(expected))
    // An activation that starts before `from` but ends inside the range overlaps.
    let wrapping = try recorded.temporary.store.activations(from: all[0].start, to: all[0].start)
    #expect(summaries(wrapping) == summaries(all.filter { $0.start == all[0].start }))
}

@Test func openActivationsAreTheOnesWithoutAnEnd() throws {
    let temporary = try TemporaryStore()
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let recorder = try Recorder(store: temporary.store, startingAt: start)
    try recorder.record(
        .indicator(
            LogEvent(timestamp: start, message: #"Active activity attributions changed to ["cam:com.apple.PhotoBooth"]"#, entryID: "1")))
    #expect(try temporary.store.openActivations().map(\.client) == ["com.apple.PhotoBooth"])

    try recorder.record(
        .indicator(LogEvent(timestamp: start.addingTimeInterval(5), message: "Active activity attributions changed to []", entryID: "2")))
    #expect(try temporary.store.openActivations().isEmpty)
}

@Test func activationSnapshotReportsLateInsertionsOnlyOnce() throws {
    let temporary = try TemporaryStore()
    let store = temporary.store
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let recorder = try Recorder(store: store, startingAt: start)
    let empty = try store.activationSnapshot(after: nil)
    #expect(empty.activations.isEmpty)
    try recorder.record(.hardware(HardwareChange(time: start, sensor: .microphone, device: "Mic", isRunning: true)))
    try recorder.record(
        .indicator(
            LogEvent(
                timestamp: start.addingTimeInterval(1), message: #"Active activity attributions changed to ["cam:com.apple.PhotoBooth"]"#,
                entryID: "1")))

    let first = try store.activationSnapshot(after: empty.latestID)
    #expect(first.inserted.map(\.sensor) == [.camera])
    let history = try store.activationSnapshot(after: nil)
    #expect(history.activations == first.activations)
    #expect(history.inserted.isEmpty)

    try recorder.advance(to: start.addingTimeInterval(4))
    let late = try store.activationSnapshot(after: history.latestID)
    #expect(late.activations.map(\.sensor) == [.microphone, .camera])
    #expect(late.inserted.map(\.start) == [start])

    let end = start.addingTimeInterval(5)
    try recorder.record(.hardware(HardwareChange(time: end, sensor: .microphone, device: "Mic", isRunning: false)))
    let reloaded = try store.activationSnapshot(after: late.latestID)
    #expect(reloaded.activations.first?.end == end)
    #expect(reloaded.inserted.isEmpty)
}

@Test func storedAppsCarryTheirResolvedFields() throws {
    let recorded = try Recorded()
    let apps = try recorded.temporary.store.apps()
    let photoBooth = try #require(apps.first { $0.client == "com.apple.PhotoBooth" })
    #expect(photoBooth.name == "Photo Booth")
    #expect(!photoBooth.commandLine)
    let bash = try #require(apps.first { $0.client == "bash" })
    #expect(bash.commandLine)
    let factory = try #require(apps.first { $0.client == "com.electron.factory" })
    #expect(factory.path == "/Applications/Factory.app/Contents/MacOS/Factory")
}

@Test func sessionDetailFindsTheRawEventsBehindIt() throws {
    let recorded = try Recorded()
    let session = try #require(recorded.sessions.first { $0.displayName == "Photo Booth" })
    let events = try recorded.temporary.store.rawEvents(withIDs: session.eventIDs)

    #expect(!events.isEmpty)
    #expect(Set(events.map(\.id)) == Set(session.eventIDs))
    #expect(events == events.sorted { ($0.time, $0.id) < ($1.time, $1.id) })
    #expect(events.contains { $0.source == "indicator" && $0.message.contains("cam:com.apple.PhotoBooth") })
}

@Test func queryFiltersBySensorClientAndText() throws {
    let recorded = try Recorded()

    let screens = SessionQuery(sensor: .screen).apply(to: recorded.sessions)
    #expect(Set(screens.map(\.id)) == Set(recorded.sessions.filter { $0.sensor == .screen }.map(\.id)))

    let photoBooth = SessionQuery(client: "com.apple.PhotoBooth").apply(to: recorded.sessions)
    #expect(Set(photoBooth.map(\.id)) == Set(recorded.sessions.filter { $0.client == "com.apple.PhotoBooth" }.map(\.id)))

    // Text matches the display name and the responsible app as well as the client.
    #expect(SessionQuery(text: "photo booth").apply(to: recorded.sessions) == photoBooth)
    let factory = SessionQuery(text: "factory").apply(to: recorded.sessions)
    #expect(
        Set(factory.map(\.id))
            == Set(recorded.sessions.filter { $0.responsible?.identifier == "com.electron.factory" }.map(\.id)))

    #expect(SessionQuery().apply(to: recorded.sessions).count == recorded.sessions.count)
}

@Test func queryFiltersToUnattributedSessions() throws {
    let recorded = try Recorded()
    let unattributed = SessionQuery(unattributedOnly: true).apply(to: recorded.sessions)
    #expect(
        Set(unattributed.map(\.id)) == Set(recorded.sessions.filter { $0.client == nil }.map(\.id)))
}

@Test func queryTextMatchesTheResolvedName() throws {
    let recorded = try Recorded()
    let resolvedNames = try recorded.temporary.store.apps().reduce(into: [String: String]()) {
        $0[$1.client] = $1.name
    }

    // The log records "com.apple.PhotoBooth"; the table shows "Photo Booth".
    let named = SessionQuery(text: "photo booth", resolvedNames: resolvedNames).apply(to: recorded.sessions)
    #expect(
        Set(named.map(\.id))
            == Set(recorded.sessions.filter { $0.client == "com.apple.PhotoBooth" }.map(\.id)))
}

@Test func queryRangeOverlapsSessions() throws {
    let recorded = try Recorded()
    let session = try #require(recorded.sessions.first { $0.displayName == "Photo Booth" })
    let end = try #require(session.end)

    let inside = SessionQuery(range: session.start..<end).apply(to: recorded.sessions)
    #expect(inside.contains(session))
    let before = SessionQuery(range: session.start.addingTimeInterval(-60)..<session.start).apply(to: recorded.sessions)
    #expect(!before.contains(session))
}

@Test func appSummariesCountSessionsAndTime() throws {
    let recorded = try Recorded()
    let now = recorded.sessions.compactMap(\.end).max() ?? .now
    let activations = try recorded.temporary.store.activations()
    let summaries = AppSummary.all(from: recorded.sessions, activations: activations, asOf: now)

    let photoBooth = try #require(summaries.first { $0.client == "com.apple.PhotoBooth" })
    let expectedSessions = recorded.sessions.filter { $0.client == "com.apple.PhotoBooth" }
    #expect(photoBooth.counts[.camera] == expectedSessions.count)
    #expect(
        photoBooth.activationCounts[.camera]
            == activations.filter { $0.client == "com.apple.PhotoBooth" && $0.sensor == .camera }.count)
    #expect((photoBooth.activationCounts[.camera] ?? 0) >= (photoBooth.counts[.camera] ?? 0))
    #expect(photoBooth.counts[.microphone] == nil)
    #expect(photoBooth.duration == expectedSessions.reduce(0) { $0 + $1.duration(asOf: now) })
    #expect(photoBooth.firstUse == expectedSessions.map(\.start).min())
    #expect(photoBooth.lastUse == expectedSessions.compactMap(\.end).max())
    #expect(summaries.map(\.duration) == summaries.map(\.duration).sorted(by: >))
}

@Test func dailyUseBucketsSessionsByDayAndSensor() throws {
    let recorded = try Recorded()
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(secondsFromGMT: -5 * 3600))
    let uses = DailyUse.of(recorded.sessions, asOf: .now, calendar: calendar)

    // The whole capture is one afternoon, so there is one bucket per sensor.
    #expect(Set(uses.map(\.day)).count == 1)
    #expect(
        uses.map { "\($0.sensor.rawValue) \($0.sessions)" }.sorted()
            == recorded.sessions.reduce(into: [Sensor: Int]()) {
                $0[$1.sensor, default: 0] += 1
            }.map { "\($0.key.rawValue) \($0.value)" }.sorted())
}

@Test func lastHeartbeatIsTheLatestSavedBeat() throws {
    let temporary = try TemporaryStore()
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(try temporary.store.lastHeartbeat() == nil)

    let recorder = try Recorder(store: temporary.store, startingAt: start)
    try recorder.heartbeat(at: start.addingTimeInterval(30))
    #expect(try temporary.store.lastHeartbeat() == start.addingTimeInterval(30))
}

@Test func anOpenSessionNeverCountsTimeBeforeItStarted() throws {
    // A dead agent can have recorded an activation after its last heartbeat, so `now` (the
    // heartbeat) precedes the start. The session counts zero seconds, not a negative duration,
    // and still matches a range covering its start.
    let heartbeat = Date(timeIntervalSince1970: 1_800_000_000)
    let session = SessionMerger.merge([Activation(sensor: .camera, client: "com.example", start: heartbeat.addingTimeInterval(10))])[0]
    #expect(session.duration(asOf: heartbeat) == 0)
    let inRange = SessionQuery(range: heartbeat..<heartbeat.addingTimeInterval(60))
    #expect(inRange.matches(session, asOf: heartbeat))
    let beforeStart = SessionQuery(range: heartbeat..<heartbeat.addingTimeInterval(5))
    #expect(!beforeStart.matches(session, asOf: heartbeat))
}

@Test func lastUseNeverPrecedesTheSessionStart() throws {
    // Same cutoff edge as `duration(asOf:)`: a session recorded after the dead agent's last
    // heartbeat still counts its start as its last use.
    let heartbeat = Date(timeIntervalSince1970: 1_800_000_000)
    let sessions = SessionMerger.merge(
        [Activation(sensor: .camera, client: "com.example", start: heartbeat.addingTimeInterval(10))])
    #expect(AppSummary.all(from: sessions, asOf: heartbeat)[0].lastUse == heartbeat.addingTimeInterval(10))
}
