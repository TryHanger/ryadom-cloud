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
    /// The card of the friend whose path is open, folded to a strip: the map is free.
    @State private var low = false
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
        .modifier(WayWatch(hidden: chosen?.location == nil, show: showWay, back: fit))
        .sensoryFeedback(.selection, trigger: app.selected)
        .alert(L("Stay visible when the app is closed"), isPresented: $askAlways) {
            Button(L("Continue")) { app.location.askAlways() }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("Choose “Always” in iPhone settings. Your location updates only when you move, to save battery."))
        }
        .task { app.signedIn(); fitOnce() }
        .onChange(of: session.me?.premium == true, initial: true) { // the payment may reach the account after the map is open
            if session.me?.premium == true, session.savedPhone != nil { app.go(.phoneSearch) }
        }
        .onChange(of: session.friends.map(\.id)) { fit() }
        .onChange(of: session.myPoint == nil) { fitOnce() }
        .onChange(of: app.selected) { fit() }
        .onChange(of: app.trail?.friend) { low = false }
    }

    /// While a path is open, a tap on the empty map does not close it: people move the map with the same finger.
    private var picked: Binding<String?> {
        Binding(get: { app.selected }, set: { if $0 != nil || app.trail == nil { app.selected = $0 } })
    }

    // MARK: map

    private var map: some View {
        // read here: the map does not notice what arrives after its pins were drawn, and the environment does not reach into them
        let photos = session.avatars, places = app.places.names
        // a tap on a friend chooses them, a tap on the empty map lets go
        return Map(position: $camera, selection: picked) {
            if let trail = app.trail {
                WayOnMap(day: trail.day, color: .person(trail.friend), step: app.step, places: places)
            } else if let me = session.myPoint, let to = chosen?.location {
                // dots mean distance, a solid line is only for a way that was really passed
                MapPolyline(coordinates: [me.coordinate, to.coordinate])
                    .stroke(Color.person(chosen?.id ?? ""), style: .init(lineWidth: 4, lineCap: .round, dash: [0.1, 9]))
            }
            if let p = chosen?.location, p.approximate {
                MapCircle(center: p.coordinate, radius: max(p.accuracy, 300)).foregroundStyle(Color.person(chosen?.id ?? "").opacity(0.18))
            }
            if let me = session.myPoint {
                Annotation(L("You"), coordinate: me.coordinate) { MeDot(on: session.visibility == .visible) }.annotationTitles(.hidden)
            }
            if session.friendsLoaded, session.friends.isEmpty, let me = session.myPoint {
                ForEach([(0.0011, -0.0016), (0.0014, 0.0017)], id: \.0) { up, right in // empty places next to me
                    Annotation(L("Invite"), coordinate: .init(latitude: me.lat + up, longitude: me.lon + right / max(0.2, cos(me.lat * .pi / 180)))) {
                        AsyncButton { await app.invite() } label: {
                            Image(systemName: "plus").font(.title3.weight(.semibold)).foregroundStyle(Color.accent).frame(width: 54, height: 54).background(Color.card.opacity(0.85), in: .circle)
                                .overlay { Circle().strokeBorder(Color.accent, style: .init(lineWidth: 3, dash: [7, 6])) }
                        }
                        .buttonStyle(.press).accessibilityLabel(L("Invite"))
                    }
                    .annotationTitles(.hidden)
                }
            }
            ForEach(session.friends) { f in
                if let p = f.location, app.trail == nil || app.trail?.friend == f.id { // others would cover the way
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

    private func fitOnce() {
        guard !fitted, session.myPoint != nil || session.friends.contains(where: { $0.location != nil }) else { return }
        fitted = session.myPoint != nil
        fit()
    }

    /// The chosen line of the day, or the whole day.
    private func showWay() {
        guard let day = app.trail?.day else { return }
        let points = app.step.flatMap { s in day.day.firstIndex { $0.from == s } }.map(day.line) ?? day.points
        show(points.map { Point(lat: $0.lat, lon: $0.lon, accuracy: 0, capturedAt: $0.at) })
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
            HStack(spacing: 10) {
                Button { app.go(.phoneSearch) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").font(.system(size: 18, weight: .semibold))
                        Text(L("Search by number")).font(.headline).lineLimit(1).minimumScaleFactor(0.7).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .foregroundStyle(Color.ink).padding(.horizontal, 18).frame(minHeight: 50).contentShape(.capsule).floating(.capsule)
                }
                .buttonStyle(.press).accessibilityIdentifier("phone-search")
                .overlay(alignment: .topTrailing) {
                    if !session.phoneRequests.isEmpty { Circle().fill(Color.danger).frame(width: 12, height: 12).offset(x: -10, y: 2).allowsHitTesting(false).accessibilityHidden(true) }
                }
                round("slider.horizontal.3", L("Settings")) { app.go(.settings) }.accessibilityIdentifier("settings")
            }
            if chosen == nil {
                let row = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
                row {
                    visibility
                    if !size.isAccessibilitySize { Spacer(minLength: 0) }
                    if session.me?.premium == false, session.offlineSince == nil { // nothing can be bought without the network
                        Button { app.sell("settings") } label: {
                            Label { Text(verbatim: "Premium") } icon: { Image(systemName: "star.fill").imageScale(.small) }
                                .font(.subheadline.weight(.semibold)).lineLimit(1).padding(.horizontal, 15).frame(minHeight: 44)
                                .foregroundStyle(Color.night).background(Color.lemon, in: .capsule).shadow(color: .night.opacity(0.18), radius: 9, y: 4)
                        }
                        .buttonStyle(.press).accessibilityIdentifier("premium")
                    }
                }
            }
            if session.visibility == .noPermission {
                StatusCard(icon: "location.slash", title: L("Location is off"), text: L("Friends can’t see you. You can still see them.")) {
                    Button(L("Turn on")) { app.location.askAlways() }
                }
            } else if let since = session.offlineSince {
                StatusCard(icon: "wifi.slash", title: L("No internet"), text: L("Showing locations as of \(clock(since)). We’ll update when you’re back online.")) {
                    AsyncButton(L("Try again")) { if await app.run({ try await session.loadFriends() }) { session.deactivate(); session.activate() } }
                }
            }
        }
        .padding(.horizontal, 16).padding(.top, 8)
        .animation(calm ? nil : .snappy, value: app.selected)
    }

    private var visibility: some View {
        let on = session.visibility == .visible
        return AsyncButton {
            if session.permission != true { app.location.askAlways(); return }
            let now = session.me?.sharing != true
            await app.run {
                try await session.setSharing(now)
                app.say(now ? L("Friends can see you again") : L("Your location is hidden from everyone"), good: true)
            }
        } label: {
            HStack(spacing: 8) {
                if on, session.offlineSince != nil, let at = session.sentAt {
                    Image(systemName: "clock"); Text(L("Friends see you as of \(clock(at))"))
                } else {
                    Image(systemName: on ? "eye" : "eye.slash").foregroundStyle(on ? Color.live : .ground).contentTransition(.symbolEffect(.replace))
                    Text(on ? L("Friends can see you") : L("You’re hidden"))
                }
            }
            .font(.subheadline.weight(.semibold)).lineLimit(size.isAccessibilitySize ? 2 : 1).padding(.horizontal, 15).frame(minHeight: 44)
            .foregroundStyle(on ? Color.ink : .ground)
            .modifier(Pill(on: on))
        }
        .buttonStyle(.press).accessibilityIdentifier("visibility")
    }

    private struct Pill: ViewModifier {
        var on: Bool
        func body(content: Content) -> some View {
            if on { content.floating(.capsule) } else { content.background(Color.ink, in: .capsule) }
        }
    }

    private func round(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 19, weight: .medium)).foregroundStyle(Color.ink).frame(width: 50, height: 50).contentShape(.circle).floating(.circle) }
            .buttonStyle(.press).accessibilityLabel(label)
    }

    private func dock(_ height: CGFloat) -> some View {
        ZStack(alignment: .bottom) {
            if let f = chosen {
                FriendCard(friend: f, low: $low, limit: max(120, min(height * 0.33, height - 480)), center: { if let p = f.location { show([p]) } })
                    .modifier(Pull(down: { if app.trail == nil { app.selected = nil } else { low = true } }, up: { low = false })).id(f.id).transition(slide)
            } else {
                FriendList(open: $open, limit: height * (size.isAccessibilitySize ? 0.5 : 0.4))
                    .modifier(Pull(down: { open = false }, up: { open = true })).transition(slide)
            }
        }
        .animation(calm ? nil : .snappy, value: open)
        .animation(calm ? nil : .snappy, value: low)
        .animation(calm ? nil : .snappy, value: app.selected)
        .padding(8)
    }

    private var showMe: some View {
        round("location", L("Show me")) {
            if app.trail == nil { app.selected = nil }
            if let me = session.myPoint { show([me]) } else { askAlways = true }
        }
        .padding(.trailing, 16).padding(.bottom, 4)
    }
}

/// The friend's path stays fresh, and the map shows the part that was chosen.
private struct WayWatch: ViewModifier {
    @Environment(AppState.self) private var app
    var hidden: Bool
    var show: () -> Void
    var back: () -> Void

    private var stays: [Point] { (app.trail?.day.day ?? []).filter { $0.kind == .stay }.map(\.place) }

    func body(content: Content) -> some View {
        content
            .onChange(of: hidden) { _, now in if now { app.trail = nil } } // the friend stopped sharing
            .onChange(of: app.trail?.friend) { _, id in if id != nil { show() } else { back() } }
            .onChange(of: app.step) { show() }
            .task(id: app.trail?.friend) { await app.followTrail() }
            .task(id: stays.map(PlaceNames.key)) { for p in stays { await app.places.find(p) } }
            .task(id: app.location.status) { await app.askMotion() }
    }
}

private struct WayOnMap: MapContent {
    var day: DayPath
    var color: Color
    var step: Date?
    var places: [String: String]

    var body: some MapContent {
        ForEach(day.day.indices, id: \.self) { i in line(i) }
        ForEach(day.day.indices, id: \.self) { i in mark(i) }
        if let first = day.day.first, first.kind != .stay, let start = day.line(0).first {
            Annotation(L("Start"), coordinate: place(start), anchor: .bottom) { WayMark(time: clock(first.from), place: L("Start"), color: color) }.annotationTitles(.hidden)
        }
    }

    private func place(_ p: PathPoint) -> CLLocationCoordinate2D { .init(latitude: p.lat, longitude: p.lon) }
    private func on(_ i: Int) -> Bool { step == day.day[i].from }

    @MapContentBuilder private func line(_ i: Int) -> some MapContent {
        let kind = day.day[i].kind, way = day.line(i).map(place), ink = on(i) ? Color.accent : color
        if kind == .way {
            MapPolyline(coordinates: way).stroke(.white, style: StrokeStyle(lineWidth: on(i) ? 14 : 11, lineCap: .round, lineJoin: .round))
            MapPolyline(coordinates: way).stroke(ink, style: StrokeStyle(lineWidth: on(i) ? 8 : 6, lineCap: .round, lineJoin: .round))
        } else if kind == .gap { // nobody knows which way it was
            MapPolyline(coordinates: way).stroke(ink, style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [0.1, 10]))
        }
    }

    @MapContentBuilder private func mark(_ i: Int) -> some MapContent {
        let leg = day.day[i]
        if leg.kind == .stay, let to = leg.to { // at the last one stands the friend
            let time = i == 0 ? L("Until \(clock(to))") : clock(leg.from) + "–" + clock(to)
            Annotation(time, coordinate: leg.place.coordinate, anchor: .bottom) {
                WayMark(time: time, place: places[PlaceNames.key(leg.place)] ?? "", color: on(i) ? .accent : color)
            }
            .annotationTitles(.hidden)
        }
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

extension Leg { var place: Point { Point(lat: lat, lon: lon, accuracy: 0, capturedAt: from) } }

func clock(_ at: Date) -> String { at.formatted(date: .omitted, time: .shortened) }

/// How fresh the point is. Not on the map, only in the list and in the card.
private struct Fresh: View {
    @Environment(Session.self) private var session
    var friend: Friend
    var card = false
    var body: some View {
        if let at = friend.location?.capturedAt {
            // a point grows old by itself, so look at the clock from time to time
            TimelineView(.periodic(from: .now, by: 30)) { t in
                let old = session.state(of: friend, now: t.date) == .stale, now = !old && session.offlineSince == nil && t.date.timeIntervalSince(at) < 180
                let ago = at.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
                let words = old ? card ? L("Last seen here \(seenText(at))") : seenText(at) : session.offlineSince != nil ? L("As of \(clock(at))") : now ? L("Now") : card ? L("Updated \(ago)") : ago
                if card {
                    HStack(spacing: 6) { Circle().fill(now ? Color.live : .quiet).frame(width: 8, height: 8); Text(words) }.accessibilityElement(children: .combine).accessibilityIdentifier("fresh")
                } else { Text(words).foregroundStyle(now ? Color.live : .quiet) }
            }
        }
    }
}

/// A dot on the way with its time and place above.
private struct WayMark: View {
    var time: String
    var place: String
    var color: Color
    var body: some View {
        VStack(spacing: 3) {
            VStack(spacing: 0) {
                Text(time).font(.system(size: 13, weight: .bold)).foregroundStyle(Color.ink)
                if !place.isEmpty { Text(place).font(.system(size: 11.5)).foregroundStyle(Color.quiet) }
            }
            .lineLimit(1).frame(maxWidth: 130).fixedSize().padding(.horizontal, 10).padding(.vertical, 4)
            .background(Color.card.shadow(.drop(color: .night.opacity(0.2), radius: 4, y: 2)), in: .rect(cornerRadius: 12))
            Circle().fill(.white).frame(width: 10, height: 10).padding(4).background(color, in: .circle)
        }
        .offset(y: 9) // the dot, not its lower edge, is the place
        .accessibilityElement(children: .combine)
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
            if session.friends.isEmpty, session.friendsLoaded { first } else { list }
        }
        .padding(.horizontal, 22).padding(.top, 4).padding(.bottom, 14)
        .panel(.card)
    }

    @ViewBuilder private var first: some View {
        Text(L("Who’s first?")).title(26).frame(maxWidth: .infinity, alignment: .leading)
        if open {
            let columns = size.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
            columns {
                AsyncButton { await app.invite() } label: { way("square.and.arrow.up", L("Send an invitation"), premium: false) }.accessibilityIdentifier("invite")
                Button { app.go(.phoneSearch) } label: { way("magnifyingglass", L("Find by phone number"), premium: session.me?.premium != true) }.accessibilityIdentifier("first-search")
            }
            .buttonStyle(.press).padding(.top, 12)
            Button(L("I have a friend’s code")) { app.go(.code) }.buttonStyle(.main(.text)).padding(.top, 4)
        }
    }

    private func way(_ icon: String, _ title: String, premium: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) { Image(systemName: icon).font(.system(size: 21, weight: .semibold)).foregroundStyle(Color.accent).frame(height: 28); Spacer(minLength: 0); if premium { PremiumTag() } }
            Text(title).font(.callout.weight(.semibold)).multilineTextAlignment(.leading).frame(maxWidth: .infinity, minHeight: 42, alignment: .bottomLeading)
        }
        .padding(15).foregroundStyle(Color.ink).background(Color.accentSoft, in: .rect(cornerRadius: 24))
    }

    @ViewBuilder private var list: some View {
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
                    if session.friends.isEmpty { HStack(spacing: 10) { Spinner(); Text(L("Loading friends…")) }.foregroundStyle(Color.quiet).frame(maxWidth: .infinity, minHeight: 66) }
                    Button(L("Enter a friend’s code")) { app.go(.code) }.buttonStyle(.main(.text))
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize).frame(height: min(height, limit))
        }
    }

    private func row(_ f: Friend) -> some View {
        Button { app.selected = f.id } label: {
            HStack(spacing: 13) {
                Ringed(avatar: session.avatar(f, 42), gap: 2.5)
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.name).font(.headline)
                    let line = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
                    line {
                        if f.location != nil { Fresh(friend: f).layoutPriority(1); if !size.isAccessibilitySize { Text(verbatim: " · ").layoutPriority(1) } }
                        PlaceText(friend: f)
                    }
                    .font(.subheadline).foregroundStyle(Color.quiet)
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
    @Binding var low: Bool
    var limit: CGFloat
    var center: () -> Void

    var body: some View {
        let distance = session.myPoint.flatMap { a in friend.location.map { distanceText(a.distance(to: $0)) } } ?? ""
        let shown = app.trail != nil
        VStack(alignment: .leading, spacing: 12) {
            if shown {
                Button { low.toggle() } label: { Capsule().fill(Color.ink.opacity(0.22)).frame(width: 38, height: 5).frame(maxWidth: .infinity, minHeight: 24).contentShape(.rect) }
                    .buttonStyle(.press).accessibilityLabel(L("Collapse or expand the list")).accessibilityIdentifier("fold").padding(.top, -14).padding(.bottom, -10)
            }
            if shown, low { strip } else { full(shown, distance) }
        }
        .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 8)
        .panel(tint)
    }

    private var cross: some View {
        Button { app.selected = nil } label: { Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44).background(Color.card, in: .circle) }
            .buttonStyle(.press).accessibilityLabel(L("Close")).accessibilityIdentifier("close")
    }

    /// Only who it is. A tap or a swipe up brings the day back.
    private var strip: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Button { low = false } label: {
                    HStack(spacing: 12) {
                        session.avatar(friend, 40)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(friend.name).font(.headline)
                            PlaceText(friend: friend).font(.subheadline).foregroundStyle(Color.quiet)
                        }
                        .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .foregroundStyle(Color.ink).contentShape(.rect)
                }
                .buttonStyle(.press).accessibilityIdentifier("strip")
                cross
            }
            if let day = app.trail?.day, day.day.contains(where: { $0.road != nil }) { roadsCredit } // the line is still on the map
        }
        .padding(.bottom, 6)
    }

    @ViewBuilder private func full(_ shown: Bool, _ distance: String) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text(friend.name).title(23)
                PlaceText(friend: friend)
                HStack(spacing: 14) {
                    Fresh(friend: friend, card: true).layoutPriority(1)
                    if let p = friend.location { BatteryLabel(point: p) }
                }
                .font(.subheadline)
                if friend.location?.approximate == true { Text(L("Sharing approximate location")).font(.subheadline) }
            }
            .foregroundStyle(Color.ink).layoutPriority(1)
            Spacer(minLength: 0)
            cross
        }
        if !shown { // the way needs the room on the map
            ThreadLine(from: session.myAvatar(52), to: session.avatar(friend, 52), middle: distance, waiting: distance.isEmpty, ground: tint)
                .accessibilityHidden(distance.isEmpty).accessibilityElement(children: .ignore).accessibilityLabel(distance)
        }
        if friend.location != nil, session.shop?.has("history") == true { history(shown) }
        if let day = app.trail?.day {
            VStack(alignment: .leading, spacing: 4) {
                if day.day.contains(where: { $0.road != nil }) { roadsCredit }
                DayList(friend: friend, day: day, limit: limit)
            }
        } else { controls }
    }

    /// The licence of the street data asks for it next to the line.
    @ViewBuilder private var roadsCredit: some View {
        if let url = URL(string: "https://www.openstreetmap.org/copyright") {
            Link(destination: url) { Text(L("Roads © OpenStreetMap")).font(.caption2).foregroundStyle(Color.quiet).contentShape(.rect) }
                .padding(.horizontal, 10).accessibilityIdentifier("roads-credit")
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            let row = size.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 8))
            row {
                if friend.location == nil {
                    AsyncButton { await ask() } label: { small("bell", L("Ask to share"), .accent, .onAccent) }
                } else {
                    Button(action: center) { small("mappin.and.ellipse", L("Show on map"), .card, .ink) }
                }
                Button { app.go(.manage(friend.id)) } label: { small("slider.horizontal.3", L("Manage"), .card, .ink) }.accessibilityIdentifier("manage")
            }
            .buttonStyle(.press)
            ServerToggle(title: L("Share my location"), sub: session.visibility == .visible ? "" : L("Right now no one can see you"), isOn: friend.iShare) { on in
                await app.run { try await session.setShare(on, with: friend.id) }
            }
        }
    }

    private func history(_ shown: Bool) -> some View {
        AsyncButton { await app.showTrail(friend.id) } label: {
            HStack(spacing: 13) {
                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath").font(.system(size: 19, weight: .semibold)).foregroundStyle(.white).frame(width: 46, height: 46).background(Color.person(friend.id), in: .rect(cornerRadius: 15))
                VStack(alignment: .leading, spacing: 1) {
                    Text(shown ? L("Hide path") : L("Path")).font(.headline)
                    Text(L("Last 24 hours")).font(.subheadline).foregroundStyle(Color.quiet)
                    if size.isAccessibilitySize, session.me?.premium != true { PremiumTag() }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if session.me?.premium != true { if !size.isAccessibilitySize { PremiumTag() } } else if !shown { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Color.quiet) }
            }
            .multilineTextAlignment(.leading).padding(9).padding(.trailing, 6).background(Color.card, in: .rect(cornerRadius: 24)).contentShape(.rect)
        }
        .buttonStyle(.press).accessibilityIdentifier("history")
    }

    private var tint: Color { Color(UIColor(.card).mixed(with: UIColor(.person(friend.id)), by: 0.15)) }

    private func ask() async {
        do { try await session.ask(friend.id); app.say(L("Request sent"), good: true) } catch let e as APIError where e.status == 429 {
            app.say(L("Already asked. Try again in 10 minutes"))
        } catch { app.say(words(for: error)) }
    }

    private func small(_ icon: String, _ title: String, _ back: Color, _ front: Color) -> some View {
        Label(title, systemImage: icon).font(.callout.weight(.semibold)).lineLimit(size.isAccessibilitySize ? nil : 1).minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity, minHeight: 50).padding(.horizontal, 10)
            .foregroundStyle(front).background(back, in: .rect(cornerRadius: 22))
    }
}

/// The day in words. A tap shows that part on the map, one more tap shows the whole day again.
private struct DayList: View {
    @Environment(\.dynamicTypeSize) private var size
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    var friend: Friend
    var day: DayPath
    var limit: CGFloat
    @State private var height: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(day.day.indices, id: \.self) { i in
                    if let title = date(i) { Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.quiet).padding(.horizontal, 10).padding(.top, 6) }
                    row(i)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .defaultScrollAnchor(.bottom) // the latest is what people look for
        .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize).frame(height: min(height, limit)).padding(.bottom, 6)
    }

    private func row(_ i: Int) -> some View {
        let leg = day.day[i], on = app.step == leg.from
        let line = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 11))
        return Button { app.step = on ? nil : leg.from } label: {
            line {
                Image(systemName: icon(leg)).font(.system(size: 17, weight: .semibold)).foregroundStyle(leg.kind == .gap ? Color.quiet : .person(friend.id)).frame(width: 26).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title(leg)).font(.callout.weight(leg.kind == .stay ? .semibold : .regular))
                    TimelineView(.periodic(from: .now, by: 30)) { t in Text(about(leg, now: t.date)).font(.subheadline).foregroundStyle(Color.quiet) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(time(i)).font(.subheadline).monospacedDigit().foregroundStyle(Color.quiet).layoutPriority(1)
            }
            .multilineTextAlignment(.leading).padding(.horizontal, 10).padding(.vertical, 7).frame(minHeight: 48)
            .background(on ? Color.card : .clear, in: .rect(cornerRadius: 16)).contentShape(.rect)
        }
        .buttonStyle(.press).accessibilityIdentifier("leg-\(leg.kind.rawValue)").accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Only if the day began yesterday.
    private func date(_ i: Int) -> String? {
        let c = Calendar.current, from = day.day[i].from
        guard let first = day.day.first, !c.isDateInToday(first.from), i == 0 || !c.isDate(from, inSameDayAs: day.day[i - 1].from) else { return nil }
        return c.isDateInToday(from) ? L("Today") : L("Yesterday")
    }

    private func icon(_ leg: Leg) -> String {
        switch (leg.kind, leg.move) {
        case (.stay, _): "mappin.circle.fill"
        case (.gap, _): "ellipsis"
        case (.way, .walk): "figure.walk"
        case (.way, .bike): "bicycle"
        case (.way, .car): "car.fill"
        case (.way, nil): "point.topleft.down.to.point.bottomright.curvepath"
        }
    }

    private func title(_ leg: Leg) -> String {
        switch (leg.kind, leg.move) {
        case (.stay, _): app.places.names[PlaceNames.key(leg.place)] ?? L("On the map")
        case (.gap, _): L("No data")
        case (.way, .walk): L("On foot")
        case (.way, .bike): L("By bike")
        case (.way, .car): L("By car")
        case (.way, nil): L("On the way")
        }
    }

    private func time(_ i: Int) -> String {
        let leg = day.day[i]
        guard let to = leg.to else { return clock(leg.from) }
        return i == 0 && leg.kind == .stay ? L("Until \(clock(to))") : clock(leg.from) + "–" + clock(to)
    }

    private func about(_ leg: Leg, now: Date) -> String {
        if let to = leg.to {
            let time = lasting(to.timeIntervalSince(leg.from))
            return leg.kind == .way ? time + " · " + distanceText(leg.metres) : time
        }
        // a silent phone does not prove that the person is still there
        if let p = friend.location, session.state(of: friend, now: now) == .stale { return L("Last seen here \(seenText(p.capturedAt))") }
        let time = lasting(now.timeIntervalSince(leg.from))
        return L("Here for \(time)")
    }

    private func lasting(_ s: TimeInterval) -> String {
        Duration.seconds(max(60, (s / 60).rounded() * 60)).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }
}

/// "at 14:20" today, "21 December, 14:20" before.
func seenText(_ at: Date) -> String {
    let time = clock(at)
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
