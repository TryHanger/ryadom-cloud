import Core
import SwiftUI

/// First screens and signing in. A real stack of pages: the swipe back works on every step.
struct Welcome: View {
    @Environment(Session.self) private var session
    @AppStorage("seenIntro") private var seenIntro = false
    enum Step: Hashable { case features, privacy, code, signIn, phone, sms }
    @State private var path: [Step] = []
    @State private var phone = ""
    /// Fixed for the whole visit, so the first page does not change under the open ones.
    @State private var returning = UserDefaults.standard.bool(forKey: "seenIntro")

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if returning { SignIn { path.append(.phone) } } else { People { path.append(.features) } }
            }
            .toolbar(.hidden, for: .navigationBar).look()
            .navigationDestination(for: Step.self) { step in
                Group {
                    switch step {
                    case .features: Features { path.append(.privacy) }
                    case .privacy: Privacy { path.append(.code) }
                    case .code: FriendCode { seenIntro = true; session.track("intro_done"); path.append(.signIn) }
                    case .signIn: SignIn { path.append(.phone) }
                    case .phone: Phone(phone: $phone) { path.append(.sms) }
                    case .sms: Sms(phone: phone)
                    }
                }
                .navigationBarTitleDisplayMode(.inline).look()
            }
        }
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

private struct People: View {
    var next: () -> Void
    var body: some View {
        Poster(kind: .pair) {
            Dots(n: 1).padding(.bottom, 8)
            Text(L("Find out where your people are")).title()
            Text(L("Maybe they’re just around the corner. Open the map and see.")).foregroundStyle(Color.quiet)
            Button(L("Next"), action: next).buttonStyle(.main).padding(.top, 22)
        }
    }
}

/// Only what already works.
private struct Features: View {
    var next: () -> Void
    var body: some View {
        Form2 {
            Dots(n: 2).padding(.vertical, 8)
            Text(L("Unlock every secret")).title().padding(.bottom, 6)
            row("mappin.and.ellipse", .mine, L("Live map"), L("See friends move while the app is open."))
            row("battery.50percent", Color(hex: 0x0B7F75), L("Battery level"), L("Know why someone went quiet."))
            row("point.topleft.down.to.point.bottomright.curvepath", Color(hex: 0x6C4BE0), L("Path for 24 hours"), L("See how your friend got there. With Premium."))
            row("person.badge.plus", Color(hex: 0xD92E68), L("Invite by code"), L("One code, and you’re on each other’s map."))
        } buttons: {
            Button(L("Next"), action: next).buttonStyle(.main)
        }
    }

    private func row(_ icon: String, _ color: Color, _ title: String, _ text: String) -> some View {
        HStack(spacing: 16) {
            Image(systemName: icon).font(.title2).foregroundStyle(.white).frame(width: 56, height: 56).background(color, in: .rect(cornerRadius: 20))
            VStack(alignment: .leading, spacing: 2) { Text(title).font(.headline); Text(text).foregroundStyle(Color.quiet) }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14).background(Color.card, in: .rect(cornerRadius: 28)).accessibilityElement(children: .combine)
    }
}

private struct Privacy: View {
    @Environment(Session.self) private var session
    var next: () -> Void
    @State private var visible = true

    var body: some View {
        Form2 {
            Toggle(isOn: $visible) {
                HStack(spacing: 16) {
                    Avatar(name: L("You"), color: .mine, size: 72, whole: true).opacity(visible ? 1 : 0.3).scaleEffect(visible ? 1 : 0.86)
                    Text(visible ? L("Friends can see you") : L("You’re hidden")).font(.headline)
                }
            }
            .tint(.live).padding(22).background(Color.pop, in: .rect(cornerRadius: 36)).foregroundStyle(Color.onPop)
            .animation(.snappy, value: visible).padding(.horizontal, -8)
            Dots(n: 3).padding(.vertical, 8)
            Text(L("You decide who sees you")).title()
            rule("person.2", L("Only with consent"), L("Only people you allow can see you."))
            rule("location.slash", L("One tap to turn off"), L("Your location disappears for everyone at once."))
            rule("clock", L("Only the last 24 hours"), L("We keep your path for a day. Turn sharing off and it is erased."))
        } buttons: {
            Button(L("Next"), action: next).buttonStyle(.main)
        }
    }

    private func rule(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.title3).foregroundStyle(Color.accent).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text).foregroundStyle(Color.quiet)
            }
        }
        .padding(.top, 6).accessibilityElement(children: .combine)
    }
}

private struct FriendCode: View {
    @Environment(AppState.self) private var app
    var next: () -> Void
    @State private var text = ""
    @State private var error = ""

    var body: some View {
        Form2 {
            Dots(n: 4).padding(.vertical, 8)
            Text(L("Were you invited?")).title()
            Text(L("Enter your friend’s code. No code? You can invite people later.")).foregroundStyle(Color.quiet).padding(.bottom, 8)
            CodeField(text: $text, error: $error)
            ErrorLine(text: error)
        } buttons: {
            Button(L("Use code")) {
                guard let code = InviteCode(text) else { error = L("A code looks like 7K2M9QXD"); return }
                app.session.savedCode = code
                app.say(L("Code saved. We’ll use it after sign-in"))
                next()
            }
            .buttonStyle(.main)
            Button(L("I don’t have a code"), action: next).buttonStyle(.main(.text))
        }
    }
}

private struct SignIn: View {
    @Environment(AppState.self) private var app
    var phone: () -> Void

    var body: some View {
        Poster(kind: .pair) {
            Text(L("Sign in so friends know it’s you")).title().padding(.bottom, 10)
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
        }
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
            ErrorLine(text: error)
        } buttons: {
            AsyncButton(L("Get code")) {
                error = ""
                guard PhoneNumber(phone).isComplete else { error = L("Enter the full number with country code"); return }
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
    @FocusState private var typing: Bool

    var body: some View {
        Form2 {
            Text(L("Code from the text")).title()
            Text(L("We sent it to \(phone)")).foregroundStyle(Color.quiet).padding(.bottom, 8)
            TextField("000000", text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode).font(.display(28)).multilineTextAlignment(.center).focused($typing).modifier(FieldStyle())
                .accessibilityLabel(L("Code")).accessibilityIdentifier("sms")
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
        .onAppear { typing = true }
        .onChange(of: code) { _, now in if now.count == 6 { Task { await check() } } } // the last digit is enough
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
