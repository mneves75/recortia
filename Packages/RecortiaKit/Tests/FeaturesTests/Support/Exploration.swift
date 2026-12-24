/// Tries every move once in every place a system can get to, by the shortest way it has learned.
///
/// A place is what the test can tell apart. When that is not all there is, the same move can lead to
/// more than one place; the way on is then planned again from where the system got to.
struct Exploration<Place: Hashable, Move: Hashable> {
    private struct Way: Hashable {
        let move: Move
        let place: Int
    }
    private struct Visit {
        let place: Place
        /// Nil until the system was there.
        var untried: [Move]?
        var ways: [Way] = []
    }

    /// Places are compared once per move. The search for a way uses their numbers.
    private var numbers: [Place: Int] = [:]
    private var visits: [Visit] = []
    /// The next move comes last, with the place it was planned for.
    private var plan: [Way] = []

    var placeCount: Int { visits.count }
    /// Moves in places that no known way leads to any more.
    var untried: [(place: Place, moves: [Move])] {
        visits.compactMap { visit in
            guard let moves = visit.untried, !moves.isEmpty else { return nil }
            return (visit.place, moves)
        }
    }

    /// The next move from `place`, where `moves` are possible; nil once everything was tried.
    mutating func next(from place: Place, moves: [Move]) -> Move? {
        let here = number(of: place)
        if visits[here].untried == nil { visits[here].untried = moves.reversed() }
        if let move = visits[here].untried?.popLast() {
            plan = []
            return move
        }
        if plan.last?.place != here { plan = wayToUntried(from: here) }
        return plan.popLast()?.move
    }

    mutating func learn(_ move: Move, from place: Place, to next: Place) {
        let (from, to) = (number(of: place), number(of: next))
        let way = Way(move: move, place: to)
        if !visits[from].ways.contains(way) { visits[from].ways.append(way) }
        // A plan that expected something else: do not count on that way again.
        if let expected = plan.last?.place, expected != to {
            visits[from].ways.removeAll { $0 == Way(move: move, place: expected) }
        }
    }

    private mutating func number(of place: Place) -> Int {
        if let number = numbers[place] { return number }
        numbers[place] = visits.count
        visits.append(Visit(place: place))
        return visits.count - 1
    }

    private func wayToUntried(from start: Int) -> [Way] {
        // The last move on the way to each place, and where it was made.
        var arrival = [Way?](repeating: nil, count: visits.count)
        var queue = [start]
        var index = 0
        while index < queue.count {
            var place = queue[index]
            index += 1
            if visits[place].untried?.isEmpty == false {
                var steps: [Way] = []
                while place != start, let last = arrival[place] {
                    steps.append(last)
                    place = last.place
                }
                return steps
            }
            for way in visits[place].ways where way.place != start && arrival[way.place] == nil {
                arrival[way.place] = Way(move: way.move, place: place)
                queue.append(way.place)
            }
        }
        return []
    }
}
