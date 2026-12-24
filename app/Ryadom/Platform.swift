import BackgroundTasks
import Core
import CoreLocation
import Foundation
import OSLog
import Security
import UIKit

/// The real network.
final class Network: Transport {
    private let base: URL
    private let http: URLSession

    init() {
        base = URL(string: Bundle.main.object(forInfoDictionaryKey: "ServerURL") as? String ?? "")!
        let c = URLSessionConfiguration.ephemeral // nothing about people is cached on disk
        c.timeoutIntervalForRequest = 20
        http = URLSession(configuration: c)
    }

    private func request(_ path: String, token: String?) -> URLRequest {
        var r = URLRequest(url: URL(string: path, relativeTo: base)!.absoluteURL)
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return r
    }

    func send(_ request: Request) async throws -> Response {
        var r = self.request(request.path, token: request.token)
        r.httpMethod = request.method
        r.httpBody = request.body
        let (data, res) = try await http.data(for: r)
        return Response(status: (res as? HTTPURLResponse)?.statusCode ?? 0, body: data)
    }

    func live(token: String) -> AsyncThrowingStream<Signal, any Error> {
        var r = request("/v1/ws", token: token)
        var parts = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)!
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        r.url = parts.url
        let ready = r
        return AsyncThrowingStream { out in
            let session = URLSession(configuration: .ephemeral, delegate: Opened(out), delegateQueue: nil)
            let socket = session.webSocketTask(with: ready)
            let reader = Task {
                do {
                    while !Task.isCancelled {
                        switch try await socket.receive() {
                        case .string(let s): out.yield(.message(Data(s.utf8)))
                        case .data(let d): out.yield(.message(d))
                        @unknown default: break
                        }
                    }
                } catch { out.finish(throwing: error) }
            }
            out.onTermination = { _ in
                reader.cancel()
                socket.cancel(with: .goingAway, reason: nil)
                session.invalidateAndCancel()
            }
            socket.resume()
        }
    }

    private final class Opened: NSObject, URLSessionWebSocketDelegate {
        let out: AsyncThrowingStream<Signal, any Error>.Continuation
        init(_ out: AsyncThrowingStream<Signal, any Error>.Continuation) { self.out = out }
        func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) { out.yield(.opened) }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) { out.finish(throwing: error) }
    }
}

/// Readable after the first unlock, so a background wake-up can send a point. Never leaves this iPhone.
struct Keychain: Vault {
    private func query(_ key: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "app.ryadom", kSecAttrAccount: key]
    }
    func read(_ key: String) -> Data? {
        var q = query(key)
        q[kSecReturnData] = true
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }
    func write(_ key: String, _ value: Data?) {
        SecItemDelete(query(key) as CFDictionary)
        guard let value else { return }
        var q = query(key)
        q[kSecValueData] = value
        q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        // only the reason: without it a lost sign-in cannot be explained
        if status != errSecSuccess { Logger(subsystem: "app.ryadom", category: "keychain").error("not saved, status \(status, privacy: .public)") }
    }
}

/// The way that waits for the network. Protected by the phone's lock, not in backups, erased as soon as the person hides or signs out.
struct ProtectedFile: Vault {
    private var folder: URL { URL.applicationSupportDirectory.appending(path: "waiting") }
    func read(_ key: String) -> Data? { try? Data(contentsOf: folder.appending(path: key)) }
    func write(_ key: String, _ value: Data?) {
        let file = folder.appending(path: key)
        guard let value else { try? FileManager.default.removeItem(at: file); return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var f = folder, v = URLResourceValues()
            v.isExcludedFromBackup = true
            try f.setResourceValues(v)
            try value.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) // written while the phone is locked in a pocket
        } catch { Logger(subsystem: "app.ryadom", category: "trail").error("not saved, code \((error as NSError).code, privacy: .public)") }
    }
}

/// ADR-008: with "Always" the phone tells the place also in the background: precisely on the way, roughly while the person stays in one place.
/// If the app is not running at all, iOS starts it on leaving the circle around the last place, on significant changes and on visits.
@MainActor @Observable final class LocationService: NSObject {
    private(set) var status = CLAuthorizationStatus.notDetermined
    @ObservationIgnored var onPoint: (@MainActor (Point) async -> Session.Outcome)?
    /// iPhone noticed when the person came somewhere or left.
    @ObservationIgnored var onVisit: (@MainActor ([Point]) async -> Void)?
    /// The way is over: time to tell how the person was moving.
    @ObservationIgnored var onRest: (@MainActor () async -> Void)?
    @ObservationIgnored var onPermission: (@MainActor (Bool) async -> Void)?
    /// A made-up place for screenshots and UI tests.
    @ObservationIgnored var demo: Point?
    @ObservationIgnored private let manager = CLLocationManager()
    /// Asks for one fresh place after a wake-up. Apart from `manager`: the two kinds of answers must not be mixed up.
    @ObservationIgnored private let once = CLLocationManager()
    @ObservationIgnored private var asking: [CheckedContinuation<CLLocation?, Never>] = []
    /// Runs in the background too, only with "Always" and only while the person shares.
    @ObservationIgnored private let stream = CLLocationManager()
    @ObservationIgnored private var streaming = false
    @ObservationIgnored private var pace = Pace(now: .now)
    @ObservationIgnored private var restTimer: Task<Void, Never>?
    @ObservationIgnored private var streamedAt = Date.distantPast
    /// nil: not known yet, the app has only just started.
    @ObservationIgnored var isSharing: (@MainActor () -> Bool?)?
    @ObservationIgnored private var question = 0
    @ObservationIgnored private var fence: Fence?
    @ObservationIgnored private var updates: Task<Void, Never>?
    @ObservationIgnored private var active = false

    var undecided: Bool { status == .notDetermined }
    var allowed: Bool { status == .authorizedAlways || status == .authorizedWhenInUse }

    func start() {
        guard demo == nil else { return }
        once.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        once.delegate = self
        stream.delegate = self
        stream.pausesLocationUpdatesAutomatically = false // iOS would not start it again by itself
        // iOS keeps the circle while the app is closed
        if let c = manager.monitoredRegions.first(where: { $0.identifier == Self.here }) as? CLCircularRegion { fence = Fence(lat: c.center.latitude, lon: c.center.longitude, radius: c.radius) }
        manager.delegate = self // hears the current status and the reason of the wake-up at once
    }
    private static let here = "here"
    /// Asked directly: a wake-up may come before `status` is filled in.
    private var always: Bool { manager.authorizationStatus == .authorizedAlways }

    func ask() {
        if demo != nil { apply(.authorizedWhenInUse) } else { manager.requestWhenInUseAuthorization() }
    }

    /// iOS shows its own question about "Always" only once, afterwards only Settings help.
    func askAlways() {
        if status == .authorizedWhenInUse, !UserDefaults.standard.bool(forKey: "askedAlways") {
            UserDefaults.standard.set(true, forKey: "askedAlways")
            manager.requestAlwaysAuthorization()
        } else if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    func setActive(_ now: Bool) {
        active = now
        follow()
    }

    private func apply(_ s: CLAuthorizationStatus) {
        status = s
        guard s != .notDetermined else { return }
        let ok = allowed
        Task {
            await onPermission?(ok)
            follow()
        }
    }

    private func follow() {
        if let demo {
            if allowed { Task { _ = await onPoint?(demo) } }
            return
        }
        if status == .authorizedAlways {
            manager.startMonitoringSignificantLocationChanges()
            manager.startMonitoringVisits()
        } else {
            manager.stopMonitoringSignificantLocationChanges()
            manager.stopMonitoringVisits()
            unfence()
        }
        if always, active || isSharing?() != false { startStream() } else { stopStream() }
        updates?.cancel()
        updates = nil
        guard active, allowed, !streaming else { return }
        updates = Task { [weak self] in
            do {
                for try await u in CLLocationUpdate.liveUpdates() {
                    if Task.isCancelled { return }
                    if let l = u.location { await self?.send(l.coordinate, l.horizontalAccuracy, l.timestamp, "live") }
                }
            } catch {}
        }
    }

    private func send(_ c: CLLocationCoordinate2D, _ accuracy: Double, _ at: Date, _ why: String) async {
        // a few more seconds to finish the request if the app is going to sleep
        let id = UIApplication.shared.beginBackgroundTask()
        let phone = Battery.now
        let p = Point(lat: c.latitude, lon: c.longitude, accuracy: accuracy, approximate: manager.accuracyAuthorization == .reducedAccuracy, capturedAt: at,
                                          battery: phone?.level, charging: phone?.charging)
        let result = await onPoint?(p)
        #if DEBUG
        Journal.shared.add(why, age: Date.now.timeIntervalSince(at), accuracy: accuracy, result: result)
        #endif
        if result == .off {
            unfence()
            if !active { stopStream() }
        } else if always, !active, !streaming {
            startStream() // iOS has started the closed app: go on from here
        }
        if result != .off, always, watch(p), !active {
            try? await Task.sleep(for: .seconds(3)) // do not fall asleep before iOS says on which side of the new circle the phone is
        }
        UIApplication.shared.endBackgroundTask(id)
    }

    private func startStream() {
        if !streaming { pace = Pace(now: .now) }
        streaming = true
        stream.allowsBackgroundLocationUpdates = true
        tune()
        stream.startUpdatingLocation()
        waitForRest()
    }

    private func stopStream() {
        guard streaming else { return }
        streaming = false
        restTimer?.cancel()
        stream.stopUpdatingLocation()
        stream.allowsBackgroundLocationUpdates = false
    }

    /// In one place Wi-Fi and cell towers are enough, without satellites.
    private func tune() {
        let precise = active || pace.moving
        stream.desiredAccuracy = precise ? kCLLocationAccuracyNearestTenMeters : kCLLocationAccuracyHundredMeters
        // since iOS 16.4 an app with a distance filter is put to sleep in the background; `streamed` skips the extra points instead
        stream.distanceFilter = kCLDistanceFilterNone
    }

    private func waitForRest() {
        restTimer?.cancel()
        restTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Pace.rest + 1))
            guard !Task.isCancelled, let self, pace.settled(now: .now) else { return }
            tune()
            #if DEBUG
            if !active { Journal.shared.add("resting") }
            #endif
            await onRest?()
            try? await Task.sleep(for: .seconds(600)) // the sensor may be late by some minutes
            if !Task.isCancelled { await onRest?() }
        }
    }

    private func streamed(_ l: CLLocation) async {
        guard streaming, active || l.timestamp.timeIntervalSince(streamedAt) >= 5 else { return }
        streamedAt = l.timestamp
        let p = Point(lat: l.coordinate.latitude, lon: l.coordinate.longitude, accuracy: l.horizontalAccuracy, capturedAt: l.timestamp)
        let was = pace.moving
        if pace.saw(p, now: .now) {
            if !was { tune() }
            waitForRest()
        }
        await send(l.coordinate, l.horizontalAccuracy, l.timestamp, "live")
    }

    /// True if the circle has moved.
    private func watch(_ p: Point) -> Bool {
        // an old point must not move the circle back
        guard Date.now.timeIntervalSince(p.capturedAt) < 120, let new = Fence.around(p, instead: fence) else { return false }
        fence = new
        let region = CLCircularRegion(center: .init(latitude: new.lat, longitude: new.lon), radius: new.radius, identifier: Self.here)
        region.notifyOnEntry = false
        manager.startMonitoring(for: region) // replaces the circle with the same name
        return true
    }

    private func unfence() {
        fence = nil
        for r in manager.monitoredRegions { manager.stopMonitoring(for: r) }
    }

    /// iOS has just woken the app: find out where the phone is now, not where it was.
    func refresh(_ why: String) async {
        guard demo == nil, !active, always else { return } // also with the stream: started in the background, it may stop after a few seconds
        let id = UIApplication.shared.beginBackgroundTask()
        let place = await withCheckedContinuation { c in
            asking.append(c)
            if asking.count == 1 {
                question += 1
                let mine = question
                once.requestLocation()
                // an answer lost while iOS kept the app asleep must not block the next questions
                Task {
                    try? await Task.sleep(for: .seconds(12))
                    if question == mine, !asking.isEmpty { answered(manager.location) }
                }
            }
        }
        if let l = place { await send(l.coordinate, l.horizontalAccuracy, l.timestamp, why) }
        #if DEBUG
        if place == nil { Journal.shared.add(why + " no place") }
        #endif
        UIApplication.shared.endBackgroundTask(id)
    }

    private func answered(_ l: CLLocation?) {
        let all = asking
        asking = []
        all.forEach { $0.resume(returning: l) }
    }
}

extension LocationService: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let s = manager.authorizationStatus, who = ObjectIdentifier(manager)
        Task { @MainActor in if who == ObjectIdentifier(self.manager) { apply(s) } }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let l = locations.last else { return }
        let who = ObjectIdentifier(manager)
        Task { @MainActor in
            if who == ObjectIdentifier(once) { return answered(l) }
            if who == ObjectIdentifier(stream) { // iOS may give several at once, each one is a part of the way
                for l in locations { Task { await streamed(l) } }
                return
            }
            await send(l.coordinate, l.horizontalAccuracy, l.timestamp, "moved")
            await refresh("moved, now") // this one is often rough or a few minutes old
        }
    }
    // both managers hear about circles, one is enough
    nonisolated func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        let who = ObjectIdentifier(manager)
        Task { @MainActor in if who == ObjectIdentifier(self.manager) { await refresh("left") } }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didStartMonitoringFor region: CLRegion) { manager.requestState(for: region) }
    /// The phone went on while the circle was being set: iOS never tells about leaving a circle it was not inside.
    nonisolated func locationManager(_ manager: CLLocationManager, didDetermineState state: CLRegionState, for region: CLRegion) {
        let who = ObjectIdentifier(manager)
        Task { @MainActor in if state == .outside, who == ObjectIdentifier(self.manager) { await refresh("already outside") } }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        let c = visit.coordinate, accuracy = visit.horizontalAccuracy
        let at = visit.departureDate == .distantFuture ? Date.now : min(visit.departureDate, .now)
        let known = [visit.arrivalDate, visit.departureDate].filter { $0 != .distantPast && $0 != .distantFuture && $0 <= .now }
        Task { @MainActor in
            let approximate = self.manager.accuracyAuthorization == .reducedAccuracy
            await onVisit?(known.map { Point(lat: c.latitude, lon: c.longitude, accuracy: accuracy, approximate: approximate, capturedAt: $0) })
            await send(c, accuracy, at, "visit")
        }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        let who = ObjectIdentifier(manager)
        Task { @MainActor in if who == ObjectIdentifier(once) { answered(nil) } }
    }
}

/// The battery is told apart from the place: when it changes, and when iOS lets the closed app work for a moment.
@MainActor enum Battery {
    nonisolated static let task = "app.ryadom.battery"

    /// nil in the simulator, it does not know.
    static var now: (level: Int, charging: Bool)? {
        let d = UIDevice.current
        return d.batteryLevel < 0 ? nil : (Int((d.batteryLevel * 100).rounded()), d.batteryState == .charging || d.batteryState == .full)
    }

    static func watch(_ session: Session) {
        UIDevice.current.isBatteryMonitoringEnabled = true
        for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
            Task { for await _ in NotificationCenter.default.notifications(named: name).map({ _ in }) { await tell(session, "battery") } }
        }
    }

    static func tell(_ session: Session, _ why: String) async {
        guard let b = now else { return }
        let id = UIApplication.shared.beginBackgroundTask()
        let result = await session.batteryChanged(b.level, charging: b.charging)
        #if DEBUG
        if result != .skipped { Journal.shared.add(why, result: result) }
        #endif
        UIApplication.shared.endBackgroundTask(id)
    }

    /// iOS decides when, by how often the app is opened. A quarter of an hour is only the earliest moment.
    static func askForTime() {
        let r = BGAppRefreshTaskRequest(identifier: task)
        r.earliestBeginDate = .now.addingTimeInterval(15 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }
}

/// Street names from Apple, a few at a time: Apple limits how often they may be asked.
@MainActor @Observable final class PlaceNames {
    var names: [String: String] = [:]
    @ObservationIgnored private var nextSlot = Date.distantPast

    static func key(_ p: Point) -> String { String(format: "%.3f,%.3f", p.lat, p.lon) } // about 100 metres

    func find(_ p: Point) async {
        let key = Self.key(p)
        guard names[key] == nil else { return }
        let wait = nextSlot.timeIntervalSinceNow
        nextSlot = max(.now, nextSlot).addingTimeInterval(2)
        if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        guard !Task.isCancelled, let mark = try? await CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: p.lat, longitude: p.lon)).first else { return }
        let street = [mark.thoroughfare, mark.subThoroughfare].compactMap { $0 }.joined(separator: ", ")
        names[key] = street.isEmpty ? mark.locality ?? mark.name : street
    }
}
