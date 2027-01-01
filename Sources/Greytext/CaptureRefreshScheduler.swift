import Foundation

/// New keystrokes share a non-postponable first read. Only a field that has
/// not updated yet needs the retry ladder. Keep one final check for autocorrect.
final class CaptureRefreshScheduler {
    static let first = 0.012, ramp = [0.028, 0.045, 0.075, 0.11, 0.18], settle = 0.4
    private var first: DispatchWorkItem?
    private var retry: DispatchWorkItem?
    private var final: DispatchWorkItem?
    private var read: ((Bool) -> Void)?
    private var caughtUp = false
    private let enqueue: (Double, DispatchWorkItem) -> Void

    init(enqueue: @escaping (Double, DispatchWorkItem) -> Void = {
        DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1)
    }) { self.enqueue = enqueue }

    func request(_ read: @escaping (Bool) -> Void) {
        self.read = read
        caughtUp = false
        retry?.cancel()
        final?.cancel()
        if first == nil {
            let item = DispatchWorkItem { [weak self] in
                self?.first = nil
                self?.attempt(0)
            }
            first = item
            enqueue(Self.first, item)
        }
        let last = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.landed()
            let action = self.read
            self.read = nil
            action?(true)
        }
        final = last
        enqueue(Self.settle, last)
    }

    private func attempt(_ index: Int) {
        read?(false)
        guard !caughtUp, read != nil, index < Self.ramp.count, first == nil else { return }
        let item = DispatchWorkItem { [weak self] in self?.attempt(index + 1) }
        retry = item
        enqueue(Self.ramp[index] - (index == 0 ? Self.first : Self.ramp[index-1]), item)
    }

    func landed() {
        caughtUp = true
        retry?.cancel()
        retry = nil
    }

    func cancel() {
        landed()
        first?.cancel()
        final?.cancel()
        first = nil; final = nil; read = nil
    }
}
