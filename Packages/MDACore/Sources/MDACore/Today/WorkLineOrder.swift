/// Display order only. Sphere slots still govern activation and colour allocation.
public struct WorkLineOrder: Codable, Equatable, Sendable {
    public private(set) var order: [String] = []
    public private(set) var pinned: [String] = []
    public init() {}

    public var displayed: [String] { pinned + order.filter { !pinned.contains($0) } }

    /// Preserve surviving cards, even when a new line occupies a lower database slot.
    public mutating func reconcile(_ active: [String]) {
        order.removeAll { !active.contains($0) }
        pinned.removeAll { !active.contains($0) }
        for id in active where !order.contains(id) { order.append(id) }
    }

    public mutating func togglePin(_ id: String) {
        guard order.contains(id) else { return }
        if pinned.contains(id) { pinned.removeAll { $0 == id } }
        else { pinned.append(id) }
    }

    /// Move to the target's position. Moving across groups adopts its pin state.
    public mutating func move(_ id: String, to target: String) {
        guard id != target, order.contains(id), order.contains(target) else { return }
        let down = displayed.firstIndex(of: id)! < displayed.firstIndex(of: target)!
        if pinned.contains(target) {
            pinned.removeAll { $0 == id }
            pinned.insert(id, at: pinned.firstIndex(of: target)! + (down ? 1 : 0))
        } else {
            pinned.removeAll { $0 == id }
            order.removeAll { $0 == id }
            order.insert(id, at: order.firstIndex(of: target)! + (down ? 1 : 0))
        }
    }

    /// Undo an archive without reverting any changes to other lines during the undo interval.
    public mutating func restore(_ id: String, from previous: Self) {
        guard let index = previous.order.firstIndex(of: id) else { return }
        order.removeAll { $0 == id }
        order.insert(id, at: min(index, order.count))
        pinned.removeAll { $0 == id }
        if let pin = previous.pinned.firstIndex(of: id) {
            pinned.insert(id, at: min(pin, pinned.count))
        }
    }
}
