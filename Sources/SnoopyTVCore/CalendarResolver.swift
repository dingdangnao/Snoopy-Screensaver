import Foundation

public enum SnoopyCalendarResolver {
    public static func events(for date: Date, calendar: Calendar = .current) -> Set<String> {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let components = gregorian.dateComponents([.month, .day, .weekday, .weekdayOrdinal], from: date)
        guard let month = components.month, let day = components.day else { return [] }
        // tvOS 27.3 metadata tags evergreen material with `anyDay` next to
        // its anniversary, so those assets stay in the everyday pool.
        var events: Set<String> = ["anyDay"]
        if month == 1 && day == 1 { events.insert("newYearsDay") }
        if month == 2 && day == 14 { events.insert("valentinesDay") }
        if month == 4 && day == 1 { events.insert("aprilFoolsDay") }
        if month == 4 && day == 22 { events.insert("earthDay") }
        if month == 5 && components.weekday == 1 && components.weekdayOrdinal == 2 {
            events.insert("mothersDay")
        }
        if month == 6 && components.weekday == 1 && components.weekdayOrdinal == 3 {
            events.insert("fathersDay")
        }
        if month == 7 && day == 4 { events.insert("fourthOfJuly") }
        if month == 7 && day == 20 { events.insert("peanutsMoonlanding") }
        if month == 8 && day == 10 { events.insert("peanutsSnoopysBirthday") }
        if month == 8 && day == 19 { events.insert("aviationDay") }
        if month == 10 && day == 2 { events.insert("peanutsFirstComicStrip") }
        if month == 10 && day == 4 { events.insert("peanutsSnoopyDebut") }
        if month == 10 && day == 30 { events.insert("peanutsCharlieBrownDay") }
        if month == 12 && day == 16 { events.insert("peanutsBeethovensBirthday") }
        if month == 10 { events.insert("halloweenSeason") }
        if month == 10 && day == 31 { events.insert("halloween") }
        if month == 12 && day == 24 { events.insert("christmasEve"); events.insert("christmasSeason") }
        if month == 12 && day == 25 { events.insert("christmas"); events.insert("christmasSeason") }
        if month == 12 && day == 31 { events.insert("newYearsEve") }
        if month == 11 && components.weekday == 5 && components.weekdayOrdinal == 4 {
            events.insert("thanksgiving"); events.insert("thanksgivingSeason")
            events.insert("peanutsCharlieBrownThanksgiving")
        }
        if month == 11 && day >= 15 { events.insert("thanksgivingSeason") }
        if month == 12 || month == 1 && day <= 6 { events.insert("christmasSeason") }

        // The runtime resolves astronomical season boundaries. These dates are
        // the stable local-calendar approximation used when no location/sun
        // ephemeris is available to an offline screen saver.
        if month == 3 && day == 20 { events.insert("startOfSpring") }
        if month == 6 && day == 21 { events.insert("startOfSummer") }
        if month == 9 && day == 22 { events.insert("startOfFall") }
        if month == 12 && day == 21 { events.insert("startOfWinter") }
        if (month == 3 && day >= 20) || month == 4 || month == 5 || (month == 6 && day < 21) { events.insert("spring") }
        if (month == 6 && day >= 21) || month == 7 || month == 8 || (month == 9 && day < 22) { events.insert("summer") }
        if (month == 9 && day >= 22) || month == 10 || month == 11 || (month == 12 && day < 21) { events.insert("fall") }
        if (month == 12 && day >= 21) || month == 1 || month == 2 || (month == 3 && day < 20) { events.insert("winter") }

        // tvOS 27.3 adds sports seasons. Apple resolves them from league
        // schedules; these are the usual North American league windows.
        let monthDay = month * 100 + day
        for (event, start, end) in [
            ("baseballSeason", 320, 1105), ("basketballSeason", 1015, 625), ("footballSeason", 901, 215),
            ("soccerSeason", 220, 1210), ("tennisSeason", 101, 1125), ("hockeySeason", 1001, 625),
            ("golfSeason", 101, 901), ("formula1Season", 301, 1210), ("awardsSeason", 101, 315),
        ] where start <= end ? (start...end).contains(monthDay) : (monthDay >= start || monthDay <= end) {
            events.insert(event)
        }

        // Lunar New Year always falls between Jan 21 and Feb 20; skip loading
        // ICU Chinese calendar data for the other 10 months of the year.
        if month == 1 || month == 2 {
            var chinese = Calendar(identifier: .chinese)
            chinese.timeZone = calendar.timeZone
            let lunar = chinese.dateComponents([.month, .day], from: date)
            if lunar.month == 1 && lunar.day == 1 { events.insert("lunarNewYear") }
        }
        return events
    }

    /// tvOS's RoutineBooster windows (IdleCharacterUI, tvOS 27.3), in hours
    /// of the day, in RelevancyRoutine's order. Commutes are on weekdays,
    /// brunch and the weekend on Saturdays and Sundays.
    static let routineWindows: [(routine: String, start: Double, end: Double, days: RoutineDays)] = [
        ("morning", 5, 9, .all),
        ("goingToSchool", 8, 11, .weekdays),
        ("goingToWork", 8, 11, .weekdays),
        ("brunch", 8, 11, .weekends),
        ("lunch", 11, 13, .all),
        ("afternoon", 13, 17, .all),
        ("dinner", 17, 19.5, .all),
        ("bedtime", 19.5, 23, .all),
        ("lateNight", 23, 24, .all),
        ("lateNight", 0, 5, .all),
        ("weekend", 10, 17, .weekends),
    ]

    enum RoutineDays { case all, weekdays, weekends }

    /// The first routine whose window holds `date`, for logs; nil between
    /// windows (9 to 10 on a weekend, for example).
    public static func routine(for date: Date, calendar: Calendar = .current) -> String? {
        let current = routineConditions(for: date, calendar: calendar)
        return routineWindows.map(\.routine).first(where: current.contains)
    }

    /// Every routine whose window holds `date`; windows overlap.
    public static func routineConditions(for date: Date, calendar: Calendar = .current) -> Set<String> {
        let hour = hours(of: date, calendar: calendar)
        // GregorianWeekday.weekdays: Monday to Friday.
        let weekday = calendar.component(.weekday, from: date)
        let isWeekday = (2...6).contains(weekday)
        return Set(routineWindows.filter { window in
            guard window.start <= hour, hour < window.end else { return false }
            switch window.days {
            case .all: return true
            case .weekdays: return isWeekday
            case .weekends: return !isWeekday
            }
        }.map(\.routine))
    }

    /// tvOS's TimeOfDay: late night from midnight to sunrise, morning to
    /// solar noon, afternoon to sunset, evening to midnight. Without sun
    /// times tvOS assumes sunrise at 7, noon at 12 and sunset at 19.
    public static func timeOfDay(for date: Date, sunrise: Date?, sunset: Date?, calendar: Calendar = .current) -> String {
        var rise = 7.0, noon = 12.0, set = 19.0
        if let sunrise, let sunset {
            let sunriseHour = hours(of: sunrise, calendar: calendar)
            let sunsetHour = hours(of: sunset, calendar: calendar)
            if sunriseHour < sunsetHour {
                rise = sunriseHour
                set = sunsetHour
                noon = (sunriseHour + sunsetHour) / 2
            }
        }
        let hour = hours(of: date, calendar: calendar)
        if hour < rise { return "lateNight" }
        if hour < noon { return "morning" }
        if hour < set { return "afternoon" }
        return "evening"
    }

    private static func hours(of date: Date, calendar: Calendar) -> Double {
        let components = calendar.dateComponents([.hour, .minute, .second], from: date)
        return Double(components.hour ?? 0) + Double(components.minute ?? 0) / 60 + Double(components.second ?? 0) / 3600
    }

    public static func hourlyEvents(for date: Date, sunrise: Date?, sunset: Date?, calendar: Calendar = .current) -> Set<String> {
        var events = Set<String>()
        let components = calendar.dateComponents([.hour, .minute, .second], from: date)
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        if minute <= 5 || minute >= 55 { events.insert("onTheHour") }
        if hour == 0 && minute < 15 { events.insert("midnight") }
        if hour == 23 && minute >= 45 { events.insert("beforeMidnight") }
        if hour == 12 && minute < 15 { events.insert("midday") }
        let currentHours = Double(hour) + Double(minute) / 60 + Double(components.second ?? 0) / 3600
        // Compare circular time-of-day distance (within 15 min) so a cached
        // weather snapshot fetched before midnight still triggers sunrise/sunset
        // on the next calendar day.
        if let sunrise, isWithinQuarterHour(currentHours, of: hours(of: sunrise, calendar: calendar)) {
            events.insert("sunrise")
        }
        if let sunset, isWithinQuarterHour(currentHours, of: hours(of: sunset, calendar: calendar)) {
            events.insert("sunset")
        }
        return events
    }

    private static func isWithinQuarterHour(_ a: Double, of b: Double) -> Bool {
        let diff = abs(a - b)
        return min(diff, 24 - diff) <= 0.25 + 1e-9
    }

    public static func moonCondition(for date: Date) -> String {
        // Synodic phase relative to the known 2000-01-06 new moon.
        let reference = Date(timeIntervalSince1970: 947182440)
        let days = date.timeIntervalSince(reference) / 86_400
        let phase = ((days.truncatingRemainder(dividingBy: 29.53058867)) + 29.53058867).truncatingRemainder(dividingBy: 29.53058867) / 29.53058867
        switch phase {
        case 0.0625..<0.1875: return "moonWaxingCrescent"
        case 0.1875..<0.3125: return "moonFirstQuarter"
        case 0.3125..<0.4375: return "moonWaxingGibbous"
        case 0.4375..<0.5625: return "moonFull"
        case 0.5625..<0.6875: return "moonWaningGibbous"
        case 0.6875..<0.8125: return "moonLastQuarter"
        case 0.8125..<0.9375: return "moonWaningCrescent"
        default: return "moonNew"
        }
    }
}
