import Core
import CoreMotion
import UIKit

/// On foot, by bike or by car: iPhone knows it by itself and remembers the last days.
@MainActor final class MotionSensor {
    private let sensor = CMMotionActivityManager()
    private let queue = OperationQueue()

    /// iOS shows its question once, and only while the app is on screen.
    func ask() async {
        guard CMMotionActivityManager.authorizationStatus() == .notDetermined, UIApplication.shared.applicationState == .active else { return }
        _ = await read(from: .now.addingTimeInterval(-60), to: .now)
    }

    /// Without permission the way is shown just as a way.
    func moves(from: Date, to: Date) async -> [Move] {
        guard CMMotionActivityManager.authorizationStatus() == .authorized else { return [] }
        return await read(from: from, to: to)
    }

    private func read(from: Date, to: Date) async -> [Move] {
        guard CMMotionActivityManager.isActivityAvailable() else { return [] }
        return await withCheckedContinuation { c in
            sensor.queryActivityStarting(from: from, to: to, to: queue) { @Sendable list, _ in // on its own queue, not on the main one
                c.resume(returning: Self.join(list ?? [], end: to))
            }
        }
    }

    /// Every record is true until the next one.
    private nonisolated static func join(_ list: [CMMotionActivity], end: Date) -> [Move] {
        var out: [Move] = []
        for (i, a) in list.enumerated() {
            guard a.confidence != .low, let kind = kind(a) else { continue }
            let to = i + 1 < list.count ? list[i + 1].startDate : end
            if let last = out.last, last.kind == kind, last.to == a.startDate { out[out.count - 1].to = to } else { out.append(Move(from: a.startDate, to: to, kind: kind)) }
        }
        return out
    }

    private nonisolated static func kind(_ a: CMMotionActivity) -> Move.Kind? {
        a.automotive ? .car : a.cycling ? .bike : a.walking || a.running ? .walk : nil
    }
}
