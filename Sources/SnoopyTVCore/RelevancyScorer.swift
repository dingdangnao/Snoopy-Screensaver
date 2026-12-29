import Foundation

public struct RelevancyScorer: Sendable {
    public struct ScoredAsset: Sendable {
        public let asset: AssetRecord
        public let score: Int
    }

    /// Precomputed lookup sets for a single `SelectionContext` so clause
    /// matching avoids rebuilding `weatherConditions.union(moonPhases)` and
    /// `routineConditions` on every candidate clause.
    internal struct ContextLookup: Sendable {
        let context: SelectionContext
        let weatherAndMoon: Set<String>
        let routines: Set<String>

        init(_ context: SelectionContext) {
            self.context = context
            self.weatherAndMoon = context.weatherConditions.union(context.moonPhases)
            if let routine = context.routine {
                var combined = context.routineConditions
                combined.insert(routine)
                self.routines = combined
            } else {
                self.routines = context.routineConditions
            }
        }

        /// The New Year's Eve midnight cue refers to the end of Dec 31.
        /// Scope this interpretation to that combination of authored tags.
        /// Ordinary midnight actions still use the first minutes of the day.
        func forScene(_ asset: AssetRecord) -> ContextLookup {
            guard asset.kind == "activeScene", context.calendarEvents.contains("newYearsEve"),
                  RelevancyScorer().groupTags(asset).isSuperset(of: ["calendar:newYearsEve", "hourlyEvent:midnight"])
            else { return self }
            var adjusted = context
            adjusted.hourlyEvents.remove("midnight")
            if context.hourlyEvents.contains("beforeMidnight") {
                adjusted.hourlyEvents.insert("midnight")
                adjusted.timeOfDay = "lateNight"
            }
            return ContextLookup(adjusted)
        }
    }

    internal struct Evaluation: Sendable {
        let boost: RelevancyBoost
        let calendarTags: Set<String>
        let groupTags: Set<String>
    }

    public init() {}

    public func score(_ asset: AssetRecord, context: SelectionContext, memory: SelectionMemory) -> Int? {
        relevanceScore(asset, context: context).map { $0 - recencyPenalty(asset, memory: memory) }
    }

    /// Returns authored contextual relevance without mixing in playback
    /// history. Callers that own separate media pools can apply pool-local
    /// recency while retaining ordinary generic assets in the weighted draw.
    public func relevanceScore(_ asset: AssetRecord, context: SelectionContext) -> Int? {
        relevanceScore(asset, lookup: ContextLookup(context))
    }

    internal func relevanceScore(_ asset: AssetRecord, lookup: ContextLookup) -> Int? {
        let lookup = lookup.forScene(asset)
        guard asset.integrity?.valid != false else { return nil }
        guard dependenciesMatch(asset, lookup: lookup) else { return nil }
        guard exclusionsMatch(asset, lookup: lookup) else { return nil }
        guard let relevancy = asset.relevancyData?.objectValue else { return 0 }

        var score = 0
        if case .array(let authored) = relevancy["info"] {
            // `sceneLocation` and `specialCharacteristic` describe the asset
            // for other assets' dependencies; they are not conditions on it.
            let info = authored.filter { candidate in
                guard let clauses = candidate.objectValue, !clauses.isEmpty else { return true }
                return !clauses.keys.allSatisfy(Self.descriptiveKeys.contains)
            }
            // Empty info is the model's generic/default candidate, not an
            // impossible condition. tvOS keeps these in the selection pool
            // and boosts matching non-empty entries above them.
            if info.isEmpty {
                score += dependencyBoost(asset, lookup: lookup)
                return score
            }
            // Entries of one kind are alternatives; kinds combine. A moon
            // visitor tagged evening/lateNight and moonFull needs one of the
            // two times and the full moon, not either at any hour.
            guard let matched = bestMatchPerKind(info, lookup: lookup) else { return nil }
            score = matched
        }
        score += dependencyBoost(asset, lookup: lookup)
        return score
    }

    static let descriptiveKeys: Set<String> = ["sceneLocation", "specialCharacteristic"]

    /// The current weather conditions that one of the asset's `weather`
    /// entries names. tvOS's WeatherBooster boosts such an asset.
    public func matchedWeatherConditions(_ asset: AssetRecord, context: SelectionContext) -> Set<String> {
        guard case .array(let info)? = asset.relevancyData?.objectValue?["info"] else { return [] }
        return info.reduce(into: Set<String>()) { matched, entry in
            guard let weather = entry.objectValue?["weather"] else { return }
            matched.formUnion(tokens(in: weather, fallbackKey: "weather").intersection(context.weatherConditions))
        }
    }

    /// The product of tvOS's relevancy boosters for an eligible asset
    /// (IdleCharacterUI, tvOS 27.3), or nil when one of them fully
    /// deboosts it. Each kind of tag multiplies the score by its best
    /// matching entry: a time of day, a routine or a season by 1, an hourly
    /// event by 1.8, a weather condition by 1.8 when it differs from
    /// yesterday's and by 1 otherwise, a special day by 2, and a holiday
    /// season by 1.2 for an ActiveScene, 1.5 for a character animation and
    /// 1.8 for anything else. Fulfilled dependencies multiply it by 2.
    public func boost(
        _ asset: AssetRecord, category: RelevancyCategory, context: SelectionContext,
        yesterdaysWeather: Set<String>?
    ) -> RelevancyBoost? {
        evaluate(asset, category: category, lookup: ContextLookup(context),
                 yesterdaysWeather: yesterdaysWeather, collectTags: false)?.boost
    }

    /// Single-pass eligibility, boost, calendar-tag, and group-tag evaluation.
    /// Replaces 4 separate `JSONValue` tree traversals per candidate in
    /// `RelevancyEngine.score`.
    internal func evaluate(
        _ asset: AssetRecord, category: RelevancyCategory, lookup: ContextLookup,
        yesterdaysWeather: Set<String>?, collectTags: Bool = true
    ) -> Evaluation? {
        let lookup = lookup.forScene(asset)
        guard asset.integrity?.valid != false,
              dependenciesMatch(asset, lookup: lookup),
              exclusionsMatch(asset, lookup: lookup) else { return nil }
        let context = lookup.context
        guard let relevancy = asset.relevancyData?.objectValue else {
            return Evaluation(boost: RelevancyBoost(factor: 1.0, matchesSpecialDay: false),
                              calendarTags: [], groupTags: [])
        }
        var factor = 1.0
        var matchesSpecialDay = false
        var calTags: Set<String> = []
        var grpTags: Set<String> = []

        if case .array(let info) = relevancy["info"] {
            // -1 marks a condition kind present on the asset that has not yet
            // matched any entry; >= 0 holds the best matching boost factor.
            var bestByKind: [String: Double] = [:]
            for entry in info {
                guard let clauses = entry.objectValue, !clauses.isEmpty else { continue }
                if collectTags, let calendar = clauses["calendar"] {
                    calTags.formUnion(tokens(in: calendar, fallbackKey: "calendar"))
                }
                if clauses.keys.allSatisfy(Self.descriptiveKeys.contains) {
                    if collectTags {
                        grpTags.formUnion(matchedGroupTags(in: clauses, lookup: lookup))
                    }
                    continue
                }
                let kind = Self.clauseKindKey(clauses)
                guard matches(clauses, lookup: lookup) else {
                    if bestByKind[kind] == nil { bestByKind[kind] = -1 }
                    continue
                }
                if collectTags {
                    grpTags.formUnion(matchedGroupTags(in: clauses, lookup: lookup))
                }
                var entryFactor = 1.0
                for (key, value) in clauses {
                    switch key {
                    case "weather", "moonPhase", "moon":
                        // The packs author moon phases as weather conditions
                        // ("moonFull"), and the saver records today's moon
                        // phase with the weather, so a phase gets the boost
                        // only on its first day, like any other condition.
                        let matched = tokens(in: value, fallbackKey: key).intersection(lookup.weatherAndMoon)
                        if let yesterdaysWeather, !matched.isEmpty, matched.isDisjoint(with: yesterdaysWeather) {
                            entryFactor *= RelevancyBoosts.weatherNew
                        } else {
                            entryFactor *= RelevancyBoosts.weatherOld
                        }
                    case "hourlyEvent":
                        entryFactor *= RelevancyBoosts.hourlyEvent
                    case "calendar":
                        let matched = tokens(in: value, fallbackKey: key).intersection(context.calendarEvents)
                        var bestCal = 1.0
                        for event in matched {
                            let val = RelevancyBoosts.calendar(event, category: category)
                            if val == RelevancyBoosts.specialDay { matchesSpecialDay = true }
                            if val > bestCal { bestCal = val }
                        }
                        entryFactor *= bestCal
                    default:
                        break
                    }
                }
                let prev = bestByKind[kind] ?? -1
                if entryFactor > prev { bestByKind[kind] = entryFactor }
            }
            for (_, val) in bestByKind {
                guard val >= 0 else { return nil }
                factor *= val
            }
        }
        if case .array(let dependencies)? = relevancy["dependencies"], !dependencies.isEmpty {
            factor *= RelevancyBoosts.dependenciesFulfilled
        }
        return Evaluation(boost: RelevancyBoost(factor: factor, matchesSpecialDay: matchesSpecialDay),
                          calendarTags: calTags, groupTags: grpTags)
    }

    private static func clauseKindKey(_ clauses: [String: JSONValue]) -> String {
        if clauses.count == 1, let only = clauses.keys.first { return only }
        return clauses.keys.sorted().joined(separator: "+")
    }

    /// The asset's tags that tvOS's group recency counts, as "kind:value":
    /// calendar, routine, hourly event, weather, reaction trigger and
    /// special characteristic tags; not times of day or scene locations.
    public func groupTags(_ asset: AssetRecord) -> Set<String> {
        guard case .array(let info)? = asset.relevancyData?.objectValue?["info"] else { return [] }
        return info.reduce(into: Set<String>()) { tags, entry in
            guard let clauses = entry.objectValue else { return }
            for (key, value) in clauses where Self.groupRecencyKinds.contains(key) {
                for tok in tokens(in: value, fallbackKey: key) {
                    if key == "calendar", tok == "anyDay" { continue }
                    tags.insert("\(key):\(tok)")
                }
            }
        }
    }

    /// The subset of `groupTags(_:)` that actually matched `context`.
    /// Multi-holiday clips (e.g. `newYearsEve` + `newYearsDay` + `fourthOfJuly`)
    /// must only cool down the tag that triggered playback, not future days.
    public func groupTags(_ asset: AssetRecord, matching context: SelectionContext) -> Set<String> {
        let lookup = ContextLookup(context).forScene(asset)
        guard case .array(let info)? = asset.relevancyData?.objectValue?["info"] else { return [] }
        var tags: Set<String> = []
        for entry in info {
            guard let clauses = entry.objectValue, !clauses.isEmpty else { continue }
            if clauses.keys.allSatisfy(Self.descriptiveKeys.contains) || matches(clauses, lookup: lookup) {
                tags.formUnion(matchedGroupTags(in: clauses, lookup: lookup))
            }
        }
        return tags
    }

    private func matchedGroupTags(in clauses: [String: JSONValue], lookup: ContextLookup) -> Set<String> {
        let context = lookup.context
        var result: Set<String> = []
        for (key, value) in clauses where Self.groupRecencyKinds.contains(key) {
            let toks = tokens(in: value, fallbackKey: key)
            let active: Set<String>
            switch key {
            case "calendar":
                var matched = toks.intersection(context.calendarEvents)
                matched.remove("anyDay")
                active = matched
            case "weather":
                active = toks.intersection(lookup.weatherAndMoon)
            case "routine":
                active = toks.intersection(lookup.routines)
            case "hourlyEvent":
                active = toks.intersection(context.hourlyEvents)
            default:
                active = toks
            }
            for tok in active { result.insert("\(key):\(tok)") }
        }
        return result
    }

    /// Every calendar tag of the asset, matching today or not.
    public func calendarTags(_ asset: AssetRecord) -> Set<String> {
        guard case .array(let info)? = asset.relevancyData?.objectValue?["info"] else { return [] }
        return info.reduce(into: Set<String>()) { tags, entry in
            if let value = entry.objectValue?["calendar"] { tags.formUnion(tokens(in: value, fallbackKey: "calendar")) }
        }
    }

    /// Apple's `isRelevancyWeather`: the asset names a weather condition.
    /// Such a visitor draws its length from the weather duration pool.
    public func isWeatherItem(_ asset: AssetRecord) -> Bool {
        guard case .array(let info)? = asset.relevancyData?.objectValue?["info"] else { return false }
        return info.contains { $0.objectValue?["weather"] != nil }
    }

    static let groupRecencyKinds: Set<String> = [
        "calendar", "routine", "hourlyEvent", "weather", "reactionTrigger", "specialCharacteristic",
    ]

    /// Ambient beds combine their tags conjunctively across kinds: a
    /// `spring`/`summer` + `morning`/`afternoon` bed needs one match of each
    /// kind, plus the location dependency on the mounted IdleScene.
    public func matchesEveryKind(_ asset: AssetRecord, context: SelectionContext) -> Bool {
        let lookup = ContextLookup(context).forScene(asset)
        guard asset.integrity?.valid != false,
              dependenciesMatch(asset, lookup: lookup),
              exclusionsMatch(asset, lookup: lookup) else { return false }
        guard case .array(let info)? = asset.relevancyData?.objectValue?["info"] else { return true }
        return bestMatchPerKind(info, lookup: lookup) != nil
    }

    /// Groups entries by the kinds of condition they name. Every kind needs
    /// one matching entry; returns the most specific match, or nil.
    private func bestMatchPerKind(_ info: [JSONValue], lookup: ContextLookup) -> Int? {
        // -1 marks a kind none of whose entries match.
        var bestByKind: [String: Int] = [:]
        for candidate in info {
            guard let clauses = candidate.objectValue, !clauses.isEmpty else { continue }
            let kind = Self.clauseKindKey(clauses)
            let match = matches(clauses, lookup: lookup) ? specificity(clauses) : -1
            bestByKind[kind] = max(bestByKind[kind] ?? -1, match)
        }
        guard bestByKind.values.allSatisfy({ $0 >= 0 }) else { return nil }
        return bestByKind.values.max() ?? 0
    }

    private func matches(_ clauses: [String: JSONValue], lookup: ContextLookup) -> Bool {
        let context = lookup.context
        return clauses.allSatisfy { key, value in
            guard let object = value.objectValue else { return true }
            return object.allSatisfy { field, expected in
                let expectedValues = tokens(in: expected, fallbackKey: field)
                switch key {
                // IdleCharacterCore represents lunar phase visitors as
                // RelevancyWeatherCondition values (moonFull, moonFirstQuarter,
                // and so on), although our context keeps ephemeris separate
                // from current atmospheric weather.
                case "weather":
                    return !lookup.weatherAndMoon.isDisjoint(with: expectedValues)
                case "timeOfDay": return context.timeOfDay.map(expectedValues.contains) ?? false
                case "routine":
                    return !lookup.routines.isDisjoint(with: expectedValues)
                case "calendar": return !context.calendarEvents.isDisjoint(with: expectedValues)
                case "hourlyEvent": return !context.hourlyEvents.isDisjoint(with: expectedValues)
                case "moonPhase", "moon": return !context.moonPhases.isDisjoint(with: expectedValues)
                // An IdleScene's own `sceneLocation` is a tag, not a
                // condition. It constrains only assets resolved against a
                // mounted scene (ambient beds), where the context names it.
                case "sceneLocation": return context.sceneLocation.map(expectedValues.contains) ?? true
                default: return true
                }
            }
        }
    }

    private func tokens(in value: JSONValue, fallbackKey: String) -> Set<String> {
        switch value {
        case .string(let value): return [value]
        case .array(let values): return Set(values.flatMap { tokens(in: $0, fallbackKey: fallbackKey) })
        case .object(let object):
            if object.isEmpty { return [fallbackKey] }
            return Set(object.flatMap { key, value in
                let nested = tokens(in: value, fallbackKey: key)
                return nested.isEmpty ? [key] : Array(nested)
            })
        default: return []
        }
    }

    private func specificity(_ clauses: [String: JSONValue]) -> Int {
        clauses.reduce(0) { partial, item in
            let weight: Int
            switch item.key { case "calendar": weight = 80; case "hourlyEvent": weight = 65; case "weather", "moonPhase", "moon": weight = 50; case "timeOfDay": weight = 30; case "routine": weight = 25; default: weight = 10 }
            return partial + weight
        }
    }

    private func dependenciesMatch(_ asset: AssetRecord, lookup: ContextLookup) -> Bool {
        let context = lookup.context
        guard let values = asset.relevancyData?.objectValue?["dependencies"], case .array(let dependencies) = values else { return true }
        return dependencies.allSatisfy { dependency in
            if let name = dependency.stringValue { return context.fulfilledDependencies.contains(name) }
            guard let object = dependency.objectValue else { return true }
            if let category = object["category"]?.stringValue,
               !context.activeCategories.contains(category) {
                return false
            }
            if case .array(let infos) = object["info"], !infos.isEmpty {
                return infos.contains { info in
                    guard let clauses = info.objectValue else { return false }
                    return matches(clauses, lookup: lookup)
                }
            }
            return true
        }
    }

    private func exclusionsMatch(_ asset: AssetRecord, lookup: ContextLookup) -> Bool {
        let context = lookup.context
        guard let values = asset.relevancyData?.objectValue?["exclusions"], case .array(let exclusions) = values else { return true }
        return exclusions.allSatisfy { exclusion in
            if let name = exclusion.stringValue { return !context.excludedValues.contains(name) }
            guard let object = exclusion.objectValue else { return true }
            // An exclusion object is conjunctive. For example, an action
            // excluded by `sceneFullscreenEffectVisitor` in windy weather is
            // still valid on a windy day when no full-screen visitor is
            // active. Treating the weather clause alone as an exclusion
            // removes a large part of Apple's authored action graph.
            if let category = object["category"]?.stringValue,
               !context.activeCategories.contains(category) {
                return true
            }
            if case .array(let infos) = object["info"], !infos.isEmpty {
                let matchesInfo = infos.contains { info in
                    guard let clauses = info.objectValue else { return false }
                    return matches(clauses, lookup: lookup)
                }
                return !matchesInfo
            }
            return object["category"]?.stringValue == nil
        }
    }

    private func dependencyBoost(_ asset: AssetRecord, lookup: ContextLookup) -> Int {
        let context = lookup.context
        guard let values = asset.relevancyData?.objectValue?["dependencies"], case .array(let dependencies) = values else { return 0 }
        return dependencies.reduce(0) { partial, item in
            if let name = item.stringValue, context.fulfilledDependencies.contains(name) { return partial + 15 }
            if let object = item.objectValue {
                let categoryMatches = object["category"]?.stringValue
                    .map(context.activeCategories.contains) ?? true
                let infoMatches: Bool
                if case .array(let infos) = object["info"], !infos.isEmpty {
                    infoMatches = infos.contains { info in
                        guard let clauses = info.objectValue else { return false }
                        return matches(clauses, lookup: lookup)
                    }
                } else {
                    infoMatches = true
                }
                if categoryMatches && infoMatches { return partial + 15 }
            }
            return partial
        }
    }

    private func recencyPenalty(_ asset: AssetRecord, memory: SelectionMemory) -> Int {
        if memory.lastSelectedID == asset.id { return 100 }
        if let index = memory.recentIDs.firstIndex(of: asset.id) { return max(5, 40 - index * 5) }
        return min(memory.playCounts[asset.id, default: 0], 15)
    }
}
