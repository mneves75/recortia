/// Tries every move once in every place a system can get to, by the shortest way it has learned.
///
/// A place is what the test can tell apart. When that is not all there is, the same move can lead to
/// more than one place; the way on is then planned again from where the system got to.
struct Exploration<Place: Hashable, Move: Hashable> {
    private struct Way: Hashable {
        let move: Move
        let place: Place
    }

    private var untried: [Place: [Move]] = [:]
    private var ways: [Place: [Way]] = [:]
    /// The next move comes last, with the place it was planned for.
    private var plan: [Way] = []

    var placeCount: Int { untried.count }
    /// Moves in places that no known way leads to any more.
    var untriedCount: Int { untried.values.reduce(0) { $0 + $1.count } }

    /// The next move from `place`, where `moves` are possible; nil once everything was tried.
    mutating func next(from place: Place, moves: [Move]) -> Move? {
        if untried[place] == nil { untried[place] = moves.reversed() }
        if let move = untried[place]?.popLast() {
            plan = []
            return move
        }
        if plan.last?.place != place { plan = wayToUntried(from: place) }
        return plan.popLast()?.move
    }

    mutating func learn(_ move: Move, from place: Place, to next: Place) {
        let way = Way(move: move, place: next)
        if ways[place]?.contains(way) != true { ways[place, default: []].append(way) }
        // A plan that expected something else: do not count on that way again.
        if let expected = plan.last?.place, expected != next {
            ways[place]?.removeAll { $0 == Way(move: move, place: expected) }
        }
    }

    private func wayToUntried(from start: Place) -> [Way] {
        var arrival: [Place: Way] = [:]  // the last move on the way there, and where it was made
        var queue = [start]
        var index = 0
        while index < queue.count {
            var place = queue[index]
            index += 1
            if untried[place]?.isEmpty == false {
                var steps: [Way] = []
                while place != start, let last = arrival[place] {
                    steps.append(last)
                    place = last.place
                }
                return steps
            }
            for way in ways[place] ?? [] where way.place != start && arrival[way.place] == nil {
                arrival[way.place] = Way(move: way.move, place: place)
                queue.append(way.place)
            }
        }
        return []
    }
}
