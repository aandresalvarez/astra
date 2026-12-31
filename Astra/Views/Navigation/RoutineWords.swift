import Foundation
import ASTRAModels

/// What a routine says about its times. The words are English, and the clock is
/// the one of the Mac (8:00 or 8:00 AM).
struct RoutineWords {
    var calendar: Calendar = .current
    var locale: Locale = .current

    /// "Every day at 8:00", "Every Monday at 9:00", "Every 4 hours",
    /// "Every hour", "On Friday, January 1 at 8:00".
    func when(_ timing: RoutineTiming) -> String {
        let clock = clock(hour: timing.hour, minute: timing.minute)
        switch timing.every {
        case .day:
            return "Every day at \(clock)"
        case .week:
            return "Every \(Self.dayName(timing.weekday)) at \(clock)"
        case .hours:
            let time = Self.interval(timing.interval)
            return "Every " + (time.hasPrefix("1 ") ? String(time.dropFirst(2)) : time)
        case .once:
            return timing.day > RoutineTiming.noDay ? "On \(longDay(timing.day)) at \(clock)" : "Once"
        }
    }

    /// "today at 8:00", "tomorrow at 8:00", "on Friday, January 1 at 8:00".
    func next(_ date: Date, now: Date = Date()) -> String {
        "\(dayToCome(date, now: now)) at \(clock(of: date))"
    }

    /// "Today at 8:00", "Yesterday at 8:00", "Dec 27 at 9:42", and the year when
    /// it is another one.
    func past(_ date: Date, now: Date = Date()) -> String {
        "\(pastDay(date, now: now)) at \(clock(of: date))"
    }

    /// "15 minutes", "1 hour", "4 hours".
    static func interval(_ seconds: Int) -> String {
        if seconds >= 3_600, seconds.isMultiple(of: 3_600) { return count(seconds / 3_600, "hour") }
        if seconds >= 60 { return count(seconds / 60, "minute") }
        return count(1, "minute")
    }

    /// The first words of the request, for a routine without a name.
    static func name(from request: String) -> String {
        let line = request.split(whereSeparator: \.isNewline).lazy
            .map { $0.trimmingCharacters(in: startMarks) }
            .first { !$0.isEmpty } ?? ""
        var name = ""
        for word in line.split(whereSeparator: \.isWhitespace) {
            let longer = name.isEmpty ? String(word) : "\(name) \(word)"
            guard withoutEndMarks(longer).count <= longestName else { break }
            // A second sentence is not part of a name.
            if endsSentence(name), word.first?.isLowercase != true { break }
            name = longer
        }
        name = withoutEndMarks(name)
        return name.isEmpty ? "New routine" : name
    }

    // MARK: - Days and clock

    private static let longestName = 46
    private static let startMarks = CharacterSet(charactersIn: "#*->•").union(.whitespaces)
    private static let endMarks = CharacterSet(charactersIn: ".,;:!?…-–—*_").union(.whitespaces)
    private static let days = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
    private static let months = [
        "January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December"
    ]

    /// 1 is Sunday, as in `Calendar`.
    static func dayName(_ weekday: Int) -> String {
        days.indices.contains(weekday - 1) ? days[weekday - 1] : days[1]
    }

    /// The clock of one time of the day.
    func clock(hour: Int, minute: Int) -> String {
        let minutes = minute < 10 ? "0\(minute)" : "\(minute)"
        switch locale.hourCycle {
        case .zeroToTwentyThree, .oneToTwentyFour:
            return "\(hour):\(minutes)"
        case .zeroToEleven, .oneToTwelve:
            let short = hour.isMultiple(of: 12) ? 12 : hour % 12
            return "\(short):\(minutes) \(hour < 12 ? "AM" : "PM")"
        @unknown default:
            return "\(hour):\(minutes)"
        }
    }

    private func clock(of date: Date) -> String {
        let parts = english.dateComponents([.hour, .minute], from: date)
        return clock(hour: parts.hour ?? 0, minute: parts.minute ?? 0)
    }

    private func dayToCome(_ date: Date, now: Date) -> String {
        if english.isDate(date, inSameDayAs: now) { return "today" }
        if isDay(date, 1, from: now) { return "tomorrow" }
        let day = "on \(longDay(date))"
        let isFar = english.date(byAdding: .year, value: 1, to: now).map { date >= $0 } ?? false
        return isFar ? "\(day), \(english.component(.year, from: date))" : day
    }

    private func pastDay(_ date: Date, now: Date) -> String {
        if english.isDate(date, inSameDayAs: now) { return "Today" }
        if isDay(date, -1, from: now) { return "Yesterday" }
        let parts = english.dateComponents([.year, .month, .day], from: date)
        let day = "\(Self.months[(parts.month ?? 1) - 1].prefix(3)) \(parts.day ?? 1)"
        let year = parts.year ?? 0
        return year == english.component(.year, from: now) ? day : "\(day), \(year)"
    }

    /// "Friday, January 1".
    private func longDay(_ date: Date) -> String {
        let parts = english.dateComponents([.month, .day, .weekday], from: date)
        return "\(Self.dayName(parts.weekday ?? 2)), \(Self.months[(parts.month ?? 1) - 1]) \(parts.day ?? 1)"
    }

    private func isDay(_ date: Date, _ distance: Int, from now: Date) -> Bool {
        english.date(byAdding: .day, value: distance, to: now).map { english.isDate(date, inSameDayAs: $0) } ?? false
    }

    /// The names of the months are the English ones, so the calendar is too.
    private var english: Calendar {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        return gregorian
    }

    private static func count(_ number: Int, _ unit: String) -> String {
        "\(number) \(unit)\(number == 1 ? "" : "s")"
    }

    private static func withoutEndMarks(_ text: String) -> String {
        var text = Substring(text)
        while let last = text.unicodeScalars.last, endMarks.contains(last) { text = text.dropLast() }
        return String(text)
    }

    private static func endsSentence(_ text: String) -> Bool {
        text.last.map { ".!?…:".contains($0) } ?? false
    }
}
