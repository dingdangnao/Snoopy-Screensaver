# ActiveScene playback in 2.1.008

The complete 1.0.42 pack has 98 ActiveScene records across 70 IDs. Each decision uses local dates to filter installed bundles, then takes the newest available generation per ID. The start date is inclusive and the end date exclusive. An older seasonal copy can play when a newer bundle is closed.

- A scene needs one match per condition type. For instance, fireworks require both a matching date and a matching time of day. A descriptive tag such as `additionalCharacter` adds no requirement.
- A usable transition, recent playback and the other eligible scenes affect the result. A tie between the highest scores is random. Matching a time window does not interrupt the current scene.
- Calendar cooldowns for idle backgrounds are separate from movie cooldowns. A holiday movie can lead into a holiday background. The player reads `christmasMonth` (Dec 1–25) and `halloweenWeek` (Oct 23–30) from the installed pack.
- The table below covers the complete pack. Older installations can have different conditions. The references are [CalendarResolver](../Sources/SnoopyTVCore/CalendarResolver.swift), [IndexStore](../Sources/SnoopyTVCore/IndexStore.swift) and [SelectionPolicy](../Sources/SnoopyTVCore/SelectionPolicy.swift).

## Weather conditions

| Condition | AS videos |
|---|---|
| Winter and either icy or snowy | `101_AS001` |
| Snowy or icy in spring, fall or winter | `102_AS025` |
| Sunny or clear in summer | `102_AS026` |
| Stormy | `103_AS042` |
| Windy | `103_AS043` |
| Rainy or stormy | `103_AS045` |
| Foggy | `104_AS064` |

Open-Meteo uses the following mapping.

- WMO `0–1`: `clear`, plus `sunny` during daytime
- WMO `45, 48`: `foggy`
- WMO `51–55, 61–65, 80–82`: `rainy`
- WMO `56, 57, 66, 67`: `icy` and `rainy`
- WMO `71–77, 85, 86`: `snowy`
- WMO `95–99`: `stormy`
- Wind speed of at least `29 km/h`: additionally `windy`

A video that requires weather is ineligible without matching weather data.

## Daily routine conditions

| Local time | Routine | AS videos |
|---|---|---|
| 05:00–08:59 | `morning` | `102_AS018`, `102_AS029` |
| 08:00–10:59 weekends | `brunch` | `104_AS055` |
| 11:00–12:59 | `lunch` | `101_AS004` |
| 13:00–16:59 | `afternoon` | `103_AS033` |
| 17:00–19:29 | `dinner` | `101_AS004`, `103_AS044` |
| 19:30–22:59 | `bedtime` | `103_AS048`, `104_AS062` |
| 23:00–04:59 | `lateNight` | `103_AS048`, `104_AS062` |
| 08:00–10:59 weekdays | additional `goingToSchool` and `goingToWork` states | `103_AS037` |

## Time of day and New Year

The day runs from sunrise to solar noon, then to sunset. Evening runs from sunset until midnight, and late night from midnight until sunrise. Without sun data the boundaries are 07:00, 12:00 and 19:00. The late-night routine above is a separate condition.

The Dec 31 countdown uses the last 15 minutes of the year. Its Jan 1 variant shares the same video, sound and recent-play history. Other midnight events keep their usual 00:00–00:14 window. Fireworks use the older silent copy on Lunar New Year and July 4.

## Seasonal conditions

Seasons in the southern hemisphere are half a year apart from those in the northern. The latitude decides while weather is on and a location is known, otherwise the system time zone. Holidays keep their dates.

| Season | Northern hemisphere | Southern hemisphere | AS videos |
|---|---|---|---|
| `spring` | March 20 through June 20 | September 22 through December 20 | `101_AS003`, `102_AS013`, `102_AS014`, `102_AS025`, `103_AS030`, `104_AS049`, `104_AS056`, `104_AS061` |
| `summer` | June 21 through September 21 | December 21 through March 19 | `101_AS003`, `102_AS013`, `102_AS014`, `102_AS026`, `103_AS030`, `104_AS049`, `104_AS060`, `104_AS061` |
| `fall` | September 22 through December 20 | March 20 through June 20 | `102_AS014`, `102_AS025`, `103_AS030`, `104_AS063` |
| `winter` | December 21 through March 19 | June 21 through September 21 | `101_AS001`, `102_AS025`, `103_AS038`, `104_AS063` |

### Season start dates

| Northern hemisphere | Southern hemisphere | Condition | AS video |
|---|---|---|---|
| March 20 | September 22 | `startOfSpring` | `104_AS056` |
| June 21 | December 21 | `startOfSummer` | `104_AS060` |
| September 22 | March 20 | `startOfFall` | `103_AS047` |
| December 21 | June 21 | `startOfWinter` | `103_AS038` |

These dates are stable offline approximations. The screen saver does not calculate the exact astronomical equinox or solstice time for each year.

## General holidays

| Date or range | Event | AS videos |
|---|---|---|
| January 1 | `newYearsDay` | `104_AS053_A1`, `104_AS057`, `104_AS070` |
| First day of the first lunar month | `lunarNewYear` | `104_AS057` |
| February 14 | `valentinesDay` | `102_AS020` |
| April 22 | `earthDay` | `104_AS054` |
| Second Sunday in May | `mothersDay` | `104_AS058` |
| Third Sunday in June | `fathersDay` | `104_AS058` |
| July 4 | `fourthOfJuly` | `104_AS057` |
| Entire month of October | `halloweenSeason` | `103_AS035` |
| October 31 | `halloween` | `103_AS035`, `103_AS039` |
| November 15 onward | `thanksgivingSeason` | `103_AS046` |
| Fourth Thursday in November | `thanksgiving` | `103_AS032`, `103_AS046` |
| Entire December and January 1–6 | `christmasSeason` | `103_AS036` |
| December 1–25 | `christmasSeason` | `101_AS009`, `102_AS022`, `106_AS083` |
| December 24 | `christmasEve` | `101_AS009`, `102_AS022`, `103_AS036` |
| December 25 | `christmas` | `101_AS009`, `102_AS022`, `103_AS036` |
| December 31 | `newYearsEve` | `104_AS053`, `104_AS057` |

The runtime also produces `aprilFoolsDay`, `peanutsCharlieBrownDay`, and `peanutsCharlieBrownThanksgiving`, but no current AS video uses these conditions.

## Peanuts and Snoopy anniversaries

| Date | Event | AS video |
|---|---|---|
| July 20 | `peanutsMoonlanding` | `104_AS052` |
| August 10 | `peanutsSnoopysBirthday` | `102_AS023` |
| August 19 | `aviationDay` | `102_AS012` |
| October 2 | `peanutsFirstComicStrip` | `103_AS041` |
| October 4 | `peanutsSnoopyDebut` | `103_AS040` |
| December 16 | `peanutsBeethovensBirthday` | `102_AS024` |

## Complete per-video condition table

| AS video | Conditions including bundle windows |
|---|---|
| `101_AS001` | Winter and either icy or snowy |
| `101_AS002` | Any day, including July 20 |
| `101_AS003` | Spring, summer |
| `101_AS004` | Dinner, lunch |
| `101_AS005` | Any day, including football season |
| `101_AS006` | Generic |
| `101_AS007` | Generic |
| `101_AS008` | Feb 1–Apr 30 |
| `101_AS009` | Dec 1–25 |
| `101_AS010` | Generic |
| `101_AS011` | Generic |
| `102_AS012` | Any day, including Aviation Day |
| `102_AS013` | Spring, summer |
| `102_AS014` | Spring, summer, fall |
| `102_AS015` | Generic |
| `102_AS016` | Generic |
| `102_AS017` | Generic |
| `102_AS018` | Morning |
| `102_AS019` | Aug 1–Oct 31 |
| `102_AS020` | Valentine's Day |
| `102_AS021` | Generic |
| `102_AS022` | Dec 1–25 |
| `102_AS023` | Snoopy's birthday |
| `102_AS024` | Beethoven's birthday |
| `102_AS025` | Snowy or icy in spring, fall or winter |
| `102_AS026` | Sunny or clear in summer |
| `102_AS027` | Generic |
| `102_AS028` | Generic |
| `102_AS029` | Morning |
| `103_AS030` | Spring, summer, fall |
| `103_AS031` | Generic |
| `103_AS032` | Thanksgiving |
| `103_AS033` | Afternoon routine |
| `103_AS034` | Evening or late night |
| `103_AS035` | Halloween, Halloween season |
| `103_AS036` | Dec 1–Jan 6, silent after Dec 25 |
| `103_AS037` | Weekdays 08:00–10:59 |
| `103_AS038` | Start of winter, winter |
| `103_AS039` | Halloween during afternoon, evening or late night |
| `103_AS040` | Snoopy debut anniversary |
| `103_AS041` | October 2, evening or late night |
| `103_AS042` | Stormy |
| `103_AS043` | Windy |
| `103_AS044` | Dinner |
| `103_AS045` | Rainy, stormy |
| `103_AS046` | Thanksgiving, Thanksgiving season |
| `103_AS047` | Start of fall |
| `103_AS048` | Bedtime, late-night routine |
| `104_AS049` | Spring, summer |
| `104_AS050` | Generic |
| `104_AS051` | Generic |
| `104_AS052` | Moon-landing anniversary |
| `104_AS053` | Dec 31, 23:45–23:59 |
| `104_AS053_A1` | Jan 1, midnight to sunrise |
| `104_AS054` | Earth Day |
| `104_AS055` | Brunch |
| `104_AS056` | Start of spring, spring |
| `104_AS057` | Evening or late night on Dec 31, Jan 1, Lunar New Year or July 4 |
| `104_AS058` | Mother's Day, Father's Day |
| `104_AS059` | Generic |
| `104_AS060` | Start of summer, summer |
| `104_AS061` | Spring, summer |
| `104_AS062` | Bedtime or late-night routine |
| `104_AS063` | Fall, winter |
| `104_AS064` | Foggy |
| `104_AS070` | Jan 1, midnight to sunrise |
| `105_AS066` | Generic |
| `105_AS067` | Any day, including awards season |
| `105_AS068` | Any day, including basketball season |
| `106_AS083` | Dec 1–25 |
