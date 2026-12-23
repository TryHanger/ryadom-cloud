#if DEBUG
import Core
import SwiftUI

/// Test version only: when iOS woke the app and whether the point left. Never where the person was.
@MainActor @Observable final class Journal {
    static let shared = Journal()

    struct Line: Codable, Identifiable {
        var id = UUID()
        var at = Date.now
        var why: String
        var open: Bool? // unknown while the app is only starting
        var battery: Int
        var saving: Bool
        var age: Int?
        var accuracy: Int?
        var result: String?
    }

    private(set) var lines: [Line] = []
    @ObservationIgnored private let file = URL.applicationSupportDirectory.appending(path: "journal.json")

    private init() {
        lines = (try? JSONDecoder().decode([Line].self, from: Data(contentsOf: file))) ?? []
    }

    func add(_ why: String, age: Double? = nil, accuracy: Double? = nil, result: Session.Outcome? = nil) {
        if why == "live", result == .skipped { return } // about one a second while the app is open
        lines.append(Line(why: why, open: why == "start" ? nil : UIApplication.shared.applicationState == .active,
                          battery: Int((UIDevice.current.batteryLevel * 100).rounded()), saving: ProcessInfo.processInfo.isLowPowerModeEnabled,
                          age: age.map { Int($0) }, accuracy: accuracy.map { Int($0) }, result: result?.rawValue))
        if lines.count > 3000 { lines.removeFirst(lines.count - 3000) }
        try? FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
        // writable while the phone is locked in a pocket
        try? JSONEncoder().encode(lines).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func clear() { lines = []; try? FileManager.default.removeItem(at: file) }

    var text: String { lines.map(Self.row).joined(separator: "\n") }

    static func row(_ l: Line) -> String {
        [l.at.formatted(.iso8601), l.why, l.open.map { $0 ? "open" : "background" }, l.battery < 0 ? nil : "\(l.battery)%", l.saving ? "low power" : nil,
         l.age.map { "age \($0)s" }, l.accuracy.map { "±\($0)m" }, l.result].compactMap { $0 }.joined(separator: " · ")
    }
}

struct JournalPage: View {
    private var journal = Journal.shared
    var body: some View {
        SubPage(title: L("Test journal")) {
            Text(L("When iPhone woke the app and whether your point was sent. Your places are not written here.")).foregroundStyle(Color.quiet)
            ShareLink(item: journal.text) { Text(L("Send the journal")) }.buttonStyle(.main)
            Button(L("Clear")) { journal.clear() }.buttonStyle(.main(.text))
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(journal.lines.reversed()) { Text(verbatim: Journal.row($0)).font(.footnote.monospaced()) }
            }
            .accessibilityIdentifier("journal")
        }
    }
}
#endif
