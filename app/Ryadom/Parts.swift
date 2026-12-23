import Core
import SwiftUI

/// Works once at a time: no double purchases or double sign-ins.
struct AsyncButton<Label: View>: View {
    var action: () async -> Void
    @ViewBuilder var label: Label
    @State private var busy = false
    /// Shown only when the answer takes longer than a blink.
    @State private var slow = false
    var body: some View {
        Button {
            guard !busy else { return }
            busy = true
            let timer = Task { try? await Task.sleep(for: .milliseconds(350)); if !Task.isCancelled { slow = true } }
            Task { await action(); timer.cancel(); busy = false; slow = false }
        } label: { label.opacity(slow ? 0.2 : 1).overlay { if slow { Spinner() } } }
        .allowsHitTesting(!busy)
    }
}

/// Takes the colour of the text around it, unlike ProgressView.
struct Spinner: View {
    var body: some View {
        TimelineView(.animation) { t in
            Circle().trim(from: 0, to: 0.7).stroke(style: .init(lineWidth: 2.5, lineCap: .round)).frame(width: 20, height: 20)
                .rotationEffect(.degrees(t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 360))
        }
        .accessibilityLabel(L("Loading"))
    }
}

/// How much charge the friend's phone had together with the last point.
struct BatteryLabel: View {
    var point: Point
    var body: some View {
        if let b = point.battery {
            let charging = point.charging == true, percent = b.formatted(.percent)
            let icon = charging ? "battery.100percent.bolt" : b <= 10 ? "battery.0percent" : b <= 35 ? "battery.25percent" : b <= 60 ? "battery.50percent" : b <= 85 ? "battery.75percent" : "battery.100percent"
            HStack(spacing: 5) { Image(systemName: icon); Text(percent).monospacedDigit() }
                .foregroundStyle(b <= 20 && !charging ? Color.danger : .quiet).lineLimit(1).fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(charging ? L("Battery \(percent), charging") : L("Battery \(percent)")).accessibilityIdentifier("battery")
        }
    }
}

extension AsyncButton where Label == Text {
    init(_ title: String, action: @escaping () async -> Void) { self.init(action: action) { Text(title) } }
}

struct Avatar: View {
    var name: String
    var color: Color
    var photo: Data?
    var size: CGFloat = 48
    /// The whole word, for “You” before there is a name.
    var whole = false

    var body: some View {
        ZStack {
            color
            if let photo, let image = UIImage(data: photo) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Text(whole ? name : name.first.map { String($0).uppercased() } ?? "?").font(.custom("Geologica-SemiBold", fixedSize: size * (whole ? 0.3 : 0.4))).foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size).clipShape(.circle).accessibilityHidden(true)
    }
}

extension Session {
    func avatar(_ f: Friend, _ size: CGFloat = 48) -> Avatar { Avatar(name: f.name, color: .person(f.id), photo: avatars[f.id], size: size) }
    func myAvatar(_ size: CGFloat = 48) -> Avatar { Avatar(name: me?.name ?? "", color: .mine, photo: me.flatMap { avatars[$0.id] }, size: size) }
}

/// Avatar with a gap and a ring in the person's colour.
struct Ringed: View {
    var avatar: Avatar
    var gap: CGFloat = 3
    var ground = Color.card
    var body: some View {
        avatar.padding(gap).background(ground, in: .circle).padding(gap).background(avatar.color, in: .circle)
    }
}

/// Two people and what lies between them. Dotted until both agree.
struct ThreadLine: View {
    var from: Avatar
    var to: Avatar?
    var middle = ""
    var waiting = false
    var color = Color.accent
    var ground = Color.card
    @Environment(\.accessibilityReduceMotion) private var calm
    @State private var drawn = false

    var body: some View {
        HStack(spacing: -1) {
            Ringed(avatar: from, ground: ground)
            half(color, blend, .leading)
            if !middle.isEmpty {
                Text(middle).font(.display(30)).tracking(-1.2).lineLimit(1).fixedSize().padding(.horizontal, 10).foregroundStyle(Color.ink)
                    .contentTransition(.numericText()).animation(calm ? nil : .snappy, value: middle)
            }
            half(blend, to?.color ?? color, .trailing)
            if let to { Ringed(avatar: to, ground: ground) } else {
                Image(systemName: "plus").font(.title2).foregroundStyle(color)
                    .frame(width: from.size + 12, height: from.size + 12)
                    .overlay { Circle().strokeBorder(color, style: .init(lineWidth: 3, dash: [7, 6])) }
            }
        }
        .accessibilityHidden(true)
        .onAppear { withAnimation(calm ? nil : .easeOut(duration: 0.5)) { drawn = true } }
    }

    private var blend: Color { to.map { Color(UIColor(color).mixed(with: UIColor($0.color))) } ?? color }

    @ViewBuilder private func half(_ a: Color, _ b: Color, _ edge: Alignment) -> some View {
        if waiting {
            Line().stroke(edge == .leading ? a : b, style: .init(lineWidth: 6, lineCap: .round, dash: [0.1, 12])).frame(height: 6).padding(.horizontal, 6)
        } else {
            LinearGradient(colors: [a, b], startPoint: .leading, endPoint: .trailing).frame(height: 6)
                .scaleEffect(x: drawn ? 1 : 0, anchor: edge == .leading ? .leading : .trailing) // the thread grows from both people
        }
    }

    private struct Line: Shape {
        func path(in r: CGRect) -> Path { Path { $0.move(to: .init(x: r.minX, y: r.midY)); $0.addLine(to: .init(x: r.maxX, y: r.midY)) } }
    }
}

extension UIColor {
    func mixed(with other: UIColor, by k: CGFloat = 0.5) -> UIColor {
        UIColor { t in
            var a = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(0)), b = a
            self.resolvedColor(with: t).getRed(&a.0, green: &a.1, blue: &a.2, alpha: &a.3)
            other.resolvedColor(with: t).getRed(&b.0, green: &b.1, blue: &b.2, alpha: &b.3)
            return UIColor(red: a.0 + (b.0 - a.0) * k, green: a.1 + (b.1 - a.1) * k, blue: a.2 + (b.2 - a.2) * k, alpha: 1)
        }
    }
}

/// Drawing for the first screens and the paywall: people joined by threads on a lemon map.
/// The others are stock portraits (Unsplash licence), never real friends; I am my own photo as soon as there is one.
struct PopScene: View {
    enum Kind { case pair, many, me }
    var kind: Kind
    var least = 0.7
    @Environment(Session.self) private var session

    private var people: [(x: CGFloat, y: CGFloat, name: String, color: Color)] {
        let me = Color.mine, anna = Color(hex: 0xD92E68)
        return switch kind {
        case .pair: [(134, 228, L("You"), me), (260, 134, "anya", anna)]
        case .many: [(196, 196, L("You"), me), (276, 100, "anya", anna), (70, 214, "max", Color(hex: 0x0B7F75)), (326, 226, "timur", Color(hex: 0x6C4BE0)), (100, 100, "olya", Color(hex: 0xBF5600))]
        case .me: [(196, 176, L("You"), me)]
        }
    }

    var body: some View {
        let mine = session.me.flatMap { session.avatars[$0.id] }.flatMap(UIImage.init(data:))
        Canvas { g, size in
            let k = min(size.width / 393, max(least, size.height / 330)) // everyone stays inside, the map goes on around
            g.translateBy(x: (size.width - 393 * k) / 2, y: (size.height - 330 * k) / 2)
            g.scaleBy(x: k, y: k)
            g.fill(Path(CGRect(x: -400, y: -400, width: 1200, height: 1200)), with: .color(.pop))
            var roads = Path()
            for i in -3...6 { let y = CGFloat(i) * 98 + 8; roads.move(to: .init(x: -220, y: y)); roads.addLine(to: .init(x: 620, y: y - 128)) }
            for i in -2...4 { let x = CGFloat(i) * 120 + 20; roads.move(to: .init(x: x, y: -200)); roads.addLine(to: .init(x: x + 138, y: 500)) }
            g.stroke(roads, with: .color(.popRoad), lineWidth: 12)
            g.stroke(Path { $0.move(to: .init(x: -220, y: 330)); $0.addCurve(to: .init(x: 250, y: 292), control1: .init(x: -60, y: 210), control2: .init(x: 130, y: 330)); $0.addCurve(to: .init(x: 620, y: 300), control1: .init(x: 370, y: 254), control2: .init(x: 400, y: 236)) }, with: .color(.popRiver), lineWidth: 34)
            let me = people[0], from = CGPoint(x: me.x, y: me.y)
            if kind == .me {
                for r in [104.0, 70.0] { g.fill(Path(ellipseIn: CGRect(x: me.x - r, y: me.y - r, width: r * 2, height: r * 2)), with: .color(.popThread.opacity(0.15))) }
            }
            for p in people.dropFirst() {
                let to = CGPoint(x: p.x, y: p.y)
                g.stroke(Path { $0.move(to: from); $0.addLine(to: to) }, with: .linearGradient(Gradient(colors: [.popThread, p.color]), startPoint: from, endPoint: to), lineWidth: 7)
            }
            for p in people {
                for (r, c) in [(38.0, p.color), (34.0, Color.white), (31.0, p.color)] { g.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)), with: .color(c)) }
                let isMe = p.x == me.x && p.y == me.y
                if let photo = isMe ? mine : UIImage(named: "portrait-" + p.name) {
                    let k = 62 / min(photo.size.width, photo.size.height), w = photo.size.width * k, h = photo.size.height * k
                    var round = g
                    round.clip(to: Path(ellipseIn: CGRect(x: p.x - 31, y: p.y - 31, width: 62, height: 62)))
                    round.draw(Image(uiImage: photo), in: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h))
                } else {
                    g.draw(Text(p.name).font(.custom("Geologica-SemiBold", fixedSize: 19)).foregroundStyle(.white), at: .init(x: p.x, y: p.y))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

struct CodeField: View {
    @Environment(Session.self) private var session
    @Binding var text: String
    @Binding var error: String
    var focus = false
    var body: some View {
        VStack(spacing: 14) {
            ThreadLine(from: session.me == nil ? Avatar(name: L("You"), color: .mine, size: 62, whole: true) : session.myAvatar(62), waiting: true, color: .popThread, ground: .pop)
            HStack(spacing: 4) {
                CodeInput(text: $text, focus: focus)
                // the system button: iPhone does not ask for permission to read the clipboard
                PasteButton(payloadType: String.self) { copied in
                    Task { @MainActor in
                        if let code = copied.lazy.compactMap({ InviteCode.find(in: $0) ?? InviteCode($0) }).first { error = ""; text = code.text }
                        else { error = L("There’s no code in what you copied") }
                    }
                }
                .labelStyle(.iconOnly).buttonBorderShape(.capsule).tint(.mine)
            }
            .padding(.horizontal, 12).frame(height: 64).background(Color.card, in: .rect(cornerRadius: 22))
        }
        .padding(22).background(Color.pop, in: .rect(cornerRadius: 36))
    }
}

/// Capitals appear in the same keystroke. A SwiftUI field rewritten from onChange loses letters typed quickly.
private struct CodeInput: UIViewRepresentable {
    @Binding var text: String
    var focus: Bool

    func makeUIView(context: Context) -> UITextField {
        let f = UITextField()
        f.delegate = context.coordinator
        f.placeholder = "7K2M9QXD"
        f.textAlignment = .center
        f.textColor = UIColor(Color.ink)
        f.tintColor = UIColor(Color.accent)
        f.font = UIFontMetrics(forTextStyle: .title1).scaledFont(for: UIFont(name: "Geologica-SemiBold", size: 30) ?? .boldSystemFont(ofSize: 30))
        f.adjustsFontForContentSizeCategory = true
        f.adjustsFontSizeToFitWidth = true
        f.minimumFontSize = 17
        f.autocapitalizationType = .allCharacters
        f.autocorrectionType = .no
        f.spellCheckingType = .no
        f.keyboardType = .asciiCapable
        f.accessibilityLabel = L("Invite code")
        f.accessibilityIdentifier = "code"
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if focus { Task { try? await Task.sleep(for: .milliseconds(450)); f.becomeFirstResponder() } } // after the page has slid in
        return f
    }

    func updateUIView(_ f: UITextField, context: Context) {
        context.coordinator.text = $text
        if f.text != text { f.text = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    @MainActor final class Coordinator: NSObject, UITextFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func textField(_ f: UITextField, shouldChangeCharactersIn range: NSRange, replacementString new: String) -> Bool {
            if new.count > 9, let code = InviteCode.find(in: new) { // a whole message was pasted
                f.text = code.text
                text.wrappedValue = code.text
                return false
            }
            let old = (f.text ?? "") as NSString
            let head = old.substring(to: range.location) + new
            let nice = InviteCode.format(head + old.substring(from: NSMaxRange(range)))
            f.text = nice
            // the cursor stays after the letters it was after
            let at = min(InviteCode.format(head).count, nice.count)
            if let p = f.position(from: f.beginningOfDocument, offset: at) { f.selectedTextRange = f.textRange(from: p, to: p) }
            text.wrappedValue = nice
            return false
        }

        func textFieldShouldReturn(_ f: UITextField) -> Bool { f.resignFirstResponder(); return true }
    }
}

@MainActor func hideKeyboard() { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }

/// The country code is already there, the groups and the flag appear while typing.
struct PhoneField: View {
    @Binding var text: String
    var id: String
    var focus = false
    @Environment(\.isEnabled) private var enabled
    static let region = Locale.current.region?.identifier ?? ""

    var body: some View {
        let start = PhoneNumber.start(region: Self.region)
        HStack(spacing: 10) {
            Group {
                if let flag = PhoneNumber(text).flag { Text(flag).font(.title2) } else { Image(systemName: "phone.fill").foregroundStyle(Color.quiet) }
            }
            .frame(width: 32).accessibilityHidden(true)
            PhoneInput(text: $text, id: id, focus: focus)
            if enabled, text.count > start.count {
                Button { text = start } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Color.quiet).frame(width: 44, height: 44) }
                    .accessibilityLabel(L("Clear")).accessibilityIdentifier("clear-number")
            }
        }
        .frame(height: 64).padding(.leading, 14).padding(.trailing, 6)
        .background(Color.card, in: .rect(cornerRadius: 20))
        .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(Color.hairline, lineWidth: 1.5) }
        .onAppear { if text.isEmpty { text = start } }
    }
}

private struct PhoneInput: UIViewRepresentable {
    @Binding var text: String
    var id: String
    var focus: Bool

    func makeUIView(context: Context) -> UITextField {
        let f = UITextField()
        f.delegate = context.coordinator
        f.textColor = UIColor(Color.ink)
        f.tintColor = UIColor(Color.accent)
        f.font = UIFontMetrics(forTextStyle: .title2).scaledFont(for: UIFont(name: "Geologica-SemiBold", size: 23) ?? .boldSystemFont(ofSize: 23))
        f.adjustsFontForContentSizeCategory = true
        f.adjustsFontSizeToFitWidth = true
        f.minimumFontSize = 15
        f.keyboardType = .phonePad
        f.textContentType = .telephoneNumber
        f.accessibilityLabel = L("Phone number")
        f.accessibilityIdentifier = id
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if focus { Task { try? await Task.sleep(for: .milliseconds(450)); f.becomeFirstResponder() } } // after the page has slid in
        return f
    }

    func updateUIView(_ f: UITextField, context: Context) {
        context.coordinator.text = $text
        f.isEnabled = context.environment.isEnabled
        f.alpha = f.isEnabled ? 1 : 0.6
        if f.text != text { f.text = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    @MainActor final class Coordinator: NSObject, UITextFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func textField(_ f: UITextField, shouldChangeCharactersIn range: NSRange, replacementString new: String) -> Bool {
            let old = (f.text ?? "") as NSString, digits = { (s: String) in s.filter(\.isNumber).count }
            if digits(new) >= 10 { return set(f, PhoneNumber(new, region: PhoneField.region).text) } // pasted or suggested by the iPhone
            // a plus typed out of habit: the person starts from the country code
            if new == "+" { return digits(old as String) <= digits(PhoneNumber.start(region: PhoneField.region)) ? set(f, "+") : false }
            var head = old.substring(to: range.location)
            if new.isEmpty, digits(old.substring(with: range)) == 0, let i = head.lastIndex(where: \.isNumber) { head = String(head[..<i]) } // a space goes with its digit
            head += new
            return set(f, PhoneNumber(head + old.substring(from: NSMaxRange(range))).text, after: digits(head))
        }

        /// The cursor stays after the digit it was after.
        private func set(_ f: UITextField, _ nice: String, after digits: Int = .max) -> Bool {
            f.text = nice
            var at = 0, seen = 0
            for c in nice { if c.isNumber { if seen == digits { break }; seen += 1 }; at += 1 }
            if at > 0, at < nice.count, Array(nice)[at - 1] == " " { at -= 1 }
            if let p = f.position(from: f.beginningOfDocument, offset: at) { f.selectedTextRange = f.textRange(from: p, to: p) }
            text.wrappedValue = nice
            return false
        }
    }
}

struct FieldStyle: ViewModifier {
    func body(content: Content) -> some View {
        content.font(.title3).padding(.horizontal, 18).frame(minHeight: 58)
            .background(Color.card, in: .rect(cornerRadius: 20))
            .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(Color.hairline, lineWidth: 1.5) }
    }
}

struct ErrorLine: View {
    var text: String
    var body: some View { Text(text).font(.subheadline).foregroundStyle(Color.danger).frame(maxWidth: .infinity, minHeight: 21, alignment: .leading)
        .sensoryFeedback(.error, trigger: text) { _, now in !now.isEmpty }
        .onChange(of: text) { _, now in if !now.isEmpty { AccessibilityNotification.Announcement(now).post() } }
    }
}

/// White rounded block of rows.
struct Block<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) { content }.padding(.horizontal, 18).background(Color.card, in: .rect(cornerRadius: 26))
    }
}

struct RowLabel: View {
    var icon: String?
    var tile = Color(hex: 0x5A5480)
    var title: String
    var sub = ""
    var value = ""
    var chevron = true
    var danger = false
    var body: some View {
        HStack(spacing: 13) {
            if let icon { Image(systemName: icon).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white).frame(width: 32, height: 32).background(tile, in: .rect(cornerRadius: 10)) }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).foregroundStyle(danger ? Color.danger : .ink)
                if !sub.isEmpty { Text(sub).font(.footnote).foregroundStyle(Color.quiet) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !value.isEmpty { Text(value).foregroundStyle(Color.quiet).multilineTextAlignment(.trailing) }
            if chevron { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Color.quiet) }
        }
        .multilineTextAlignment(.leading).frame(minHeight: 54).contentShape(.rect)
    }
}

/// A switch that changes only after the server agreed.
struct ServerToggle: View {
    var title: String
    var sub = ""
    var isOn: Bool
    var change: (Bool) async -> Void
    @State private var wanted: Bool?
    var body: some View {
        Toggle(isOn: Binding(get: { wanted ?? isOn }, set: { v in
            guard wanted == nil else { return }
            wanted = v
            Task { await change(v); wanted = nil }
        })) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if !sub.isEmpty { Text(sub).font(.footnote).foregroundStyle(Color.quiet) }
            }
        }
        .padding(.vertical, sub.isEmpty ? 0 : 6).tint(.live).frame(minHeight: 54)
    }
}

/// Distance in a straight line, rounded: it is not navigation.
func distanceText(_ m: Double) -> String {
    if m < 975 { return Measurement(value: (m / 50).rounded() * 50, unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .asProvided)) }
    return Measurement(value: m / 1000, unit: UnitLength.kilometers).formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(m < 100_000 ? 1 : 0))))
}
