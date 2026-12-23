import Core
import SwiftUI

/// First screens and signing in. A real stack of pages: the swipe back works on every step.
/// From an advertisement: three pages, one question, prices, account. By a friend's code: the friend, then the account.
struct Welcome: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    @AppStorage("seenIntro") private var seenIntro = false
    enum Step: Hashable { case route, features, who, code, invited(Incoming), signIn, phone, sms }
    @State private var path: [Step] = []
    @State private var phone = ""
    @State private var who = ""
    /// Fixed for the whole visit, so the first page does not change under the open ones.
    @State private var returning = UserDefaults.standard.bool(forKey: "seenIntro")

    var body: some View {
        @Bindable var app = app
        NavigationStack(path: $path) {
            Group {
                if returning { SignIn { path.append(.phone) } } else { Found(next: { path.append(.route) }, code: { path.append(.code) }) }
            }
            .toolbar(.hidden, for: .navigationBar).look()
            .navigationDestination(for: Step.self) { step in
                Group {
                    switch step {
                    case .route: Route { path.append(.features) }
                    case .features: Features { path.append(.who) }
                    case .who: Who(who: $who, next: offer)
                    case .code: EnterCode { path.append(.invited($0)) }
                    case .invited(let i): Invited(incoming: i) {
                        session.savedCode = InviteCode(i.code)
                        session.postponeOffers()
                        done()
                        path.append(.signIn)
                    }
                    case .signIn: SignIn { path.append(.phone) }
                    case .phone: Phone(phone: $phone) { path.append(.sms) }
                    case .sms: Sms(phone: phone)
                    }
                }
                .navigationBarTitleDisplayMode(.inline).look()
            }
        }
        .tint(path.last == .features ? .white : .accent) // the back arrow on the blue page
        .sheet(item: $app.selling, onDismiss: { path.append(.signIn) }) { Paywall(selling: $0) }
        .task { await session.loadShop() } // the prices are ready before they are needed
    }

    private func done() { seenIntro = true; session.track("intro_done") }

    /// The answer only chooses the title. The purchase screen may be turned off on the admin page.
    private func offer() {
        done()
        if let shop = session.shop, !shop.screens.contains(where: { $0.trigger == "onboarding" }) { path.append(.signIn); return }
        app.selling = Selling(trigger: who.isEmpty ? "onboarding" : "onboarding_" + who, auto: true)
    }
}

/// Continues the picture that iOS shows while the app starts: the same colour, the same logo in the same place.
struct Splash: View {
    var body: some View {
        Color.lemon.ignoresSafeArea().overlay {
            Image("Logo").overlay(alignment: .bottom) { Text(L("Ryadom")).font(.display(34)).tracking(-1.2).foregroundStyle(Color.night).fixedSize().offset(y: 52) }
        }
        .ignoresSafeArea()
    }
}

extension View {
    /// Pages of a navigation stack do not take these from outside.
    func look() -> some View { foregroundStyle(Color.ink).tint(.accent).background(Color.ground.ignoresSafeArea()) }
}

private struct Dots: View {
    var n: Int
    var body: some View {
        HStack(spacing: 7) {
            ForEach(1..<5) { i in Capsule().fill(i == n ? Color.accent : .hairline).frame(width: i == n ? 24 : 7, height: 7) }
        }
        .frame(maxWidth: .infinity, alignment: .leading).accessibilityHidden(true)
    }
}

/// Picture on top, words and buttons at the bottom. Scrolls when the text is large.
private struct Poster<Content: View>: View {
    var kind: PopScene.Kind
    @ViewBuilder var content: Content
    var body: some View {
        GeometryReader { g in
            ScrollView {
                VStack(spacing: 0) {
                    PopScene(kind: kind).frame(minHeight: 230 + g.safeAreaInsets.top, maxHeight: .infinity)
                    VStack(alignment: .leading, spacing: 12) { content }.fixedSize(horizontal: false, vertical: true).padding(24)
                }
                .frame(minHeight: g.size.height + g.safeAreaInsets.top)
            }
            .scrollBounceBehavior(.basedOnSize).ignoresSafeArea(edges: .top)
        }
    }
}

/// Text on top, buttons pinned to the bottom, keyboard friendly.
struct Form2<Content: View, Buttons: View>: View {
    @ViewBuilder var content: Content
    @ViewBuilder var buttons: Buttons
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 12) { content }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24).padding(.vertical, 16) }
            .scrollBounceBehavior(.basedOnSize).scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) { VStack(spacing: 10) { buttons }.padding(.horizontal, 24).padding(.vertical, 12).background(Color.ground) }
            .background(Color.ground)
    }
}

/// Why people come from the advertisement.
private struct Found: View {
    var next: () -> Void
    var code: () -> Void
    var body: some View {
        Poster(kind: .search) {
            Dots(n: 1).padding(.bottom, 4)
            Text(L("Find someone close by phone number")).title()
            Text(L("Don’t worry about your family, just check where they are")).foregroundStyle(Color.quiet)
            Button(L("Next"), action: next).buttonStyle(.main).padding(.top, 12)
            Button(L("I have an invite code"), action: code).font(.callout.weight(.semibold)).foregroundStyle(Color.accent).frame(maxWidth: .infinity, minHeight: 44).buttonStyle(.press).padding(.bottom, -14)
        }
    }
}

/// Drawn city on the whole screen, words and the button on a card. The card scrolls when the text is large.
private struct CityPage<Picture: View, Content: View>: View {
    @ViewBuilder var picture: (CGFloat) -> Picture
    @ViewBuilder var content: Content
    @State private var card: CGFloat = 230

    var body: some View {
        GeometryReader { g in
            ViewThatFits(in: .vertical) {
                words.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { card = $0 }
                ScrollView { words }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, g.safeAreaInsets.bottom > 0 ? 0 : 8)
            .background { picture(card + g.safeAreaInsets.bottom).ignoresSafeArea() }
        }
        .toolbarBackground(.hidden, for: .navigationBar)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            .padding(22).panel(.card).padding(.horizontal, 8)
    }
}

/// The path of a friend with times and stops (FR-HIST-001, 002).
private struct Route: View {
    var next: () -> Void
    var body: some View {
        CityPage { RouteScene(covered: $0) } content: {
            Dots(n: 2).padding(.bottom, 16)
            Text(L("Your friend’s whole day in one line")).title()
            Text(L("Where and when, for the last 24 hours.")).foregroundStyle(Color.quiet).padding(.top, 10)
            Button(L("Next"), action: next).buttonStyle(.main).padding(.top, 24)
        }
    }
}

/// Only what already works.
private struct Features: View {
    var next: () -> Void
    @Environment(\.dynamicTypeSize) private var size
    var body: some View {
        CityPage { SecretsScene(covered: $0) } content: {
            Dots(n: 3).padding(.bottom, 16)
            Text(L("Everything that matters on one map")).title(28).padding(.bottom, 16)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14, alignment: .topLeading), count: size.isAccessibilitySize ? 1 : 2), alignment: .leading, spacing: 14) {
                item("mappin.and.ellipse", L("Live map"), L("See friends move"))
                item("point.topleft.down.to.point.bottomright.curvepath", L("Distance"), L("How far everyone is"))
                item("battery.25percent", L("Battery"), L("Know if a phone died"))
                item("eye.slash", L("Privacy"), L("Go hidden in one tap"))
            }
            Button(L("Next"), action: next).buttonStyle(.main).padding(.top, 20)
        }
        .toolbarColorScheme(.dark, for: .navigationBar) // dark glass under the white back arrow; the clock stays black
    }

    private func item(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon).font(.system(size: 17, weight: .semibold)).foregroundStyle(Color.accent).frame(width: 24, height: 20)
            VStack(alignment: .leading, spacing: 1) { Text(title).font(.subheadline.weight(.semibold)); Text(text).font(.footnote).foregroundStyle(Color.quiet) }
        }
        .frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }
}

/// One question, may be skipped. The answer stays on the phone.
private struct Who: View {
    @Binding var who: String
    var next: () -> Void
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        Form2 {
            Dots(n: 4).padding(.bottom, 8)
            Text(L("Who do you want on your map?")).title()
            Text(L("We’ll suggest where to start.")).foregroundStyle(Color.quiet)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: size.isAccessibilitySize ? 1 : 2), spacing: 10) {
                tile("love", "heart", L("My partner")); tile("family", "house", L("My family"))
                tile("friends", "person.2", L("My friends")); tile("far", "globe", L("Family far away"))
            }
            .padding(.top, 12).sensoryFeedback(.selection, trigger: who)
        } buttons: {
            Button(L("Next"), action: next).buttonStyle(.main)
            Button(L("Skip")) { who = ""; next() }.buttonStyle(.main(.text)).opacity(who.isEmpty ? 1 : 0).disabled(!who.isEmpty)
        }
    }

    private func tile(_ key: String, _ icon: String, _ title: String) -> some View {
        let on = who == key
        return Button { who = on ? "" : key } label: {
            VStack(alignment: .leading, spacing: 12) {
                Image(systemName: icon).font(.system(size: 23, weight: .medium)).foregroundStyle(Color.accent).frame(height: 28)
                Text(title).font(.subheadline.weight(.semibold)).multilineTextAlignment(.leading).frame(maxWidth: .infinity, minHeight: size.isAccessibilitySize ? 0 : 42, alignment: .bottomLeading)
            }
            .padding(14).foregroundStyle(Color.ink).background(on ? Color.accentSoft : .card, in: .rect(cornerRadius: 26))
            .overlay { if on { RoundedRectangle(cornerRadius: 26).strokeBorder(Color.accent, lineWidth: 2) } }
        }
        .buttonStyle(.press).accessibilityAddTraits(on ? .isSelected : []).accessibilityIdentifier("who-" + key)
    }
}

private struct EnterCode: View {
    @Environment(Session.self) private var session
    var next: (Incoming) -> Void
    @State private var text = ""
    @State private var error = ""
    @State private var checking = false

    var body: some View {
        Form2 {
            Text(L("Friend’s code")).title()
            Text(L("Ask your friend to open Invite and send the code.")).foregroundStyle(Color.quiet).padding(.bottom, 8)
            CodeField(text: $text, error: $error, focus: true)
            ErrorLine(text: error)
        } buttons: {
            AsyncButton(L("Continue")) { await check() }.buttonStyle(.main)
        }
        .onChange(of: text) { _, now in
            error = ""
            if InviteCode(now) != nil { Task { await check() } } // the last letter is enough
        }
    }

    private func check() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        error = ""
        guard let code = InviteCode(text) else { error = L("A code looks like 7K2M9QXD"); return }
        do { try await session.open(code) } catch { self.error = words(for: error); return }
        guard let i = session.incoming else { return }
        session.incoming = nil
        hideKeyboard()
        next(i)
    }
}

/// The first thing an invited person sees: who calls them and what for. No prices on this way.
private struct Invited: View {
    var incoming: Incoming
    var next: () -> Void
    var body: some View {
        Form2 {
            VStack(spacing: 16) {
                Ringed(avatar: Avatar(name: incoming.name, color: .person("5"), photo: incoming.avatar, size: 112), gap: 5)
                Text(L("\(incoming.name) invites you to the map")).title().multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 26).padding(.horizontal, 18).background(Color.pop, in: .rect(cornerRadius: 36)).foregroundStyle(Color.onPop).padding(.bottom, 10)
            line("mappin.and.ellipse", L("Live map"), L("See friends move"))
            line("point.topleft.down.to.point.bottomright.curvepath", L("Distance"), L("How far everyone is"))
            line("battery.25percent", L("Battery"), L("Know if a phone died"))
        } buttons: {
            Button(L("Continue"), action: next).buttonStyle(.main)
        }
    }

    private func line(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.title3).foregroundStyle(Color.accent).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) { Text(title).font(.headline); Text(text).foregroundStyle(Color.quiet) }
        }
        .padding(.top, 4).accessibilityElement(children: .combine)
    }
}

private struct SignIn: View {
    @Environment(AppState.self) private var app
    var phone: () -> Void

    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 12) {
            Image("Logo").resizable().frame(width: 64, height: 64).clipShape(.rect(cornerRadius: 17)).padding(.top, 72).padding(.bottom, 10).accessibilityHidden(true)
            Text(app.session.paidPlan == nil ? L("Sign in so friends know it’s you") : L("Premium is paid. Sign in to keep it")).title()
            Text(L("Your friends stay with you on a new phone.")).foregroundStyle(Color.quiet).padding(.bottom, 16)
            VStack(spacing: 10) {
                #if DEBUG
                // Stand-ins until there is an Apple developer account (stage 6). They work only with a test server.
                AsyncButton { await test("apple") } label: { Label(L("Sign in with Apple"), systemImage: "apple.logo") }.buttonStyle(.main(.dark))
                AsyncButton(L("Sign in with Google")) { await test("google") }.buttonStyle(.main(.outline))
                #endif
                Button(action: phone) { Label(L("Sign in with phone"), systemImage: "iphone") }.buttonStyle(.main(.outline))
            }
            .disabled(app.session.signingIn)
            .opacity(app.session.signingIn ? 0.7 : 1)
            Legal()
        }.padding(.horizontal, 24).padding(.bottom, 16) }
        .scrollBounceBehavior(.basedOnSize)
    }

    #if DEBUG
    private func test(_ provider: String) async {
        let key = "test-account-" + provider
        let account = UserDefaults.standard.string(forKey: key) ?? UUID().uuidString
        UserDefaults.standard.set(account, forKey: key)
        await app.run { try await app.session.signInForTest(provider: provider, account: account, name: Demo.isOn ? Demo.myName : "") }
    }
    #endif
}

/// The texts themselves are written before launch.
struct Legal: View {
    @Environment(AppState.self) private var app
    var body: some View {
        VStack(spacing: 0) {
            Text(L("By continuing you accept")).font(.footnote).foregroundStyle(Color.quiet)
            HStack(spacing: 18) { LegalLinks() }
        }
        .frame(maxWidth: .infinity)
    }
}

struct LegalLinks: View {
    @Environment(AppState.self) private var app
    var body: some View {
        Group {
            Button(L("Terms of Use")) { app.say(L("Terms will be written before launch")) }
            Button(L("Privacy Policy")) { app.say(L("The policy will be written before launch")) }
        }
        .font(.footnote).underline().foregroundStyle(Color.quiet).frame(minHeight: 44)
    }
}

private struct Phone: View {
    @Environment(AppState.self) private var app
    @Binding var phone: String
    var next: () -> Void
    @State private var error = ""

    var body: some View {
        Form2 {
            Text(L("Your phone number")).title()
            Text(L("We’ll text you a code. Friends won’t see your number.")).foregroundStyle(Color.quiet).padding(.bottom, 8)
            PhoneField(text: $phone, id: "phone", focus: true)
            ErrorLine(text: error).onChange(of: phone) { error = "" }
        } buttons: {
            AsyncButton(L("Get code")) {
                error = ""
                guard PhoneNumber(phone).isComplete else { error = L("Enter the full number"); return }
                do { try await app.session.sendCode(to: phone); next() } catch { self.error = words(for: error) }
            }
            .buttonStyle(.main)
        }
    }
}

private struct Sms: View {
    @Environment(AppState.self) private var app
    var phone: String
    @State private var code = ""
    @State private var error = ""
    @State private var checking = false
    @State private var sentAt = Date.now

    var body: some View {
        Form2 {
            Text(L("Code from the text")).title()
            Text(L("We sent it to \(PhoneNumber(phone).text)")).foregroundStyle(Color.quiet).padding(.bottom, 8)
            SmsCells(code: $code)
            ErrorLine(text: error)
            TimelineView(.periodic(from: .now, by: 1)) { t in
                let left = 30 - Int(t.date.timeIntervalSince(sentAt))
                AsyncButton(left > 0 ? L("Send again in \(String(left)) s") : L("Send again")) {
                    await app.run { try await app.session.sendCode(to: phone); sentAt = .now; app.say(L("Code sent"), good: true) }
                }
                .buttonStyle(.main(.text)).disabled(left > 0).monospacedDigit()
            }
        } buttons: {
            AsyncButton(L("Sign in")) { await check() }.buttonStyle(.main)
        }
        .onChange(of: code) { _, now in error = ""; if now.count == 6 { Task { await check() } } } // the last digit is enough
    }

    private func check() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        error = ""
        guard code.count == 6, code.allSatisfy(\.isNumber) else { error = L("Enter the 6 digits from the text"); return }
        do { try await app.session.signIn(phone: phone, code: code) } catch { self.error = words(for: error) }
    }
}

/// Six cells drawn under one ordinary field: the code from the text is still suggested and pasted as a whole.
struct SmsCells: View {
    @Binding var code: String
    @FocusState private var typing: Bool
    var body: some View {
        let letters = Array(code)
        HStack(spacing: 8) {
            ForEach(0..<6, id: \.self) { i in
                let now = typing && i == min(letters.count, 5)
                Text(verbatim: i < letters.count ? String(letters[i]) : " ").font(.custom("Geologica-SemiBold", fixedSize: 28)).frame(maxWidth: .infinity, minHeight: 64)
                    .background(Color.card, in: .rect(cornerRadius: 18))
                    .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(now ? Color.accent : .hairline, lineWidth: now ? 2.5 : 1.5) }
            }
        }
        .accessibilityHidden(true)
        .overlay {
            TextField("", text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode).focused($typing)
                .foregroundStyle(.clear).tint(.clear).frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect)
                .accessibilityLabel(L("Code")).accessibilityIdentifier("sms")
        }
        .onChange(of: code) { _, now in
            let clean = String(now.filter { $0.isASCII && $0.isNumber }.prefix(6))
            if clean != now { code = clean }
        }
        .task { typing = true }
    }
}

/// Signing in by phone brings no name, and friends must know who this is.
struct NameScreen: View {
    @Environment(AppState.self) private var app
    @State private var name = ""
    @FocusState private var typing: Bool
    var body: some View {
        Form2 {
            Text(L("What’s your name?")).title().padding(.top, 40)
            Text(L("Friends will see it on the map.")).foregroundStyle(Color.quiet).padding(.bottom, 8)
            TextField(L("Name"), text: $name).textContentType(.givenName).submitLabel(.done).focused($typing).modifier(FieldStyle()).accessibilityIdentifier("name")
        } buttons: {
            AsyncButton(L("Next")) {
                guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { app.say(L("Enter a name")); return }
                await app.run { try await app.session.save(name: name, email: app.session.me?.email ?? "") }
            }
            .buttonStyle(.main).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .onAppear { typing = true }
    }
}

struct PermissionScreen: View {
    @Environment(AppState.self) private var app
    var body: some View {
        Poster(kind: .me) {
            Text(L("Put yourself on the map")).title()
            Text(L("iPhone will ask for location access. Without it you can still see your friends.")).foregroundStyle(Color.quiet)
            Button(L("Continue")) { app.location.ask() }.buttonStyle(.main).padding(.top, 22)
        }
    }
}
