//===----------------------------------------------------------------------===//
// Copyright © 2026 Apple Inc. and the Containerization project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

import CoreShim
import Synchronization
import SystemPackage

#if canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Async-friendly signal handling. Provides an `AsyncStream` interface to get
/// notified of received signals.
public final class AsyncSignalHandler: Sendable {
    /// An async stream that returns the signal that was caught, if ever.
    /// A stream requested after cancellation is already finished.
    public var signals: AsyncStream<Int32> {
        let (stream, cont) = AsyncStream.makeStream(of: Int32.self)
        cont.onTermination = { @Sendable _ in
            self.cancel()
        }
        let registered = self.continuations.withLock { conts in
            guard conts != nil else { return false }
            conts?.append(cont)
            return true
        }
        if !registered {
            cont.finish()
        }
        return stream
    }

    /// Cancel every AsyncStream of signals and stop catching this handler's
    /// signals. A signal that no other handler and no ``onSignal(_:handler:)``
    /// callback catches is set to `SIG_IGN`.
    public func cancel() {
        let finished = self.continuations.withLock { conts in
            let finished = conts
            conts = nil
            return finished
        }
        guard let finished else { return }
        SignalDispatcher.shared.remove(self)
        for cont in finished {
            cont.finish()
        }
    }

    fileprivate let notify: Set<Int32>
    // nil records cancellation even if no stream was registered.
    private let continuations: Mutex<[AsyncStream<Int32>.Continuation]?> = .init([])

    private init(notify: Set<Int32>) {
        self.notify = notify
    }

    fileprivate func deliver(_ sig: Int32) {
        self.continuations.withLock {
            guard let continuations = $0 else { return }
            for cont in continuations {
                cont.yield(sig)
            }
        }
    }

    /// Create a new `AsyncSignalHandler` for the list of given signals `notify`.
    /// A handler is installed for each signal that yields it to every stream
    /// returned by ``signals``.
    public static func create(notify on: [Int32]) -> AsyncSignalHandler {
        let out = AsyncSignalHandler(notify: Set(on))
        SignalDispatcher.shared.add(out)
        return out
    }
}

/// Calls `handler` on the signal thread each time `signo` is caught, for the life of the process.
/// Handlers run one at a time, in the order the signals arrive. `signo` is never set back to its
/// default or to `SIG_IGN`, even when every ``AsyncSignalHandler`` for it is cancelled.
public func onSignal(_ signo: Int32, handler: @escaping @Sendable () -> Void) throws(Errno) {
    try SignalDispatcher.shared.addCallback(signo, handler: handler)
}

/// Routes signals read from the process-wide signal pipe to the registered handlers.
private final class SignalDispatcher: Sendable {
    static let shared = SignalDispatcher()

    private struct State {
        var handlers: [AsyncSignalHandler] = []
        var callbacks: [Int32: [@Sendable () -> Void]] = [:]
    }

    private let state: Mutex<State> = .init(State())

    private init() {
        let result = cz_signal_start { signo in
            SignalDispatcher.shared.deliver(signo)
        }
        precondition(result == 0, "cz_signal_start failed with errno \(errno)")
    }

    func add(_ handler: AsyncSignalHandler) {
        self.state.withLock { state in
            state.handlers.append(handler)
            for sig in handler.notify {
                // Fails for signals that cannot be caught, such as SIGKILL and SIGSTOP.
                _ = cz_signal_catch(sig)
            }
        }
    }

    func addCallback(_ sig: Int32, handler: @escaping @Sendable () -> Void) throws(Errno) {
        try self.state.withLock { (state) throws(Errno) in
            guard cz_signal_catch(sig) == 0 else {
                throw Errno(rawValue: errno)
            }
            state.callbacks[sig, default: []].append(handler)
        }
    }

    func remove(_ handler: AsyncSignalHandler) {
        self.state.withLock { state in
            state.handlers.removeAll { $0 === handler }
            for sig in handler.notify {
                if state.callbacks[sig] != nil {
                    continue
                }
                if !state.handlers.contains(where: { $0.notify.contains(sig) }) {
                    _ = cz_signal_ignore(sig)
                }
            }
        }
    }

    private func deliver(_ sig: Int32) {
        var callbacks: [@Sendable () -> Void] = []
        var targets: [AsyncSignalHandler] = []
        self.state.withLock { state in
            callbacks = state.callbacks[sig] ?? []
            for handler in state.handlers where handler.notify.contains(sig) {
                targets.append(handler)
            }
        }
        for callback in callbacks {
            callback()
        }
        for handler in targets {
            handler.deliver(sig)
        }
    }
}
