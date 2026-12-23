import Core
import PhotosUI
import SwiftUI

/// The page for each step of the way from the map.
struct PageView: View {
    var page: Page
    var body: some View {
        Group {
            switch page {
            case .settings: SettingsPage()
            case .profile: ProfilePage()
            case .notices: NoticesPage()
            case .premium: PremiumPage()
            case .blocked: BlockedPage()
            case .journal:
                #if DEBUG
                JournalPage()
                #else
                EmptyView()
                #endif
            case .invite(let i): InvitePage(invite: i)
            case .code: CodePage()
            case .incoming(let i): IncomingPage(incoming: i)
            case .manage(let id): ManagePage(id: id)
            case .phoneSearch: PhoneSearchPage()
            case .phoneFound(let p): PhoneFoundPage(person: p)
            case .myNumber: MyNumberPage()
            }
        }
        .navigationBarTitleDisplayMode(.inline).look()
    }
}

private struct InvitePage: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    var invite: Invite
    @State private var copied = false

    var body: some View {
        let code = InviteCode(invite.code ?? "")?.text ?? "" // a code made by an older version has a dash
        Form2 {
            VStack(spacing: 8) {
                ThreadLine(from: session.myAvatar(62), waiting: true, color: .popThread, ground: .pop).padding(.bottom, 12)
                Text(L("Your code"))
                Text(code).font(.display(40)).lineLimit(1).minimumScaleFactor(0.6).textSelection(.enabled).accessibilityIdentifier("my-code")
                Text(L("Valid for 24 hours, for one person")).multilineTextAlignment(.center)
            }
            .padding(24).frame(maxWidth: .infinity).foregroundStyle(Color.onPop).background(Color.pop, in: .rect(cornerRadius: 36))
            ShareLink(item: L("Add me on the map in Ryadom. My code: \(code)")) { Label(L("Share invitation"), systemImage: "square.and.arrow.up") }.buttonStyle(.main)
            Button {
                UIPasteboard.general.string = code
                withAnimation(.snappy) { copied = true }
                AccessibilityNotification.Announcement(L("Code copied")).post()
            } label: {
                Label(copied ? L("Code copied") : L("Copy code"), systemImage: copied ? "checkmark" : "doc.on.doc").contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.main(.soft)).sensoryFeedback(.success, trigger: copied) { _, now in now }
            .task(id: copied) { if copied { try? await Task.sleep(for: .seconds(2)); withAnimation { copied = false } } }
        } buttons: {
            Button(L("I have a friend’s code")) { app.go(.code) }.buttonStyle(.main(.text))
        }
        .navigationTitle(L("Invite a friend"))
        .onChange(of: session.notice) { _, n in if case .accepted = n { app.home() } }
    }
}

private struct CodePage: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    @State private var text = ""
    @State private var error = ""
    @State private var checking = false

    var body: some View {
        Form2 {
            Text(L("Ask your friend to open Invite and send the code.")).foregroundStyle(Color.quiet).padding(.bottom, 8)
            CodeField(text: $text, error: $error, focus: true)
            ErrorLine(text: error)
        } buttons: {
            AsyncButton(L("Add")) { await check() }.buttonStyle(.main)
        }
        .navigationTitle(L("Friend’s code"))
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
        do { try await session.open(code); app.showIncoming() } catch { self.error = words(for: error) }
    }
}

private struct IncomingPage: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    var incoming: Incoming
    @State private var share = true

    var body: some View {
        Form2 {
            VStack(spacing: 14) {
                ThreadLine(from: session.myAvatar(84), to: Avatar(name: incoming.name, color: .person("5"), photo: incoming.avatar, size: 84), waiting: true, ground: .ground).frame(maxWidth: 290)
                Text(L("\(incoming.name) wants to add you")).title().multilineTextAlignment(.center)
                Text(L("Accept to add each other to the map.")).foregroundStyle(Color.quiet).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 20)
            Block {
                Toggle(isOn: $share) {
                    VStack(alignment: .leading) { Text(L("Share my location")); Text(L("With battery level and 24-hour path. You can change this anytime")).font(.footnote).foregroundStyle(Color.quiet) }
                }
                .padding(.vertical, 10).tint(.live).frame(minHeight: 60)
            }
        } buttons: {
            AsyncButton(L("Accept")) {
                await app.run {
                    let id = try await session.accept(incoming, share: share)
                    app.home()
                    app.selected = id
                    app.say(L("You’re friends now"), good: true)
                }
            }
            .buttonStyle(.main)
            Button(L("Decline")) { app.home() }.buttonStyle(.main(.text))
        }
        .navigationTitle(L("Invitation"))
    }
}

private struct ManagePage: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    var id: String
    @State private var removing = false
    @State private var blocking = false
    @State private var reporting = false

    var body: some View {
        let f = session.friends.first { $0.id == id }
        ScrollView {
            if let f {
                VStack(spacing: 16) {
                    VStack(spacing: 14) {
                        session.avatar(f, 104).padding(5).background(.white, in: .circle)
                        Text(f.name).title().foregroundStyle(.white)
                    }
                    .padding(26).frame(maxWidth: .infinity)
                    .background(Color.person(f.id), in: .rect(cornerRadius: 36)).padding(.horizontal, 24).padding(.top, 12)
                    Group {
                        Block {
                            ServerToggle(title: L("Share my location"), sub: L("With battery level and 24-hour path, for this friend only"), isOn: f.iShare) { on in await app.run { try await session.setShare(on, with: id) } }.padding(.vertical, 4)
                        }
                        Block {
                            Button { removing = true } label: { RowLabel(icon: "person.badge.minus", title: L("Remove friend"), chevron: false, danger: true) }
                            Divider()
                            Button { blocking = true } label: { RowLabel(icon: "hand.raised", title: L("Block"), chevron: false, danger: true) }
                            Divider()
                            Button { reporting = true } label: { RowLabel(icon: "exclamationmark.bubble", title: L("Report"), chevron: false) }
                        }
                    }
                    .buttonStyle(.press).padding(.horizontal, 24)
                }
                .padding(.bottom, 24)
            }
        }
        .onChange(of: f == nil, initial: true) { _, gone in if gone { app.home(); app.selected = nil } }
        .alert(L("Remove this friend?"), isPresented: $removing) {
            Button(L("Remove"), role: .destructive) { drop { try await session.remove(id) } }
            Button(L("Cancel"), role: .cancel) {}
        } message: { Text(L("You’ll stop seeing each other on the map.")) }
        .alert(L("Block this person?"), isPresented: $blocking) {
            Button(L("Block"), role: .destructive) { drop { try await session.block(id) } }
            Button(L("Cancel"), role: .cancel) {}
        } message: { Text(L("They won’t see you or be able to invite you again.")) }
        .alert(L("Report this person?"), isPresented: $reporting) {
            Button(L("Report"), role: .destructive) { Task { await app.run { try await session.report(id); app.say(L("Report sent"), good: true) } } }
            Button(L("Cancel"), role: .cancel) {}
        } message: { Text(L("The report goes to us. This person won’t be told.")) }
    }

    private func drop(_ work: @escaping () async throws -> Void) {
        Task { await app.run { try await work(); app.say(L("Done. You no longer see each other")) } }
    }
}

private struct SettingsPage: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    @AppStorage("appearance") private var appearance = "system"
    @State private var askAlways = false
    @State private var deleting = false
    @State private var leaving = false

    var body: some View {
            ScrollView {
                VStack(spacing: 16) {
                    Block {
                        NavigationLink(value: Page.profile) {
                            HStack(spacing: 13) {
                                session.myAvatar()
                                VStack(alignment: .leading) { Text(session.me?.name ?? "").font(.headline); Text(L("Name and photo")).font(.footnote).foregroundStyle(Color.quiet) }.frame(maxWidth: .infinity, alignment: .leading)
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Color.quiet)
                            }
                            .frame(minHeight: 76).contentShape(.rect)
                        }
                        .accessibilityIdentifier("profile")
                    }
                    if session.me?.premium == true {
                        Block { NavigationLink(value: Page.premium) { RowLabel(icon: "star.fill", title: "Premium", sub: session.me?.premiumUntil.map { L("Until \(dateText($0))") } ?? L("Forever")) }.accessibilityIdentifier("subscription") }
                    } else { PremiumCard() }
                    group(L("Who sees me")) {
                        ServerToggle(title: L("Friends can see where I am"), isOn: session.visibility == .visible) { on in
                            if session.permission != true { app.location.askAlways(); return }
                            await app.run { try await session.setSharing(on) }
                        }
                        Divider()
                        Button { askAlways = true } label: { RowLabel(icon: "location.fill", title: L("Location access"), value: access) }
                        Divider()
                        NavigationLink(value: Page.myNumber) { RowLabel(icon: "magnifyingglass", title: L("Search by my number"), value: session.me?.phoneSearch == true ? L("Allowed") : L("Off")) }.accessibilityIdentifier("my-number")
                        Divider()
                        NavigationLink(value: Page.blocked) { RowLabel(icon: "hand.raised", title: L("Blocked people")) }
                    }
                    group(L("Friends")) {
                        AsyncButton { await app.invite() } label: { RowLabel(icon: "person.2.fill", title: L("Invite a friend")) }
                        Divider()
                        NavigationLink(value: Page.notices) { RowLabel(icon: "bell.fill", title: L("Notifications")) }
                        // hidden until these functions exist, see the admin page
                        ForEach([("places", "mappin.circle.fill"), ("groups", "person.3.fill")], id: \.0) { key, icon in
                            if let f = session.shop?.features.first(where: { $0.key == key }) {
                                Divider()
                                Button { app.more(key) } label: { RowLabel(icon: icon, title: f.title, value: f.soon ? L("Soon") : "") }.accessibilityIdentifier(key)
                            }
                        }
                    }
                    group(L("App")) {
                        Button { if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } } label: { RowLabel(icon: "globe", title: L("Language"), value: L("English")) }
                        Divider()
                        Menu {
                            Picker(L("Appearance"), selection: $appearance) { Text(L("System")).tag("system"); Text(L("Light")).tag("light"); Text(L("Dark")).tag("dark") }
                        } label: { RowLabel(icon: "moon.fill", title: L("Appearance"), value: appearance == "dark" ? L("Dark") : appearance == "light" ? L("Light") : L("System")) }
                    }
                    group(L("Help")) {
                        Button { app.say(L("Support will open before launch")) } label: { RowLabel(icon: "questionmark", title: L("Support")) }
                        Divider()
                        Button { app.say(L("The policy will be written before launch")) } label: { RowLabel(icon: "doc.text", title: L("Privacy Policy")) }
                        Divider()
                        Button { app.say(L("Terms will be written before launch")) } label: { RowLabel(icon: "doc.text", title: L("Terms of Use")) }
                    }
                    group(L("Account")) {
                        AsyncButton { await app.restore() } label: { RowLabel(icon: "arrow.clockwise", title: L("Restore purchases"), chevron: false) }
                        Divider()
                        Button { leaving = true } label: { RowLabel(icon: "rectangle.portrait.and.arrow.right", title: L("Sign out"), chevron: false) }
                        Divider()
                        Button { deleting = true } label: { RowLabel(icon: "xmark", title: L("Delete account"), chevron: false, danger: true) }
                    }
                    #if DEBUG
                    Block { NavigationLink(value: Page.journal) { RowLabel(icon: "list.bullet", title: L("Test journal")) } }
                    #endif
                }
                .buttonStyle(.press).padding(.horizontal, 24).padding(.vertical, 12)
            }
            .navigationTitle(L("Settings"))
            .alert(L("Sign out?"), isPresented: $leaving) {
                Button(L("Sign out"), role: .destructive) { Task { await app.run { try await session.signOut() } } }
                Button(L("Cancel"), role: .cancel) {}
            } message: { Text(L("You’ll need to sign in again to see your friends.")) }
        .alert(L("Stay visible when the app is closed"), isPresented: $askAlways) {
            Button(L("Continue")) { app.location.askAlways() }
            Button(L("Cancel"), role: .cancel) {}
        } message: { Text(L("Choose “Always” in iPhone settings. Your location updates only when you move, to save battery.")) }
        .alert(L("Delete your account?"), isPresented: $deleting) {
            Button(L("Delete forever"), role: .destructive) { Task { await app.run { try await session.deleteAccount() } } }
            Button(L("Cancel"), role: .cancel) {}
        } message: { Text(L("Your profile, friends and location are erased for good. Cancel your subscription separately in Apple settings.")) }
    }

    private func group<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.quiet).padding(.leading, 18).accessibilityAddTraits(.isHeader)
            Block(content: content)
        }
        .padding(.top, 6)
    }

    private var access: String {
        switch app.location.status {
        case .authorizedAlways: L("Always")
        case .authorizedWhenInUse: L("While using")
        default: L("Off")
        }
    }
}

private func dateText(_ d: Date) -> String { d.formatted(.dateTime.day().month(.wide).year()) }

/// The one thing on this page that must stand out.
private struct PremiumCard: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    var body: some View {
        Button { app.sell("settings") } label: {
            VStack(alignment: .leading, spacing: 14) {
                Text(L("Search, see paths, bring everyone")).title(25)
                if let shop = session.shop {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(shop.list(for: shop.screen("settings"))) { f in
                            HStack(spacing: 11) { Image(systemName: icon(for: f.key)).font(.body.weight(.semibold)).foregroundStyle(Color.popThread).frame(width: 26); Text(f.title).font(.callout.weight(.medium)) }
                        }
                    }
                }
                Text(L("Choose a plan")).font(.headline).frame(maxWidth: .infinity, minHeight: 50).background(Color.accent, in: .capsule).foregroundStyle(Color.onAccent)
                if let shop = session.shop, let year = shop.plans.first(where: { $0.id == "year" }) {
                    let month = moneyText(Shop.monthly(year.price), shop.currency)
                    Text(L("From \(month) a month, billed yearly")).font(.footnote).frame(maxWidth: .infinity)
                }
            }
            .multilineTextAlignment(.leading).padding(20).foregroundStyle(Color.onPop).background(Color.pop, in: .rect(cornerRadius: 32))
        }
        .accessibilityIdentifier("subscription")
    }
}

struct SubPage<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 16) { content }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24).padding(.vertical, 12) }
            .scrollDismissesKeyboard(.interactively).navigationTitle(title)
    }
}

private struct ProfilePage: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var email = ""
    @State private var picked: PhotosPickerItem?
    @State private var uploading = false

    private var cleanEmail: String { email.trimmingCharacters(in: .whitespaces) }
    private var changed: Bool { name != session.me?.name || cleanEmail != session.me?.email ?? "" }

    var body: some View {
        SubPage(title: L("Profile")) {
            VStack(spacing: 6) {
                session.myAvatar(84).opacity(uploading ? 0.5 : 1).overlay { if uploading { Spinner().foregroundStyle(.white) } }
                PhotosPicker(selection: $picked, matching: .images) { Text(L("Choose photo")).frame(minHeight: 44) }
            }
            .frame(maxWidth: .infinity)
            Text(L("Name"))
            TextField(L("Name"), text: $name).textContentType(.name).submitLabel(.done).modifier(FieldStyle()).accessibilityIdentifier("name")
            Text(L("Email, optional"))
            TextField(L("Email, optional"), text: $email, prompt: Text(verbatim: "name@example.com")).keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled().modifier(FieldStyle())
            AsyncButton(L("Save")) {
                if await app.run({ try await session.save(name: name, email: cleanEmail) }) { app.say(L("Saved"), good: true); dismiss() }
            }
            .buttonStyle(.main).padding(.top, 10).disabled(!changed || name.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .onAppear { name = session.me?.name ?? ""; email = session.me?.email ?? "" }
        .onChange(of: picked) { _, item in
            guard let item else { return }
            uploading = true
            Task {
                defer { uploading = false }
                guard let data = try? await item.loadTransferable(type: Data.self), let jpeg = square(data) else { app.say(L("This photo can’t be used")); return }
                await app.run { try await session.setAvatar(jpeg) }
            }
        }
    }

    /// The middle of the photo, 512 by 512. Drawing it anew also drops the place where it was taken.
    private func square(_ data: Data) -> Data? {
        guard let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
        let k = 512 / min(image.size.width, image.size.height), w = image.size.width * k, h = image.size.height * k
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: .init(width: 512, height: 512), format: format)
            .jpegData(withCompressionQuality: 0.88) { _ in image.draw(in: .init(x: (512 - w) / 2, y: (512 - h) / 2, width: w, height: h)) }
    }
}

/// The plan and its price come from Apple at stage 6; the server knows only until when Premium works.
private struct PremiumPage: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    @Environment(\.openURL) private var openURL
    var body: some View {
        SubPage(title: L("Subscription")) {
            VStack(alignment: .leading, spacing: 12) {
                Text(L("Premium is on")).title(25)
                if let shop = session.shop {
                    ForEach(shop.list(for: shop.screen("settings"))) { f in
                        HStack(spacing: 11) { Image(systemName: "checkmark").font(.body.weight(.bold)).foregroundStyle(Color.popThread).frame(width: 24); Text(f.title).font(.callout.weight(.medium)) }
                    }
                }
            }
            .padding(22).frame(maxWidth: .infinity, alignment: .leading).foregroundStyle(Color.onPop).background(Color.pop, in: .rect(cornerRadius: 32))
            Block {
                let until = session.me?.premiumUntil
                RowLabel(title: L("Works until"), value: until.map(dateText) ?? L("No end date"), chevron: false)
            }
            if let until = session.me?.premiumUntil {
                Button(L("Manage or cancel")) { if let u = URL(string: "https://apps.apple.com/account/subscriptions") { openURL(u) } }.buttonStyle(.main(.soft))
                Text(L("If you cancel, Premium works until \(dateText(until)). Your friends stay.")).font(.subheadline).foregroundStyle(Color.quiet).padding(.horizontal, 4)
            }
            AsyncButton(L("Restore purchases")) { await app.restore() }.buttonStyle(.main(.text))
        }
    }
}

private struct NoticesPage: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    @AppStorage("noticeAccepted") private var accepted = true
    @AppStorage("noticeAsked") private var asked = true
    var body: some View {
        SubPage(title: L("Notifications")) {
            Block {
                Toggle(L("Friend accepted"), isOn: $accepted).frame(minHeight: 54)
                Divider()
                Toggle(L("Location requests"), isOn: $asked).frame(minHeight: 54)
            }
            .tint(.live)
            if let f = session.shop?.features.first(where: { $0.key == "alerts" }) {
                Block { Button { app.more("alerts") } label: { RowLabel(title: f.title, value: f.soon ? L("Soon") : "") }.buttonStyle(.press) }
            }
        }
    }
}

private struct BlockedPage: View {
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    @State private var people: [Person]?

    var body: some View {
        SubPage(title: L("Blocked people")) {
            if let people, !people.isEmpty {
                Block {
                    ForEach(people) { p in
                        HStack {
                            Text(p.name).frame(maxWidth: .infinity, alignment: .leading)
                            AsyncButton(L("Unblock")) { await app.run { try await session.unblock(p.id); self.people = try await session.blocked() } }.foregroundStyle(Color.accent)
                        }
                        .frame(minHeight: 54)
                    }
                }
            } else if people != nil {
                Text(L("You haven’t blocked anyone.")).foregroundStyle(Color.quiet)
            } else {
                Spinner().foregroundStyle(Color.quiet).frame(maxWidth: .infinity).padding(.top, 40)
            }
        }
        .task { await app.run { people = try await session.blocked() } }
    }
}
