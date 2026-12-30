import UIKit

/// Keeps the screen bright while a person uses airswipe. While a test runs, iOS shows "Automation Running" (its
/// app AutomationModeUI) and dims the screen 3 seconds after the last touch. Turning the idle timer off doesn't
/// change that, but the app's own touches count, so it taps a spot that does nothing.
///
/// AutomationModeUI has a bug: its timer survives the end of a test. If airswipe is closed and opened again within
/// 3 seconds, the old timer dims the new run, and then touches only brighten the screen after 3 seconds without
/// any. So after a quick restart, wait for such a pause before the first tap.
@MainActor final class Bright {
    static let shared = Bright()
    private static let every: TimeInterval = 1.5
    private static let pause: TimeInterval = 3.3
    private static let aliveKey = "alive"
    /// Without a sign of the person for this long, the screen may dim and lock as usual.
    private static let limit: TimeInterval = 120

    private var spot: Spot?
    private var person = Date.distantPast, touch = Date.distantPast
    private var fingerDown = false, tapping = false, active = false
    private var taps = 0
    /// Set after a quick restart, until there was a pause.
    private var pauseFrom: Date?
    private var alive = Date.distantPast

    func start(_ scene: UIWindowScene) {
        // Not while a computer controls the phone: its touches must not be mixed with these.
        guard spot == nil, ProcessInfo.processInfo.environment["USE_IP"] == nil else { return }
        let size = scene.screen.bounds.size
        let w = Spot(windowScene: scene)
        // Above the keyboard, and above sheets and alerts, so they don't get the taps either.
        w.frame = CGRect(x: size.width - 8, y: size.height * 0.4, width: 8, height: 8)
        w.windowLevel = .alert + 1
        w.rootViewController = UIViewController()
        w.rootViewController?.view.backgroundColor = .clear
        w.isHidden = false
        spot = w
        // The last touch of the previous run was at most when it was last alive, which is saved every second.
        let last = UserDefaults.standard.double(forKey: Self.aliveKey), now = Date()
        if (0..<Self.pause + 1).contains(now.timeIntervalSince1970 - last) { pauseFrom = now; Agent.record("bright: quick restart, waiting") }
        // The keyboard's touches don't reach the app's window, but the text does.
        for n in [UITextField.textDidChangeNotification, UITextView.textDidChangeNotification] {
            NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { _ in MainActor.assumeIsolated { Bright.shared.used() } }
        }
        let t = Timer(timeInterval: 0.25, repeats: true) { _ in MainActor.assumeIsolated { Bright.shared.tick() } }
        RunLoop.main.add(t, forMode: .common) // also while scrolling
    }

    /// The person touched the app.
    func used(fingerDown: Bool = false) { person = Date(); Voice.usedAt = person; touch = person; self.fingerDown = fingerDown }

    private func tick() {
        guard let spot, let scene = spot.windowScene else { return }
        if -alive.timeIntervalSinceNow >= 1 { alive = Date(); UserDefaults.standard.set(alive.timeIntervalSince1970, forKey: Self.aliveKey) }
        // Not active: another app, Control Center or a system question is in front and would get the taps.
        guard UIApplication.shared.applicationState == .active, scene.interfaceOrientation == .portrait else {
            if active { Agent.record("bright: \(taps) taps, \(spot.landed) landed") }
            active = false; fingerDown = false
            return
        }
        if !active { active = true; person = Date() }
        // During a task the agent touches the phone, unless it waits for an answer.
        if Agent.shared.running, Agent.shared.question == nil { person = Date(); return }
        person = max(person, Voice.shared.heardAt)
        guard !fingerDown, !tapping, -touch.timeIntervalSinceNow >= Self.every, -person.timeIntervalSinceNow < Self.limit else { return }
        if let from = pauseFrom {
            guard -max(from, touch).timeIntervalSinceNow >= Self.pause else { return }
            pauseFrom = nil
        }
        tapping = true; touch = Date()
        let at = CGPoint(x: spot.frame.midX, y: spot.frame.midY)
        Task {
            do { try await Agent.phone { try Hand.tap(at) } } catch { Agent.record("bright: tap failed: \(error.localizedDescription)") }
            taps += 1; tapping = false
        }
    }
}

/// Takes the taps that keep the screen bright.
private final class Spot: UIWindow {
    var landed = 0
    override var canBecomeKey: Bool { false } // the keyboard stays with the chat
    override func sendEvent(_ event: UIEvent) {
        if event.touches(for: self)?.contains(where: { $0.phase == .ended }) == true { landed += 1 }
    }
}

/// Tells when the person touches the app.
final class ChatWindow: UIWindow {
    override func sendEvent(_ event: UIEvent) {
        super.sendEvent(event)
        guard let touches = event.touches(for: self), !touches.isEmpty else { return }
        Bright.shared.used(fingerDown: touches.contains { $0.phase != .ended && $0.phase != .cancelled })
    }
}
