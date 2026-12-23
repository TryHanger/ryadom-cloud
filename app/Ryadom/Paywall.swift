import Core
import SwiftUI

/// One screen for every occasion: the server sends the title, the list and the prices.
/// Prices are ours until the products exist in App Store Connect; then the amounts come from Apple (stage 6).
struct Paywall: View {
    var selling: Selling
    @Environment(AppState.self) private var app
    @Environment(Session.self) private var session
    @Environment(\.dynamicTypeSize) private var size
    @ScaledMetric(relativeTo: .caption2) private var tiny = 9.0 // smaller than the smallest system style
    @State private var plan: String?
    @State private var confirming = false

    var body: some View {
        ScrollViewReader { scroll in ScrollView {
            VStack(spacing: 0) {
                PopScene(kind: ["history", "search"].contains(selling.trigger) ? .pair : .many, least: 0.45).frame(height: 118)
                if let shop = session.shop { content(shop) } else { waiting }
            }
        }
        .scrollBounceBehavior(.basedOnSize).ignoresSafeArea(edges: .top)
        // on a small screen or with large text: the conditions of the chosen plan must be in sight
        .onChange(of: session.shop.flatMap { chosen($0)?.id }, initial: true) { _, id in if let id, plan != nil || id == "week" { withAnimation { scroll.scrollTo(id) } } }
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
        .onDisappear { if session.me?.premium != true { session.paywallClosed(selling.trigger, auto: selling.auto) } }
        .alert(L("Purchases are not connected yet"), isPresented: $confirming) {
            #if DEBUG
            Button(L("Turn on for testing")) { Task { await buy() } }
            #endif
            Button(L("Cancel"), role: .cancel) {}
        } message: { Text(L("Apple’s payment sheet will appear here. No money is charged now.")) }
    }

    private func chosen(_ shop: Shop) -> Shop.Plan? { shop.plans.first { $0.id == plan ?? shop.defaultPlan } ?? shop.plans.first }

    #if DEBUG
    private func buy() async {
        guard let shop = session.shop, let p = chosen(shop) else { return }
        guard await app.run({ try await session.buyForTest(plan: p.id, trigger: selling.trigger) }) else { return }
        switch selling.trigger {
        case "friend_limit": await app.invite()
        case "history":
            app.selling = nil
            if let id = app.selected { await app.showTrail(id) }
        case "search": app.selling = nil // the search page goes on by itself
        default:
            app.selling = nil
            app.say(L("Premium is on"), good: true)
        }
    }
    #endif

    private var waiting: some View {
        VStack(spacing: 16) {
            Spinner()
            Text(L("Loading prices…")).foregroundStyle(Color.quiet)
            AsyncButton(L("Try again")) { await session.loadShop() }.buttonStyle(.main(.soft))
        }
        .padding(24)
    }

    private func content(_ shop: Shop) -> some View {
        let screen = shop.screen(selling.trigger)
        return VStack(spacing: 14) {
            VStack(spacing: 6) {
                Text(screen?.title ?? "").title(29)
                Text(screen?.text ?? "").foregroundStyle(Color.quiet)
            }
            .multilineTextAlignment(.center)
            VStack(spacing: 7) { ForEach(shop.list(for: screen)) { feature($0) } }
            VStack(spacing: 8) { ForEach(shop.plans) { row($0, shop, on: $0.id == chosen(shop)?.id).id($0.id) } }
        }
        .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 8)
    }

    private func feature(_ f: Shop.Feature) -> some View {
        let icon = ["live": "mappin.and.ellipse", "friends": "person.2.fill", "battery": "battery.50percent", "search": "magnifyingglass", "history": "point.topleft.down.to.point.bottomright.curvepath", "places": "house.fill", "alerts": "bell.fill", "groups": "person.3.fill"][f.key] ?? "star.fill"
        return HStack(spacing: 12) {
            Image(systemName: icon).font(.body.weight(.medium)).foregroundStyle(Color.accent).frame(width: 30)
            Text(f.title).frame(maxWidth: .infinity, alignment: .leading)
            if f.soon {
                Text(L("Soon")).font(.footnote.weight(.semibold)).padding(.horizontal, 9).padding(.vertical, 3).background(Color.soft, in: .capsule)
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.live).accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func money(_ hundredths: Int, _ shop: Shop) -> String {
        let whole = hundredths % 100 == 0
        return (Decimal(hundredths) / 100).formatted(.currency(code: shop.currency).presentation(.narrow).precision(.fractionLength(whole ? 0 : 2)))
    }

    /// The sum that will be charged is the largest; comparisons are small, as Apple asks.
    private func row(_ p: Shop.Plan, _ shop: Shop, on: Bool) -> some View {
        let quiet = on ? Color.onAccent.opacity(0.85) : .quiet
        let month = (p.price + 11) / 12
        let monthly = money(month < 10000 ? month : (month + 99) / 100 * 100, shop) // cents only matter in small sums
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 10))
        return Button { withAnimation(.snappy(duration: 0.2)) { plan = p.id } } label: {
            layout {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(p.id == "week" ? L("Week") : p.id == "year" ? L("Year") : L("Forever")).font(.headline)
                        if p.save > 0 {
                            Text(L("Save \(p.save.formatted(.percent))")).font(.footnote.weight(.bold)).padding(.horizontal, 8).padding(.vertical, 2)
                                .foregroundStyle(Color(hex: 0x1A1440)).background(Color(hex: 0xFFE14A), in: .capsule)
                        }
                    }
                    if p.id == "year" { Text(L("compared with weekly")).font(.footnote).foregroundStyle(quiet) }
                    if p.limited, let end = shop.offerEndsAt { Countdown(end: end).font(.footnote).foregroundStyle(quiet) }
                }
                if !size.isAccessibilitySize { Spacer(minLength: 0) }
                VStack(alignment: size.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                    Text(money(p.price, shop)).font(.display(21, .title3)).tracking(-0.7)
                    if let then = p.then { Text(L("then \(money(then, shop)) a week")).font(.system(size: tiny)).foregroundStyle(quiet) }
                    if let old = p.instead { Text(money(old, shop)).strikethrough().font(.footnote).foregroundStyle(quiet).accessibilityLabel(L("Later \(money(old, shop))")) }
                    if p.id == "year" { Text(L("\(monthly) a month")).font(.footnote).foregroundStyle(quiet) }
                }
            }
            .lineLimit(size.isAccessibilitySize ? nil : 1).minimumScaleFactor(0.75)
            .padding(.horizontal, 16).padding(.vertical, 7).frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
            .foregroundStyle(on ? Color.onAccent : .ink).background(on ? Color.accent : .card, in: .rect(cornerRadius: 22))
        }
        .buttonStyle(.press).accessibilityElement(children: .combine).accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton).accessibilityIdentifier("plan-" + p.id)
    }

    private func bottom(_ shop: Shop) -> some View {
        VStack(spacing: 4) {
            if let p = chosen(shop) {
                Button(p.id == "week" ? L("Start for \(money(p.price, shop))") : L("Buy for \(money(p.price, shop))")) {
                    session.track("paywall_buy", trigger: selling.trigger, plan: p.id)
                    confirming = true
                }
                .buttonStyle(.main).accessibilityIdentifier("buy")
            }
            HStack(spacing: 12) {
                AsyncButton(L("Restore")) { await app.run { try await session.loadMe(); app.say(session.me?.premium == true ? L("Premium is on") : L("No purchases found"), good: session.me?.premium == true) } }
                    .font(.footnote).underline().foregroundStyle(Color.quiet).frame(minHeight: 44)
                LegalLinks()
            }
            .lineLimit(size.isAccessibilitySize ? nil : 1).minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 20).padding(.top, 10).background(Color.ground)
    }
}

/// The offer really ends: when the time is up, the server gives the ordinary price.
private struct Countdown: View {
    var end: Date
    @Environment(Session.self) private var session
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { t in
            let left = max(0, Int(end.timeIntervalSince(t.date))), h = left / 3600
            let clock = String(format: "%02d:%02d:%02d", h % 24, left / 60 % 60, left % 60)
            Text(h >= 24 ? L("\(String(h / 24)) d \(clock) left") : L("\(clock) left")).monospacedDigit()
        }
        .task(id: end) {
            try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow) + 1))
            if !Task.isCancelled { await session.loadShop() }
        }
    }
}
