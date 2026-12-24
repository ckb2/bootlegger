import Synchronization

/// Reference-type wrappers around `Atomic`.
///
/// `Atomic` is non-copyable, so it cannot appear in a closure capture list.
/// Boxing it lets the realtime IOProc and the writer thread share a counter by
/// reference without capturing the whole recorder.
final class AtomicCounter: Sendable {
    private let value = Atomic<Int64>(0)

    var current: Int64 { value.load(ordering: .relaxed) }
    func add(_ amount: Int64) { value.wrappingAdd(amount, ordering: .relaxed) }
}

final class AtomicFlag: Sendable {
    private let value: Atomic<Bool>

    init(_ initial: Bool) { value = Atomic(initial) }

    var isSet: Bool { value.load(ordering: .acquiring) }
    func set(_ newValue: Bool) { value.store(newValue, ordering: .releasing) }
}
