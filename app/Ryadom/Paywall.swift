import Core
import SwiftUI

/// One screen for every occasion: the server sends the title, the list and the prices.
/// Prices are ours until the products exist in App Store Connect; then the amounts come from Apple (stage 6).
/// Choosing a plan must not move anything: every line that depends on the plan keeps the room of its longest text.
struct Paywall: View {
    var selling: Selling
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    @Environment(\.dynamicTypeSize) private var size
    @State private var plan: String?
    @State private var confirming = false
    @State private var failed = false

    var body: some View {
        GeometryReader { g in
            let tight = g.size.height < 560 // iPhone SE
            ScrollView {
                VStack(spacing: 0) {
                    if let shop = session.shop {
                        if !size.isAccessibilitySize { PopScene(kind: picture(shop)).frame(minHeight: tight ? 84 : 96, maxHeight: .infinity).clipped() }
                        content(shop, tight).fixedSize(horizontal: false, vertical: true)
                    } else { waiting }
                }
                .frame(minHeight: g.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { if let shop = session.shop { bottom(shop) } }
        .overlay(alignment: .topTrailing) {
            Button { app.selling = nil } label: { Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44).background(Color.card, in: .circle) }
                .buttonStyle(.press).accessibilityLabel(L("Close")).accessibilityIdentifier("close-offer").padding(16)
        }
        .look().overlay(alignment: .top) { Toast() }
        .presentationDragIndicator(.visible)
        .sensoryFeedback(.selection, trigger: plan)
        .task { await session.loadShop() }
        .onAppear { session.paywallShown(selling.trigger, auto: selling.auto) }
        .onDisappear { if session.me?.premium != true, session.paidPlan == nil { session.paywallClosed(selling.trigger, auto: selling.auto) } }
        .alert(L("Purchases are not connected yet"), isPresented: $confirming) {
            #if DEBUG
            Button(L("Turn on for testing")) { Task { await buy() } }
            Button(L("Show a payment error")) { withAnimation { failed = true } }
            #endif
            Button(L("Cancel"), role: .cancel) {}
        } message: { Text(L("Apple’s payment sheet will appear here. No money is charged now.")) }
    }

    private func chosen(_ shop: Shop) -> Shop.Plan? { shop.plans.first { $0.id == plan ?? shop.defaultPlan } ?? shop.plans.first }

    private func picture(_ shop: Shop) -> PopScene.Kind {
        switch shop.screen(selling.trigger)?.feature {
        case "search": .search
        case "history": .path
        default: .many
        }
    }

    #if DEBUG
    private func buy() async {
        guard let shop = session.shop, let p = chosen(shop) else { return }
        do { try await session.buyForTest(plan: p.id, trigger: selling.trigger) } catch { withAnimation { failed = true }; return }
        switch selling.trigger {
        case "friend_limit": await app.invite()
        case "history":
            app.selling = nil
            if let id = app.selected { await app.showTrail(id) }
        case "search": app.selling = nil // the search page goes on by itself
        default:
            app.selling = nil
            if session.phase == .signedIn { app.say(L("Premium is on"), good: true) } // before signing in the next page says it
        }
    }
    #endif

    private var waiting: some View {
        VStack(spacing: 16) {
            Spinner()
            Text(L("Loading prices…")).foregroundStyle(Color.quiet)
            AsyncButton(L("Try again")) { await session.loadShop() }.buttonStyle(.main(.soft))
        }
        .padding(24).padding(.top, 60).frame(maxHeight: .infinity)
    }

    @ViewBuilder private func content(_ shop: Shop, _ tight: Bool) -> some View {
        let screen = shop.screen(selling.trigger), large = size.isAccessibilitySize
        VStack(alignment: large ? .leading : .center, spacing: tight ? 10 : 14) {
            Text(screen?.title ?? "").title(tight ? 23 : 26).multilineTextAlignment(large ? .leading : .center)
                .padding(.trailing, large ? 52 : 0) // the close button
            if large { plans(shop) }
            VStack(spacing: tight ? 5 : 9) { ForEach(shop.list(for: screen)) { perk($0, tight ? 30 : 38) } }
            if !large { plans(shop) }
        }
        .padding(.horizontal, 20).padding(.top, large ? 24 : tight ? 10 : 16).padding(.bottom, tight ? 4 : 10)
    }

    private func plans(_ shop: Shop) -> some View {
        VStack(spacing: 8) { ForEach(shop.plans) { row($0, shop, on: $0.id == chosen(shop)?.id) } }
    }

    private func perk(_ f: Shop.Feature, _ side: CGFloat) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon(for: f.key)).font(.system(size: side * 0.45, weight: .semibold)).foregroundStyle(Color.accent).frame(width: side, height: side).background(Color.accentSoft, in: .rect(cornerRadius: side * 0.32))
            Text(f.title).font(.callout.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading)
            if f.soon { Text(L("Soon")).font(.footnote.weight(.semibold)).padding(.horizontal, 9).padding(.vertical, 3).background(Color.soft, in: .capsule) }
        }
        .accessibilityElement(children: .combine)
    }

    private func money(_ hundredths: Int, _ shop: Shop) -> String { moneyText(hundredths, shop.currency) }

    private func row(_ p: Shop.Plan, _ shop: Shop, on: Bool) -> some View {
        Button { plan = p.id; failed = false } label: {
            HStack(spacing: 11) {
                Circle().strokeBorder(on ? Color.accent : .quiet, lineWidth: on ? 7 : 2).frame(width: 22, height: 22)
                let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 8))
                layout {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 8) {
                            Text(p.id == "week" ? L("Week") : p.id == "year" ? L("Year") : L("Forever")).font(.headline)
                            if p.save > 0 {
                                Text(L("Save \(p.save.formatted(.percent))")).font(.caption.weight(.bold)).padding(.horizontal, 8).padding(.vertical, 2)
                                    .foregroundStyle(Color.night).background(Color.lemon, in: .capsule)
                            }
                        }
                        under(p, shop).font(.caption).foregroundStyle(Color.ink)
                    }
                    if !size.isAccessibilitySize { Spacer(minLength: 0) }
                    Text(money(p.price, shop)).font(.display(20, .title3)).tracking(-0.6).monospacedDigit()
                }
                .lineLimit(size.isAccessibilitySize ? nil : 1).minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 14).padding(.vertical, 8).frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
            .foregroundStyle(Color.ink).background(on ? Color.accentSoft : .card, in: .rect(cornerRadius: 19))
            .overlay { RoundedRectangle(cornerRadius: 19).strokeBorder(on ? Color.accent : .hairline, lineWidth: on ? 2.5 : 1.5) }
        }
        .buttonStyle(.press).accessibilityElement(children: .combine).accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton).accessibilityIdentifier("plan-" + p.id)
    }

    @ViewBuilder private func under(_ p: Shop.Plan, _ shop: Shop) -> some View {
        if let then = p.then { Text(L("Then \(money(then, shop)) a week")) }
        else if p.id == "year" {
            let month = money(Shop.monthly(p.price), shop)
            Text(L("Works out to \(month) a month"))
        }
        else if p.limited, let end = shop.offerEndsAt, let later = p.instead { Countdown(end: end, later: money(later, shop)) }
        else { Text(L("One payment")) }
    }

    private func promise(_ p: Shop.Plan, _ shop: Shop) -> String {
        let price = money(p.price, shop)
        return switch selling.trigger {
        case "search", "onboarding": L("Search by number for \(price)")
        case "history": L("See paths for \(price)")
        case "friend_limit": L("Invite more for \(price)")
        default: L("Get Premium for \(price)")
        }
    }

    /// What will be charged and when, next to the button, as Apple asks.
    private func terms(_ p: Shop.Plan, _ shop: Shop) -> String {
        let price = money(p.price, shop)
        if let then = p.then { return L("\(price), then \(money(then, shop)) a week, auto-renews") }
        return p.id == "year" ? L("\(price) a year, auto-renews") : L("\(price) once, never renews")
    }

    private func bottom(_ shop: Shop) -> some View {
        VStack(spacing: 7) {
            if failed {
                StatusCard(icon: "exclamationmark.triangle", title: L("Payment didn’t go through"), text: L("You weren’t charged. Try again or check your payment method in Apple settings."), color: .danger)
                    .accessibilityIdentifier("payment-failed")
            }
            if let p = chosen(shop) {
                Button {
                    session.track("paywall_buy", trigger: selling.trigger, plan: p.id)
                    failed = false
                    confirming = true
                } label: { oneOf(shop, p) { promise($0, shop) } }
                .buttonStyle(.main).accessibilityLabel(promise(p, shop)).accessibilityIdentifier("buy")
                oneOf(shop, p) { terms($0, shop) }.font(.footnote).multilineTextAlignment(.center)
            }
            let links = size.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 16))
            links {
                AsyncButton(L("Restore purchases")) { await app.restore() }
                Button(L("Terms")) { app.say(L("Terms will be written before launch")) }
                Button(L("Privacy")) { app.say(L("The policy will be written before launch")) }
            }
            .font(.footnote).underline().foregroundStyle(Color.quiet).frame(minHeight: 40)
            .lineLimit(size.isAccessibilitySize ? nil : 1).minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 20).padding(.top, 10).background(Color.ground)
    }

    /// The text of the chosen plan in the room of the largest one.
    private func oneOf(_ shop: Shop, _ on: Shop.Plan, _ text: @escaping (Shop.Plan) -> String) -> some View {
        ZStack { ForEach(shop.plans) { p in Text(text(p)).opacity(p.id == on.id ? 1 : 0).accessibilityHidden(p.id != on.id) } }
    }
}

func icon(for feature: String) -> String {
    ["live": "mappin.and.ellipse", "friends": "person.2.fill", "battery": "battery.50percent", "search": "magnifyingglass", "history": "point.topleft.down.to.point.bottomright.curvepath", "places": "house.fill", "alerts": "bell.fill", "groups": "person.3.fill"][feature] ?? "star.fill"
}

func moneyText(_ hundredths: Int, _ currency: String) -> String {
    (Decimal(hundredths) / 100).formatted(.currency(code: currency).presentation(.narrow).precision(.fractionLength(hundredths % 100 == 0 ? 0 : 2)))
}

/// The offer really ends: when the time is up, the server gives the ordinary price.
private struct Countdown: View {
    var end: Date
    var later: String
    @Environment(Session.self) private var session
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { t in
            let left = max(0, Int(end.timeIntervalSince(t.date))), h = left / 3600
            let clock = String(format: "%02d:%02d:%02d", h % 24, left / 60 % 60, left % 60)
            Text(h >= 24 ? L("\(String(h / 24)) d \(clock) left, then \(later)") : L("\(clock) left, then \(later)")).monospacedDigit()
        }
        .task(id: end) {
            try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow) + 1))
            if !Task.isCancelled { await session.loadShop() }
        }
    }
}
