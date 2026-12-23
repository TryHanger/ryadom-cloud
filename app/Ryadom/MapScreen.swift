import Core
import MapKit
import SwiftUI

extension Point {
    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
}

struct MapScreen: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    @Environment(\.accessibilityReduceMotion) private var calm
    @State private var camera = MapCameraPosition.automatic
    @State private var fitted = false
    @State private var open = true
    @State private var askAlways = false

    @Environment(\.dynamicTypeSize) private var size

    private var slide: AnyTransition { calm ? .opacity : .move(edge: .bottom).combined(with: .opacity) }
    private var chosen: Friend? { session.friends.first { $0.id == app.selected } }

    var body: some View {
        @Bindable var app = app
        NavigationStack(path: $app.path) {
            GeometryReader { g in
                map
                    // not inside the panel, or Apple’s mark would hang in the middle of the map
                    .overlay(alignment: .bottomTrailing) { showMe }
                    .safeAreaInset(edge: .top, spacing: 0) { top }
                    .safeAreaInset(edge: .bottom, spacing: 0) { dock(g.size.height) }
            }
            .look().toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Page.self) { PageView(page: $0) }
        }
        .overlay(alignment: .top) {
            ZStack { if let n = session.notice { NoticeBar(notice: n).transition(.move(edge: .top).combined(with: .opacity)) } }
                .animation(calm ? nil : .snappy, value: session.notice)
        }
        .sheet(item: $app.selling) { Paywall(selling: $0) }
        .task { await app.offer() } // prices may have come before the map, while the permission was asked
        .onChange(of: app.path.isEmpty) { _, empty in if empty { Task { await app.offer() } } }
        .onChange(of: session.friends.count) { Task { await app.offer() } }
        .onChange(of: session.shop == nil) { Task { await app.offer() } }
        .onChange(of: chosen?.location == nil) { _, hidden in if hidden { app.trail = nil } } // the friend stopped sharing
        .onChange(of: app.trail?.points) { _, p in if let p { show(p.map { Point(lat: $0.lat, lon: $0.lon, accuracy: 0, capturedAt: $0.at) }) } else { fit() } }
        .sensoryFeedback(.selection, trigger: app.selected)
        .alert(L("Stay visible when the app is closed"), isPresented: $askAlways) {
            Button(L("Continue")) { app.location.askAlways() }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("Choose “Always” in iPhone settings. Your location updates only when you move, to save battery."))
        }
        .task { app.signedIn(); fitOnce() }
        .onChange(of: session.friends.map(\.id)) { fit() }
        .onChange(of: session.myPoint == nil) { fitOnce() }
        .onChange(of: app.selected) { fit() }
    }

    // MARK: map

    private var map: some View {
        @Bindable var app = app
        // read here: the map does not notice photos that arrive after its pins were drawn
        let photos = session.avatars
        // a tap on a friend chooses them, a tap on the empty map lets go
        return Map(position: $camera, selection: $app.selected) {
            if let trail = app.trail {
                MapPolyline(coordinates: trail.points.map { .init(latitude: $0.lat, longitude: $0.lon) })
                    .stroke(Color.person(trail.friend), style: .init(lineWidth: 5, lineCap: .round, lineJoin: .round))
                if let first = trail.points.first {
                    Annotation(L("Start"), coordinate: .init(latitude: first.lat, longitude: first.lon)) {
                        Text(first.at.formatted(date: .omitted, time: .shortened)).font(.custom("Geologica-SemiBold", fixedSize: 13)).padding(.horizontal, 9).padding(.vertical, 4)
                            .background(Color.card, in: .capsule).overlay { Capsule().strokeBorder(Color.person(trail.friend), lineWidth: 2) }.foregroundStyle(Color.ink)
                    }
                    .annotationTitles(.hidden)
                }
            } else if let me = session.myPoint, let to = chosen?.location {
                // MapKit draws a gradient line in one colour, so the thread is made of short pieces
                ForEach(0..<16, id: \.self) { i in
                    MapPolyline(coordinates: [between(me, to, i), between(me, to, i + 1)])
                        .stroke(Color(UIColor(Color.accent).mixed(with: UIColor(.person(chosen?.id ?? "")), by: CGFloat(i) / 15)), style: .init(lineWidth: 6, lineCap: .round))
                }
            }
            if let p = chosen?.location, p.approximate {
                MapCircle(center: p.coordinate, radius: max(p.accuracy, 300)).foregroundStyle(Color.person(chosen?.id ?? "").opacity(0.18))
            }
            if let me = session.myPoint {
                Annotation(L("You"), coordinate: me.coordinate) { MeDot(on: session.visibility == .visible) }.annotationTitles(.hidden)
            }
            ForEach(session.friends) { f in
                if let p = f.location {
                    Annotation(f.name, coordinate: p.coordinate, anchor: .bottom) {
                        Pin(avatar: Avatar(name: f.name, color: .person(f.id), photo: photos[f.id], size: 44), name: f.name, chosen: app.selected == f.id, faded: app.selected != nil && app.selected != f.id)
                            .accessibilityElement(children: .ignore).accessibilityLabel(f.name).accessibilityAddTraits(.isButton)
                            .accessibilityAction { app.selected = f.id }.accessibilityIdentifier("pin")
                    }
                    .annotationTitles(.hidden).tag(f.id)
                }
            }
        }
        .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .excludingAll))
        .mapControls {}
    }

    private func between(_ a: Point, _ b: Point, _ i: Int) -> CLLocationCoordinate2D {
        let k = Double(i) / 16
        return .init(latitude: a.lat + (b.lat - a.lat) * k, longitude: a.lon + (b.lon - a.lon) * k)
    }

    private func fitOnce() {
        guard !fitted, session.myPoint != nil || session.friends.contains(where: { $0.location != nil }) else { return }
        fitted = session.myPoint != nil
        fit()
    }

    /// Me and the chosen friend, or me and everyone.
    private func fit() {
        var points = (chosen.map { [$0] } ?? session.friends).compactMap(\.location)
        if chosen != nil, points.isEmpty { return }
        if let me = session.myPoint { points.append(me) }
        show(points)
    }

    private func show(_ points: [Point]) {
        guard let first = points.first else { return }
        let lat = points.map(\.lat), lon = points.map(\.lon)
        let spanLat = max(0.006, (lat.max()! - lat.min()!) * 1.9), spanLon = max(0.006, (lon.max()! - lon.min()!) * 1.6)
        let center = points.count == 1 ? first.coordinate : CLLocationCoordinate2D(latitude: (lat.max()! + lat.min()!) / 2 + spanLat * 0.08, longitude: (lon.max()! + lon.min()!) / 2)
        withAnimation(calm ? nil : .smooth) {
            camera = .region(.init(center: center, span: .init(latitudeDelta: min(spanLat, 120), longitudeDelta: min(spanLon, 200))))
        }
    }

    // MARK: controls above the map

    private var top: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                let on = session.visibility == .visible
                AsyncButton {
                    if session.permission != true { app.location.askAlways(); return }
                    let now = session.me?.sharing != true
                    await app.run {
                        try await session.setSharing(now)
                        app.say(now ? L("Friends can see you again") : L("Your location is hidden from everyone"), good: true)
                    }
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: on ? "eye" : "eye.slash").foregroundStyle(on ? Color.live : .ground).contentTransition(.symbolEffect(.replace))
                        Text(on ? L("Friends can see you") : L("You’re hidden"))
                    }
                    .font(.subheadline.weight(.semibold)).padding(.horizontal, 16).frame(minHeight: 48)
                    .foregroundStyle(on ? Color.ink : .ground)
                    .modifier(Pill(on: on))
                }
                .buttonStyle(.press).accessibilityIdentifier("visibility")
                Spacer()
                round("magnifyingglass", L("Search by phone number")) { app.go(.phoneSearch) }.accessibilityIdentifier("phone-search")
                    .overlay(alignment: .topTrailing) {
                        if !session.phoneRequests.isEmpty {
                            Circle().fill(Color.danger).frame(width: 11, height: 11).allowsHitTesting(false)
                        }
                    }
                round("slider.horizontal.3", L("Settings")) { app.go(.settings) }.accessibilityIdentifier("settings")
            }
            if session.visibility == .noPermission {
                note(L("Location is off, so you’re not on the map.")) { Button(L("Turn on")) { app.location.askAlways() }.font(.footnote.weight(.semibold)).underline().frame(minHeight: 32) }
            } else if !session.online {
                note(L("No internet. The map will update when you’re back online.")) { EmptyView() }
            }
        }
        .padding(.horizontal, 16).padding(.top, 8)
    }

    private struct Pill: ViewModifier {
        var on: Bool
        func body(content: Content) -> some View {
            if on { content.floating(.capsule) } else { content.background(Color.ink, in: .capsule) }
        }
    }

    private func note<B: View>(_ text: String, @ViewBuilder button: () -> B) -> some View {
        VStack(alignment: .leading, spacing: 0) { Text(text).font(.footnote); button() }
            .padding(.horizontal, 15).padding(.vertical, 11).foregroundStyle(Color.ground)
            .background(Color.ink, in: .rect(cornerRadius: 17)).padding(.trailing, 62)
    }

    private func round(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 19, weight: .medium)).foregroundStyle(Color.ink).frame(width: 48, height: 48).contentShape(.circle).floating(.circle) }
            .buttonStyle(.press).accessibilityLabel(label)
    }

    private func dock(_ height: CGFloat) -> some View {
        ZStack(alignment: .bottom) {
            if let f = chosen {
                FriendCard(friend: f, center: { if let p = f.location { show([p]) } })
                    .modifier(Pull(down: { app.selected = nil })).id(f.id).transition(slide)
            } else {
                FriendList(open: $open, limit: height * (size.isAccessibilitySize ? 0.5 : 0.4))
                    .modifier(Pull(down: { open = false }, up: { open = true })).transition(slide)
            }
        }
        .animation(calm ? nil : .snappy, value: open)
        .animation(calm ? nil : .snappy, value: app.selected)
        .padding(8)
    }

    private var showMe: some View {
        round("location", L("Show me")) {
            app.selected = nil
            if let me = session.myPoint { show([me]) } else { askAlways = true }
        }
        .padding(.trailing, 16).padding(.bottom, 4)
    }
}

/// The panel follows the finger. A real swipe closes or opens it, a short one springs back.
private struct Pull: ViewModifier {
    var down: () -> Void
    var up: () -> Void = {}
    @GestureState(resetTransaction: Transaction(animation: .snappy)) private var shift: CGFloat = 0

    func body(content: Content) -> some View {
        content.offset(y: shift).gesture(
            DragGesture(minimumDistance: 12, coordinateSpace: .global)
                .updating($shift) { v, shift, _ in shift = v.translation.height > 0 ? v.translation.height * 0.7 : v.translation.height * 0.1 }
                .onEnded { v in
                    let way = v.predictedEndTranslation.height
                    if way > 100 { down() } else if way < -60 { up() }
                })
    }
}

private struct MeDot: View {
    var on: Bool
    var body: some View {
        Circle().fill(on ? Color.accent : .quiet).frame(width: 14, height: 14).padding(4).background(Color.card, in: .circle)
            .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
            .background { if on { Circle().fill(Color.accent.opacity(0.17)).frame(width: 64, height: 64) } }
    }
}

private struct Pin: View {
    var avatar: Avatar
    var name: String
    var chosen: Bool
    var faded: Bool
    @Environment(\.accessibilityReduceMotion) private var calm

    var body: some View {
        VStack(spacing: 2) {
            if !chosen && !faded {
                Text(name).font(.custom("Geologica-SemiBold", fixedSize: 14)).lineLimit(1)
                    .padding(.horizontal, 9).padding(.vertical, 3).background(Color.card, in: .capsule).foregroundStyle(Color.ink)
            }
            Ringed(avatar: avatar, gap: 2.5)
                .background(alignment: .bottom) { Rectangle().fill(avatar.color).frame(width: 14, height: 14).rotationEffect(.degrees(45)).offset(y: 6) }
                .background { if chosen { Circle().fill(avatar.color.opacity(0.22)).padding(-12) } }
                .padding(.bottom, 9)
        }
        .scaleEffect(chosen ? 1.3 : faded ? 0.76 : 1, anchor: .bottom)
        .animation(calm ? nil : .snappy, value: chosen)
    }
}

/// Where a friend is, in words.
struct PlaceText: View {
    @Environment(AppState.self) private var app
    var friend: Friend
    var body: some View {
        if let p = friend.location {
            Text(app.places.names[PlaceNames.key(p)] ?? L("On the map")).task(id: PlaceNames.key(p)) { await app.places.find(p) }
        } else {
            Text(L("Location unavailable"))
        }
    }
}

private struct FriendList: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    @Binding var open: Bool
    var limit: CGFloat
    @State private var height: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        VStack(spacing: 0) {
            Button { open.toggle() } label: { Capsule().fill(Color.hairline).frame(width: 38, height: 5).frame(maxWidth: .infinity, minHeight: 24).contentShape(.rect) }
                .buttonStyle(.press).accessibilityLabel(L("Collapse or expand the list"))
            HStack {
                Text(L("Friends")).title(23)
                Spacer()
                AsyncButton { await app.invite() } label: { Label(L("Invite"), systemImage: "plus").font(.subheadline.weight(.semibold)).padding(.horizontal, 15).frame(minHeight: 44).background(Color.accent, in: .capsule).foregroundStyle(Color.onAccent) }
                    .buttonStyle(.press).accessibilityIdentifier("invite")
            }
            if open {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(session.friends) { row($0) }
                        if session.friends.isEmpty, session.friendsLoaded {
                            VStack(spacing: 14) {
                                ThreadLine(from: session.myAvatar(46), waiting: true)
                                Text(L("No one here yet. Invite your first friend for free.")).foregroundStyle(Color.quiet).multilineTextAlignment(.center)
                            }
                            .padding(.vertical, 14)
                        } else if session.friends.isEmpty {
                            HStack(spacing: 10) { Spinner(); Text(L("Loading friends…")) }.foregroundStyle(Color.quiet).frame(maxWidth: .infinity, minHeight: 66)
                        }
                        Button(L("Enter a friend’s code")) { app.go(.code) }.buttonStyle(.main(.text))
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                }
                .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize).frame(height: min(height, limit))
            }
        }
        .padding(.horizontal, 22).padding(.top, 4).padding(.bottom, 14)
        .panel(.card)
    }

    private func row(_ f: Friend) -> some View {
        Button { app.selected = f.id } label: {
            HStack(spacing: 13) {
                Ringed(avatar: session.avatar(f, 42), gap: 2.5)
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.name).font(.headline)
                    PlaceText(friend: f).font(.subheadline).foregroundStyle(Color.quiet)
                }
                .lineLimit(size.isAccessibilitySize ? 2 : 1).frame(maxWidth: .infinity, alignment: .leading)
                if let p = f.location {
                    VStack(alignment: .trailing, spacing: 3) {
                        if let me = session.myPoint { Text(distanceText(me.distance(to: p))).font(.display(18, .body)).monospacedDigit().lineLimit(1) }
                        BatteryLabel(point: p).font(.footnote)
                    }
                }
            }
            .frame(minHeight: 66).contentShape(.rect)
        }
        .buttonStyle(.press).accessibilityIdentifier("friend")
    }
}

private struct FriendCard: View {
    @Environment(\.dynamicTypeSize) private var size
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    var friend: Friend
    var center: () -> Void

    var body: some View {
        let distance = session.myPoint.flatMap { a in friend.location.map { distanceText(a.distance(to: $0)) } } ?? ""
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(friend.name).title(23)
                    PlaceText(friend: friend)
                    if let p = friend.location { BatteryLabel(point: p).font(.subheadline).padding(.top, 1) }
                    if friend.location?.approximate == true { Text(L("Sharing approximate location")) }
                }
                .foregroundStyle(Color.ink)
                Spacer()
                Button { app.selected = nil } label: { Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44).background(Color.card, in: .circle) }
                    .buttonStyle(.press).accessibilityLabel(L("Close")).accessibilityIdentifier("close")
            }
            ThreadLine(from: session.myAvatar(56), to: session.avatar(friend, 56), middle: distance, waiting: distance.isEmpty, ground: tint)
                .accessibilityHidden(distance.isEmpty).accessibilityElement(children: .ignore).accessibilityLabel(distance)
            // a point grows old by itself, so look at the clock from time to time
            TimelineView(.periodic(from: .now, by: 30)) { t in
                if session.state(of: friend, now: t.date) == .stale, let at = friend.location?.capturedAt {
                    Label(L("Last seen here \(seenText(at))"), systemImage: "clock").font(.subheadline)
                }
            }
            let row = size.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 8))
            row {
                if friend.location == nil {
                    AsyncButton { await ask() } label: { tile("bell", L("Ask to share"), .accent, .onAccent) }
                } else {
                    Button(action: center) { tile("mappin.and.ellipse", L("Show on map"), .accent, .onAccent) }
                }
                if friend.location != nil, session.shop?.has("history") == true {
                    AsyncButton { await app.showTrail(friend.id) } label: { tile("point.topleft.down.to.point.bottomright.curvepath", app.trail == nil ? L("Path") : L("Hide path"), .card, .ink) }.accessibilityIdentifier("history")
                }
                Button { app.go(.manage(friend.id)) } label: { tile("slider.horizontal.3", L("Manage"), .card, .ink) }.accessibilityIdentifier("manage")
            }
            .buttonStyle(.press)
            ServerToggle(title: L("Share my location"), sub: session.visibility == .visible ? "" : L("Right now no one can see you"), isOn: friend.iShare) { on in
                await app.run { try await session.setShare(on, with: friend.id) }
            }
        }
        .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 8)
        .panel(tint)
    }

    private var tint: Color { Color(UIColor(.card).mixed(with: UIColor(.person(friend.id)), by: 0.15)) }

    private func ask() async {
        do { try await session.ask(friend.id); app.say(L("Request sent"), good: true) } catch let e as APIError where e.status == 429 {
            app.say(L("Already asked. Try again in 10 minutes"))
        } catch { app.say(words(for: error)) }
    }

    private func tile(_ icon: String, _ title: String, _ back: Color, _ front: Color) -> some View {
        VStack(alignment: .leading, spacing: 9) { Image(systemName: icon).font(.title3).frame(height: 24); Text(title).font(.callout.weight(.semibold)).lineLimit(size.isAccessibilitySize ? nil : 1).minimumScaleFactor(0.7) }
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading).padding(.horizontal, 13).padding(.vertical, 13)
            .foregroundStyle(front).background(back, in: .rect(cornerRadius: 24))
    }
}

/// "at 14:20" today, "21 December, 14:20" before.
func seenText(_ at: Date) -> String {
    let time = at.formatted(date: .omitted, time: .shortened)
    return Calendar.current.isDateInToday(at) ? L("at \(time)") : at.formatted(.dateTime.day().month(.wide)) + ", " + time
}

private struct NoticeBar: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    @AppStorage("noticeAccepted") private var showAccepted = true
    @AppStorage("noticeAsked") private var showAsked = true
    var notice: Notice

    var body: some View {
        let (id, asked) = switch notice { case .accepted(let id): (id, false); case .asked(let id): (id, true) }
        if let f = session.friends.first(where: { $0.id == id }), asked ? showAsked : showAccepted {
            Button {
                session.notice = nil
                app.home()
                app.selected = id
                if asked { app.go(.manage(id)) }
            } label: {
                HStack(spacing: 12) {
                    session.avatar(f, 44)
                    VStack(alignment: .leading) {
                        Text(asked ? L("\(f.name) asks where you are") : L("Invitation accepted")).font(.headline)
                        Text(asked ? L("Open to decide") : L("\(f.name) is on your map")).font(.subheadline).foregroundStyle(Color.quiet)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(13).background(Color.card, in: .rect(cornerRadius: 23)).shadow(color: .black.opacity(0.2), radius: 11, y: 6)
            }
            .buttonStyle(.press).padding(.horizontal, 16).padding(.top, 66) // the buttons above stay free
            .highPriorityGesture(DragGesture(minimumDistance: 10).onEnded { if $0.translation.height < -10 { session.notice = nil } })
            .sensoryFeedback(.success, trigger: notice, condition: { _, _ in true })
            .task(id: notice) { try? await Task.sleep(for: .seconds(6)); if !Task.isCancelled { session.notice = nil } }
        }
    }
}
