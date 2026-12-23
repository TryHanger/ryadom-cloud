import Core
import MapKit
import SwiftUI

/// Search by number. The point is always real and comes from the server, at once or after a request.
struct PhoneSearchPage: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    @Environment(\.dynamicTypeSize) private var size
    @State private var phone = ""
    @State private var error = ""
    @State private var requested = false
    @State private var waitingForPremium = false
    @State private var answering: PhoneRequest?

    var body: some View {
        Group { if requested { sent } else { ask } }
        .task { try? await session.loadPhoneRequests() }
        .onChange(of: phone) { error = "" }
        .onChange(of: app.selling) { _, open in
            guard open == nil, waitingForPremium else { return }
            waitingForPremium = false
            if session.me?.premium == true { Task { await search() } } // paid: go on with the number already typed
        }
        .alert(L("Allow location sharing?"), isPresented: Binding(get: { answering != nil }, set: { if !$0 { answering = nil } }), presenting: answering) { r in
            Button(L("Allow")) { Task { await answer(r, approve: true) } }
            Button(L("Cancel"), role: .cancel) {}
        } message: { r in
            Text(L("\(r.name) will be added to your friends and will see where you are, your battery level and your path for the last 24 hours, starting now. You can turn this off anytime."))
        }
    }

    private var ask: some View {
        GeometryReader { g in
            let typing = g.safeAreaInsets.bottom > 100 // the keyboard: the button must stay above it
            ScrollView {
                VStack(spacing: 0) {
                    if !size.isAccessibilitySize { PopScene(kind: .find).padding(.bottom, -26).frame(minHeight: (typing ? 20 : 130) + g.safeAreaInsets.top, maxHeight: .infinity) }
                    VStack(alignment: .leading, spacing: 12) {
                        if !session.phoneRequests.isEmpty { requests }
                        Text(L("Find a person by phone number")).title(28)
                        Text(L("Enter a number to send a location request.")).foregroundStyle(Color.quiet)
                        PhoneField(text: $phone, id: "search-number")
                        ErrorLine(text: error)
                        AsyncButton { await search() } label: {
                            if session.me?.premium == true { Text(L("Send request")) } else { Label(L("Continue with Premium"), systemImage: "star.fill") }
                        }
                        .buttonStyle(.main).accessibilityIdentifier("search")
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 22).padding(.top, size.isAccessibilitySize ? 70 + g.safeAreaInsets.top : 24).padding(.bottom, 16)
                    .background(Color.ground, in: .rect(topLeadingRadius: 32, topTrailingRadius: 32))
                }
                .frame(minHeight: g.size.height + g.safeAreaInsets.top)
            }
            .scrollBounceBehavior(.basedOnSize).scrollDismissesKeyboard(.interactively).ignoresSafeArea(.container, edges: .top).modifier(ClearTop())
        }
        .toolbarBackground(.hidden, for: .navigationBar)
    }

    /// iOS 26 blurs the top of a scrolled page; here it is a picture.
    private struct ClearTop: ViewModifier {
        func body(content: Content) -> some View {
            if #available(iOS 26, *) { content.scrollEdgeEffectHidden(true, for: .top) } else { content }
        }
    }

    private var sent: some View {
        Form2 {
            Text(L("Request sent")).title().accessibilityIdentifier("request-sent")
            Text(PhoneNumber(phone).text).font(.headline).foregroundStyle(Color.quiet)
            Text(L("When the answer comes, they appear on your map.")).padding(.bottom, 10)
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Not in Ryadom yet?")).font(.headline)
                Text(L("Send them an invitation, it’s free.")).foregroundStyle(Color.quiet)
                AsyncButton { await app.invite() } label: { Label(L("Invite"), systemImage: "square.and.arrow.up") }.buttonStyle(.main(.soft)).padding(.top, 8)
            }
            .padding(18).background(Color.card, in: .rect(cornerRadius: 26))
        } buttons: {
            Button(L("Back to map")) { app.home() }.buttonStyle(.main)
            Button(L("Search another number")) { requested = false; phone = "" }.buttonStyle(.main(.text))
        }
    }

    private var requests: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Location requests")).title(23)
            ForEach(session.phoneRequests) { r in
                VStack(alignment: .leading, spacing: 10) {
                    Text(r.name).font(.headline)
                    Text(L("Found you by number and wants to see where you are.")).font(.subheadline).foregroundStyle(Color.quiet)
                    HStack(spacing: 10) {
                        Button(L("Allow")) { answering = r }.buttonStyle(.main)
                        AsyncButton(L("Decline")) { await answer(r, approve: false) }.buttonStyle(.main(.soft))
                    }
                    AsyncButton(L("Block")) { await app.run { try await session.blockSearcher(r.userID) } }
                        .font(.subheadline).foregroundStyle(Color.danger).frame(minHeight: 44)
                }
                .padding(15).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.card, in: .rect(cornerRadius: 22))
            }
        }
        .padding(.bottom, 14)
    }

    private func search() async {
        guard PhoneNumber(phone).isComplete else { error = L("Enter the full number"); return }
        hideKeyboard()
        error = ""
        do {
            switch try await session.search(phone: phone) {
            case .found(let p): app.go(.phoneFound(p))
            case .requested: requested = true
            case .paywall: waitingForPremium = true; app.sell("search")
            }
        } catch { self.error = words(for: error) }
    }

    private func answer(_ r: PhoneRequest, approve: Bool) async {
        if await app.run({ try await session.answerPhoneRequest(r.id, approve: approve) }) {
            app.say(approve ? L("\(r.name) can see you now") : L("Request declined"), good: true)
        }
    }
}

/// One look at the point. It does not move by itself: only friends are followed live.
struct PhoneFoundPage: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    var person: Found

    var body: some View {
        let p = person.location, friend = Friend(id: person.id, name: person.name, iShare: false, location: p)
        let old = friend.state(now: .now, staleAfter: session.settings.staleAfter) == .stale
        Map(initialPosition: .region(.init(center: p.coordinate, latitudinalMeters: 1500, longitudinalMeters: 1500))) {
            if p.approximate { MapCircle(center: p.coordinate, radius: max(p.accuracy, 300)).foregroundStyle(Color.person(person.id).opacity(0.18)) }
            Annotation(person.name, coordinate: p.coordinate) { Ringed(avatar: Avatar(name: person.name, color: .person(person.id), size: 48), gap: 2.5) }
        }
        .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .excludingAll))
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text(person.name).title(23).accessibilityIdentifier("found-name")
                PlaceText(friend: friend)
                if old { Label(L("Last seen here \(seenText(p.capturedAt))"), systemImage: "clock").font(.subheadline).foregroundStyle(Color.quiet) }
                Button(L("Back to map")) { app.home() }.buttonStyle(.main).padding(.top, 8)
            }
            .padding(22).frame(maxWidth: .infinity, alignment: .leading).background(Color.card, in: .rect(cornerRadius: 34)).padding(8)
        }
    }
}

/// My own choice: may people find me by my number, and who already did.
struct MyNumberPage: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    @State private var phone = ""
    @State private var code = ""
    @State private var sent = false
    @State private var error = ""
    @State private var confirming = false
    @State private var blocking: PhoneView?

    var body: some View {
        SubPage(title: L("Search by my number")) {
            if let mine = session.me?.phone { choice(PhoneNumber(mine).text) } else { link }
            if !session.phoneViews.isEmpty {
                Text(L("Who looked for you")).title(23).padding(.top, 8)
                Block {
                    ForEach(session.phoneViews) { v in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(v.name).font(.headline)
                                Text(v.at.formatted(date: .abbreviated, time: .shortened)).font(.footnote).foregroundStyle(Color.quiet)
                            }
                            Spacer()
                            Button(L("Block")) { blocking = v }.foregroundStyle(Color.danger).frame(minHeight: 44)
                        }
                        .frame(minHeight: 62)
                    }
                }
            }
        }
        .task { try? await session.loadPhoneViews() }
        .alert(L("Allow search by your number?"), isPresented: $confirming) {
            Button(L("Allow")) { Task { await app.run { try await session.setPhoneSearch(true) } } }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("Everyone with Premium who knows your number, even a stranger, will see where you are without asking. You can turn this off anytime."))
        }
        .alert(L("Block this person?"), isPresented: Binding(get: { blocking != nil }, set: { if !$0 { blocking = nil } }), presenting: blocking) { v in
            Button(L("Block"), role: .destructive) { Task { await app.run { try await session.blockSearcher(v.id) } } }
            Button(L("Cancel"), role: .cancel) {}
        } message: { _ in Text(L("They won’t see you or be able to invite you again.")) }
    }

    @ViewBuilder private func choice(_ mine: String) -> some View {
        Block {
            ServerToggle(title: L("Allow search by my number"), sub: mine, isOn: session.me?.phoneSearch == true) { on in
                if on { confirming = true } else { await app.run { try await session.setPhoneSearch(false) } }
            }
            .padding(.vertical, 6).accessibilityIdentifier("allow-search")
        }
        Text(L("When on, everyone with Premium who knows your number sees where you are. When off, they can only send you a request.")).font(.subheadline).foregroundStyle(Color.quiet)
        if session.me?.phoneSearch == true, session.visibility != .visible {
            Text(L("You’re hidden now, so nobody will find you.")).font(.subheadline)
        }
    }

    @ViewBuilder private var link: some View {
        Text(L("Confirm your number so that people who know it can find you or send a request.")).foregroundStyle(Color.quiet)
        PhoneField(text: $phone, id: "my-phone").disabled(sent)
        if sent {
            SmsCells(code: $code)
        }
        ErrorLine(text: error)
        AsyncButton(sent ? L("Confirm") : L("Get code")) {
            error = ""
            guard PhoneNumber(phone).isComplete else { error = L("Enter the full number"); return }
            do {
                if sent { try await session.link(phone: phone, code: code) } else { try await session.sendCode(to: phone); sent = true }
            } catch { self.error = words(for: error) }
        }
        .buttonStyle(.main)
        if sent { Button(L("Change number")) { sent = false; code = ""; error = "" }.buttonStyle(.main(.text)) }
    }
}
