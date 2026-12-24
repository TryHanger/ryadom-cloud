import Core
import SwiftUI

@main struct RyadomApp: App {
    @State private var app = AppState()
    @Environment(\.scenePhase) private var scene
    @AppStorage("appearance") private var appearance = "system"

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
                .environment(app.session)
                .tint(.accent)
                .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
        }
        .onChange(of: scene, initial: true) { _, now in app.sceneChanged(active: now == .active) }
        .backgroundTask(.appRefresh(Battery.task)) { [app] in
            await Battery.askForTime() // the next time
            await Battery.tell(app.session, "refresh")
            await app.location.refresh("refresh")
        }
    }
}

/// Everything that opens over the map, one after another, so that the system swipe back works everywhere.
enum Page: Hashable {
    case settings, profile, notices, premium, blocked, journal, invite(Invite), code, incoming(Incoming), manage(String)
    case phoneSearch, phoneFound(Found), myNumber
}

/// Why the purchase screen is open. `auto`: it opened by itself.
struct Selling: Identifiable, Equatable { var trigger: String, auto = false; var id: String { trigger } }

/// What is open on screen. The data itself lives in `Session`.
@MainActor @Observable final class AppState {
    let session: Session
    let location = LocationService()
    let places = PlaceNames()
    private let motion = MotionSensor()
    var path: [Page] = []
    var selling: Selling?
    /// The friend's path drawn on the map.
    var trail: (friend: String, day: DayPath)? { didSet { if trail == nil { step = nil } } }
    /// The line of the day the friend's path is shown at: when it began.
    var step: Date?
    var selected: String? { didSet { if trail != nil, trail?.friend != selected { trail = nil } } }
    var toast: String?
    /// Counters that the phone answers with a light tap.
    private(set) var done = 0
    private(set) var failed = 0
    @ObservationIgnored private var toastTimer: Task<Void, Never>?
    @ObservationIgnored private var active = false

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true // before the first point
        #if DEBUG
        if Demo.isOn {
            session = Session(transport: Demo.Server(), vault: Demo.Memory(), trail: Demo.Memory())
            places.names = Demo.places
            location.demo = Demo.me
        } else {
            session = Session(transport: Network(), vault: Keychain(), trail: ProtectedFile(), install: Self.install)
        }
        #else
        session = Session(transport: Network(), vault: Keychain(), trail: ProtectedFile(), install: Self.install)
        #endif
        session.market = (Locale.current.region?.identifier ?? "", Bundle.main.preferredLocalizations.first == "ru" ? "ru" : "en")
        location.onPoint = { [session] p in await session.moved(to: p) }
        location.isSharing = { [session] in session.me?.sharing }
        location.onVisit = { [session] points in await session.visited(points) }
        location.onRest = { [session] in await session.tellMoves() }
        session.moves = { [motion] from, to in await motion.moves(from: from, to: to) }
        location.onPermission = { [session] ok in await session.setPermission(ok) }
        #if DEBUG
        if !Demo.isOn { Journal.shared.add("start") }
        #endif
        Battery.watch(session)
        location.start() // also when iOS wakes the app in the background
        Task {
            await session.start()
            if active { session.activate() }
        }
    }

    func sceneChanged(active now: Bool) {
        active = now
        if now {
            session.activate()
            session.track("app_open")
            Task { if session.phase == .signedIn { try? await session.loadMe() }; await session.loadShop(); await offer() }
        } else { session.deactivate(); Battery.askForTime() }
        location.setActive(now)
    }

    func signedIn() {
        if active { session.activate() }
        Task { if await run({ try await self.session.openSaved() }) { showIncoming() } }
    }

    func go(_ p: Page) { if path.last != p { path.append(p) } }
    func home() { path = []; selling = nil }

    /// A random number for counting steps. Deleted together with the app.
    private static var install: String {
        if let old = UserDefaults.standard.string(forKey: "install") { return old }
        let new = UUID().uuidString
        UserDefaults.standard.set(new, forKey: "install")
        return new
    }

    /// A function from the list that is not made yet.
    func more(_ key: String) { if session.me?.premium == true { say(L("Coming soon")) } else { sell(key) } }

    func sell(_ trigger: String) { selling = Selling(trigger: trigger) }

    /// Opens the purchase screen by itself if the rules allow it and the person is not in the middle of something.
    func offer() async {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if Demo.isOn ? !args.contains("-offers") : args.contains("-noOffers") { return }
        #endif
        guard session.offer() != nil else { return }
        try? await Task.sleep(for: .seconds(3)) // first the map, then the offer
        guard active, !Task.isCancelled, path.isEmpty, selling == nil, trail == nil, !location.undecided, session.notice == nil, let t = session.offer() else { return }
        selling = Selling(trigger: t, auto: true)
    }

    /// Premium: draws the path. Otherwise: shows what it is.
    func showTrail(_ id: String) async {
        if trail != nil { trail = nil; return }
        await run {
            switch try await self.session.path(of: id) {
            case .paywall: self.sell("history")
            case .path(let p) where p.day.isEmpty: self.say(L("No path yet. It appears when your friend moves"))
            case .path(let p): if self.selected == id { self.trail = (id, p) }
            }
        }
    }

    /// While the path is open, it follows the friend.
    func followTrail() async {
        guard let id = trail?.friend else { return }
        func latest() -> Date? { session.friends.first { $0.id == id }?.location?.capturedAt }
        var seen = latest()
        while true {
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, trail?.friend == id else { return }
            let now = latest()
            guard now != seen, let answer = try? await session.path(of: id), trail?.friend == id else { continue }
            seen = now
            switch answer {
            case .path(let p) where !p.day.isEmpty: trail = (id, p)
            default: trail = nil
            }
        }
    }

    /// "On foot" or "by car" needs the motion sensor. Asked when the map is already in use, not together with the question about location.
    /// The friends load after the map has appeared, so it is not enough to look once.
    var canAskMotion: Bool { location.status == .authorizedAlways && session.me?.sharing == true && !session.friends.isEmpty && path.isEmpty && selling == nil }

    func askMotion() async {
        guard canAskMotion else { return }
        try? await Task.sleep(for: .seconds(4))
        guard active, !Task.isCancelled, canAskMotion else { return }
        await motion.ask()
    }

    func showIncoming() {
        guard let i = session.incoming else { return }
        session.incoming = nil // the page keeps its own copy, so the same code can be opened again after going back
        go(.incoming(i))
    }

    func say(_ text: String, good: Bool = false) {
        if good { done += 1 }
        toastTimer?.cancel()
        withAnimation { toast = text }
        AccessibilityNotification.Announcement(text).post()
        toastTimer = Task {
            try? await Task.sleep(for: .seconds(2.4))
            if !Task.isCancelled { withAnimation { toast = nil } }
        }
    }

    /// Runs an action and explains a failure in plain words.
    @discardableResult func run(_ work: () async throws -> Void) async -> Bool {
        do { try await work(); return true } catch {
            failed += 1
            say(words(for: error))
            return false
        }
    }

    func restore() async {
        guard session.phase == .signedIn else { say(L("Sign in first, then restore")); return }
        await run { try await session.loadMe(); say(session.me?.premium == true ? L("Premium is on") : L("No purchases found"), good: session.me?.premium == true) }
    }

    func invite() async {
        await run {
            switch try await self.session.myInvite() {
            case .code(let i): self.selling = nil; self.go(.invite(i))
            case .paywall: self.sell("friend_limit")
            case .tooManyFriends: self.say(L("Friend limit reached"))
            }
        }
    }
}

func words(for error: any Error) -> String {
    guard let e = error as? APIError else { return L("No connection to the server") }
    return switch e.code {
    case "bad_code": L("This code is wrong or already used")
    case "wrong_code": L("Wrong code")
    case "inviter_limit": L("Your friend has no invitations left")
    case "already_friends": L("You’re already friends")
    case "too_many_requests": L("Too often. Wait a little")
    case "too_many_friends": L("Friend limit reached")
    case "bad_phone": L("Enter the full number")
    case "phone_taken": L("This number belongs to another account")
    case "bad_name": L("Enter a name")
    case "bad_email": L("Check the email")
    case "bad_image": L("This photo can’t be used")
    default: L("That didn’t work. Try again")
    }
}

/// Every text of the app goes through here, so tools/strings.py can check that it is translated.
func L(_ key: String.LocalizationValue) -> String { String(localized: key) }

struct RootView: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session

    var body: some View {
        ZStack {
            Color.ground.ignoresSafeArea()
            switch session.phase {
            case .starting: Splash()
            case .signedOut: Welcome()
            case .signedIn:
                if session.me?.name.isEmpty == true { NameScreen() }
                else if app.location.undecided { PermissionScreen() }
                else { MapScreen() }
            }
        }
        .foregroundStyle(Color.ink)
        .animation(.smooth, value: session.phase)
        .overlay(alignment: .top) { Toast() }
        .sensoryFeedback(.success, trigger: app.done)
        .sensoryFeedback(.error, trigger: app.failed)
        .onChange(of: session.phase) { _, now in
            if now == .signedOut { app.home(); app.selected = nil }
        }
    }
}

struct Toast: View {
    @Environment(AppState.self) private var app
    var body: some View {
        if let t = app.toast {
            // under the buttons, never over them
            Text(t).font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(Color.ink, in: .rect(cornerRadius: 22)).foregroundStyle(Color.ground)
                .padding(.horizontal, 24).padding(.top, 66)
                .transition(.move(edge: .top).combined(with: .opacity))
                .allowsHitTesting(false)
        }
    }
}
