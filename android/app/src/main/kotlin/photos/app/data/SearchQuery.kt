package photos.app.data

import java.time.DateTimeException
import java.time.LocalDate
import java.time.Month
import java.time.MonthDay
import java.time.ZoneId
import java.time.format.TextStyle
import java.util.Locale

/** What a typed search means for the photos. Runs entirely on the device. */
data class SearchQuery(val kinds: Set<Kind> = emptySet(), val dates: List<Days> = emptyList()) {
    enum class Kind { VIDEOS, SCREENSHOTS, FAVORITES }

    /** The last day is not part of the range. */
    data class Days(val from: LocalDate, val until: LocalDate)

    fun filter(photos: List<Photo>, zone: ZoneId): List<Photo> {
        val ranges = dates.map { it.from.startMillis(zone)..<it.until.startMillis(zone) }
        return photos.filter { photo ->
            kinds.all { kind ->
                when (kind) {
                    Kind.VIDEOS -> photo.isVideo
                    Kind.SCREENSHOTS -> photo.isScreenshot
                    Kind.FAVORITES -> photo.isFavorite
                }
            } && (ranges.isEmpty() || ranges.any { photo.takenAt in it })
        }
    }

    companion object {
        private val separators = Regex("[^\\p{L}\\p{N}]+")

        /** `null` when a word is neither a date nor a kind of photo. */
        fun parse(text: String, years: IntRange, locale: Locale): SearchQuery? {
            val words = text.lowercase(locale).split(separators).filter { it.isNotEmpty() }
            if (words.isEmpty()) return null
            val kinds = mutableSetOf<Kind>()
            var year: Int? = null
            var month: Month? = null
            var day: Int? = null
            for (word in words) {
                val kind = kind(word)
                val number = word.toIntOrNull()
                when {
                    kind != null -> kinds += kind
                    number != null -> when {
                        number in 1800..9999 && year == null -> year = number
                        number in 1..31 && day == null -> day = number
                        else -> return null
                    }
                    month == null -> month = month(word, locale) ?: return null
                    else -> return null
                }
            }
            if (day != null && month == null) return null
            if (year == null && month == null) return SearchQuery(kinds)
            val dates = (year?.let(::listOf) ?: years.toList()).mapNotNull { days(it, month, day) }
            return if (dates.isEmpty()) null else SearchQuery(kinds, dates)
        }

        private fun days(year: Int, month: Month?, day: Int?): Days? = try {
            val from = LocalDate.of(year, month ?: Month.JANUARY, day ?: 1)
            Days(from, if (day != null) from.plusDays(1) else if (month != null) from.plusMonths(1) else from.plusYears(1))
        } catch (_: DateTimeException) {
            null
        }

        private fun month(word: String, locale: Locale): Month? {
            if (word.length < 3) return null
            return Month.entries.firstOrNull { it.getDisplayName(TextStyle.FULL_STANDALONE, locale).lowercase(locale).startsWith(word) }
        }

        private fun kind(word: String): Kind? = when (word) {
            "video", "videos", "film", "filme" -> Kind.VIDEOS
            "screenshot", "screenshots", "bildschirmfoto", "bildschirmfotos" -> Kind.SCREENSHOTS
            "favorit", "favoriten", "favorite", "favorites" -> Kind.FAVORITES
            else -> null
        }
    }
}

object Memories {
    /** Today's date in earlier years, newest first. */
    fun days(today: LocalDate, years: IntRange): List<Pair<Int, SearchQuery.Days>> =
        years.reversed().filter { it < today.year && MonthDay.from(today).isValidYear(it) }.map { year ->
            val day = today.withYear(year)
            today.year - year to SearchQuery.Days(day, day.plusDays(1))
        }
}

fun LocalDate.startMillis(zone: ZoneId): Long = atStartOfDay(zone).toInstant().toEpochMilli()
