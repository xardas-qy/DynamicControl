import Foundation

/// Owns the CF sources of one service. Starting and stopping never waits on the UI thread.
final class ServiceRunLoop: @unchecked Sendable {
    private let lock = NSLock()
    private var loop: CFRunLoop?
    private var early: [@Sendable () -> Void] = []
    private var accepting = true
    private var finished = false // accessed only on the service thread

    init(name: String) {
        Thread.detachNewThread { [self] in
            Thread.current.name = name
            let current = CFRunLoopGetCurrent()!
            let keepAlive = Port()
            RunLoop.current.add(keepAlive, forMode: .default)
            lock.withLock {
                loop = current
                for action in early { CFRunLoopPerformBlock(current, CFRunLoopMode.defaultMode.rawValue, action) }
                early.removeAll()
            }
            while !finished {
                autoreleasepool { _ = CFRunLoopRunInMode(.defaultMode, 3600, true) }
            }
            keepAlive.invalidate()
            lock.withLock { loop = nil }
        }
    }

    func perform(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { if accepting { submit(action) } }
    }

    func finish(_ cleanup: @escaping @Sendable () -> Void) {
        lock.withLock {
            guard accepting else { return }
            accepting = false
            submit { [self] in
                cleanup()
                finished = true
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
        }
    }

    private func submit(_ action: @escaping @Sendable () -> Void) {
        if let loop {
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue, action)
            CFRunLoopWakeUp(loop)
        } else {
            early.append(action)
        }
    }
}
