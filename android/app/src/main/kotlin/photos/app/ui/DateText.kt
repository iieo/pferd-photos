package photos.app.ui

import android.content.Context
import android.text.format.DateFormat
import photos.app.R
import photos.app.data.Photo
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.time.temporal.TemporalAccessor
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap

object DateText {
    private val formatters = ConcurrentHashMap<Pair<Locale, String>, DateTimeFormatter>()

    private fun format(date: TemporalAccessor, skeleton: String): String {
        val locale = Locale.getDefault()
        return formatters.getOrPut(locale to skeleton) {
            DateTimeFormatter.ofPattern(DateFormat.getBestDateTimePattern(locale, skeleton), locale)
        }.format(date)
    }

    fun day(date: LocalDate) = format(date, if (isThisYear(date)) "EEEEdMMMM" else "EEEEdMMMMyyyy")
    fun month(date: LocalDate) = if (isThisYear(date)) format(date, "LLLL") else monthAndYear(date)
    fun monthAndYear(date: LocalDate) = format(date, "LLLLyyyy")
    fun year(date: LocalDate) = format(date, "yyyy")
    fun fullDay(photo: Photo) = format(photo.time, "dMMMMyyyy")
    fun time(photo: Photo, context: Context) = format(photo.time, if (DateFormat.is24HourFormat(context)) "Hmm" else "hmm")

    private fun isThisYear(date: LocalDate) = date.year == LocalDate.now().year

    val Photo.time: ZonedDateTime get() = Instant.ofEpochMilli(takenAt).atZone(ZoneId.systemDefault())

    fun duration(milliseconds: Long): String {
        val seconds = (milliseconds + 500) / 1000
        val rest = "%02d".format(seconds % 60)
        return if (seconds >= 3600) "${seconds / 3600}:${"%02d".format(seconds / 60 % 60)}:$rest" else "${seconds / 60}:$rest"
    }

    fun spoken(photo: Photo, context: Context): String = buildList {
        add(context.getString(if (photo.isVideo) R.string.video else R.string.photo))
        add(fullDay(photo))
        add(time(photo, context))
        if (photo.isVideo) {
            val seconds = ((photo.durationMs + 500) / 1000).toInt()
            if (seconds >= 60) add(context.resources.getQuantityString(R.plurals.minutes, seconds / 60, seconds / 60))
            if (seconds % 60 > 0 || seconds == 0) add(context.resources.getQuantityString(R.plurals.seconds, seconds % 60, seconds % 60))
        }
        if (photo.isFavorite) add(context.getString(R.string.favorite))
    }.joinToString(", ")
}
