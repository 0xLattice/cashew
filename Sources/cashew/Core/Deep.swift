import Foundation

/// Runs one more level of a descent, however deep it already is.
///
/// A tree is as deep as its longest key, and a thread's stack is not: a
/// function that calls itself once per level runs out of stack on a tree that
/// is deep enough. Wrapped in `deep`, a level that finds much of the stack
/// used carries on from the top of a fresh one, and the caller waits for it.
///
/// `descend` then runs on another thread, so it must not need a lock its
/// caller holds.
public func deep<Value>(_ descend: () -> Value) -> Value {
    guard stackIsLow() else { return descend() }
    return withoutActuallyEscaping(descend) { descend in
        let work = FreshStack(descend)
        let thread = Thread { work.run() }
        thread.stackSize = freshStackSize
        thread.qualityOfService = Thread.current.qualityOfService
        thread.start()
        return work.result()
    }
}

public func deep<Value>(_ descend: () throws -> Value) throws -> Value {
    guard stackIsLow() else { return try descend() }
    return try deep { Result { try descend() } }.get()
}

/// Lets go of `value` on a thread of its own, without waiting for it: for a
/// `deinit` that finds the stack low, whose members would otherwise be let
/// go of one inside another from here down.
func releaseOnFreshStack<Value>(_ value: Value) {
    let held = Held(value)
    let thread = Thread { held.value = nil }
    thread.stackSize = freshStackSize
    thread.start()
}

/// How far below the highest point seen on a thread a descent may go before
/// it moves on. The smallest stacks a descent starts on are 512 KB.
private let stackBudget: UInt = 256 << 10
private let freshStackSize = 1 << 20

private let stackTopKey: pthread_key_t? = {
    var key = pthread_key_t()
    return pthread_key_create(&key, nil) == 0 ? key : nil
}()

/// Whether this call is more than the budget below the highest call made on
/// this thread, which is at or below where the thread's stack starts.
///
/// Never inlined: its local has to be on the thread's stack, not in an async
/// function's frame.
@inline(never)
func stackIsLow() -> Bool {
    guard let key = stackTopKey else { return false }
    var here = 0
    let now = withUnsafeMutablePointer(to: &here) { UInt(bitPattern: $0) }
    let top = UInt(bitPattern: pthread_getspecific(key))
    if top < now {
        pthread_setspecific(key, UnsafeRawPointer(bitPattern: now))
        return false
    }
    return top - now > stackBudget
}

/// One thread hands `work` to another and waits for it, so the two never
/// touch it at once.
private final class FreshStack<Value>: @unchecked Sendable {
    /// Let go of before the other thread is told, since that thread may
    /// outlast the wait and `work` must not.
    private var work: (() -> Value)?
    private var made: Value?
    private let done = DispatchSemaphore(value: 0)

    init(_ work: @escaping () -> Value) { self.work = work }

    func run() {
        made = work?()
        work = nil
        done.signal()
    }

    func result() -> Value {
        done.wait()
        return made!
    }
}

/// Given to one thread and never touched by the one that made it.
private final class Held<Value>: @unchecked Sendable {
    var value: Value?
    init(_ value: Value) { self.value = value }
}
