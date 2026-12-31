import Foundation

extension ComposerMove {
    /// Decode one value of the position tool. The model interprets the request.
    init?(toolValue value: String) {
        guard value.utf8.count <= 96, !value.contains(where: \.isNewline) else { return nil }
        if ["below date", "below the date", "below the clock"].contains(value) {
            self = .belowDate
            return
        }
        guard let match = value.wholeMatch(of: /([a-z]+) ([0-9]+(?:\.[0-9]+)?|\.[0-9]+) ?([a-z]+)/),
              let direction = Direction(rawValue: String(match.1)),
              let number = Double(match.2), number.isFinite, number > 0 else { return nil }
        let amount: Amount
        switch match.3 {
        case "point", "points", "pt", "pts":
            guard number <= 8192 else { return nil }
            amount = .points(number)
        case "pixel", "pixels", "px":
            guard number <= 16384 else { return nil }
            amount = .pixels(number)
        case "cm", "centimeter", "centimeters":
            guard number <= 200 else { return nil }
            amount = .centimeters(number)
        case "mm", "millimeter", "millimeters":
            guard number <= 2000 else { return nil }
            amount = .centimeters(number / 10)
        case "in", "inch", "inches":
            guard number * 2.54 <= 200 else { return nil }
            amount = .centimeters(number * 2.54)
        default:
            return nil
        }
        self = .nudge(direction: direction, amount: amount)
    }
}
