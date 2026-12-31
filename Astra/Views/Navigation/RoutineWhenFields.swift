import SwiftUI

extension RoutineTiming {
    /// Sunday comes last, where a week of work ends.
    static let weekdays: [(number: Int, name: String)] = [
        (2, "Monday"), (3, "Tuesday"), (4, "Wednesday"), (5, "Thursday"), (6, "Friday"), (7, "Saturday"), (1, "Sunday")
    ]

    /// The gaps to choose from. One that was set elsewhere stays in the list.
    var intervalChoices: [Int] {
        Self.intervals.contains(interval) ? Self.intervals : (Self.intervals + [interval]).sorted()
    }

    /// Another rhythm. "Once" starts with the first day where its time is still
    /// to come.
    func changed(to every: Every, now: Date, calendar: Calendar = .current) -> RoutineTiming {
        var timing = self
        timing.every = every
        guard every == .once, self.every != .once else { return timing }
        timing.day = now
        if timing.hasPassed(now: now, calendar: calendar) {
            timing.day = calendar.date(byAdding: .day, value: 1, to: now) ?? now
        }
        return timing
    }

    /// Another time of the day. It belongs to the day that the picker shows.
    func changed(toHour hour: Int, minute: Int, now: Date) -> RoutineTiming {
        var timing = self
        timing.hour = hour
        timing.minute = minute
        timing.day = shownDay(now: now)
        return timing
    }

    /// The day in the picker. A single run that came from another person has
    /// none yet, and starts with today.
    func shownDay(now: Date) -> Date { day > Self.noDay ? day : now }

    /// Its only time is not to come any more.
    func hasPassed(now: Date, calendar: Calendar = .current) -> Bool {
        every == .once && next(after: now, calendar: calendar) == nil
    }
}

extension RoutineTiming.Every {
    var title: String {
        switch self {
        case .day: "Every day"
        case .week: "Every week"
        case .hours: "Every few hours"
        case .once: "Once"
        }
    }
}

/// When a routine runs: how often, and at what time.
struct RoutineWhenFields: View {
    @Binding var timing: RoutineTiming

    var body: some View {
        HStack(spacing: 8) {
            choice("How often", value: every) {
                ForEach(RoutineTiming.Every.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            switch timing.every {
            case .day:
                EmptyView()
            case .week:
                choice("Day", value: $timing.weekday) {
                    ForEach(RoutineTiming.weekdays, id: \.number) { Text($0.name).tag($0.number) }
                }
            case .hours:
                choice("Time between runs", value: $timing.interval) {
                    ForEach(timing.intervalChoices, id: \.self) { Text(RoutineWords.interval($0)).tag($0) }
                }
            case .once:
                DatePicker("Day", selection: day, in: firstDay..., displayedComponents: .date)
                    .labelsHidden()
                    .fixedSize()
            }
            if timing.every != .hours {
                DatePicker("Time", selection: clock, displayedComponents: .hourAndMinute)
                    .labelsHidden()
                    .fixedSize()
            }
        }
    }

    private var every: Binding<RoutineTiming.Every> {
        Binding(get: { timing.every }, set: { timing = timing.changed(to: $0, now: Date()) })
    }

    private var day: Binding<Date> {
        Binding(get: { timing.shownDay(now: Date()) }, set: { timing.day = $0 })
    }

    /// Today, or the day of a run that is over: the picker would show today in
    /// its place, and a click on today would change nothing.
    private var firstDay: Date {
        Calendar.current.startOfDay(for: min(timing.shownDay(now: Date()), Date()))
    }

    private var clock: Binding<Date> {
        Binding(
            get: { Calendar.current.date(bySettingHour: timing.hour, minute: timing.minute, second: 0, of: Date()) ?? Date() },
            set: { date in
                // One change, and so one save.
                let new = timing.changed(
                    toHour: Calendar.current.component(.hour, from: date),
                    minute: Calendar.current.component(.minute, from: date), now: Date()
                )
                if new != timing { timing = new }
            }
        )
    }

    private func choice<Value: Hashable, Choices: View>(
        _ title: String, value: Binding<Value>, @ViewBuilder choices: () -> Choices
    ) -> some View {
        Picker(title, selection: value, content: choices)
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
    }
}
