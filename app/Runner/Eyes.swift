import Foundation

/// Reads the names on the screen over and over while the microphone is on, so a command can use the latest reading at once.
/// Only for Quick. The readings stay on the phone until there is a command.
enum Eyes {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var task: Task<Void, Never>?, holds = 0
    nonisolated(unsafe) private static var last: (screen: Screen, began: Date, ended: Date)?

    private static func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    static func start() {
        stop()
        let t = Task.detached {
            while !Task.isCancelled {
                if locked({ holds }) == 0, !Hand.selfInFront {
                    let began = Date()
                    if let s = try? await Agent.phone({ try Hand.read() }) { locked { last = (s, began, Date()) } }
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        locked { task = t }
    }
    static func stop() { locked { task?.cancel(); task = nil; last = nil } }

    /// No new readings while a task uses the phone. One that runs already still ends.
    static func hold(_ yes: Bool) { locked { holds += yes ? 1 : -1 } }

    /// The latest reading, unless it is from before the last touch, which may have opened another page, or old.
    static var latest: (screen: Screen, age: Double)? {
        guard let l = locked({ last }), l.began > Hand.acted, -l.ended.timeIntervalSinceNow < 1.5 else { return nil }
        return (l.screen, -l.ended.timeIntervalSinceNow)
    }
}
