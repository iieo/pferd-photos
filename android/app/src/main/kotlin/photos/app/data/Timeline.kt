package photos.app.data

import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId

enum class Grouping { DAY, MONTH }

/** Photos `from until to` of a list that belong to one day or month. */
data class Section(val start: LocalDate, val from: Int, val to: Int) {
    val count get() = to - from
}

object Timeline {
    /** [takenAt] must be sorted newest first. */
    fun sections(takenAt: List<Long>, grouping: Grouping, zone: ZoneId): List<Section> {
        val result = mutableListOf<Section>()
        var from = 0
        var start: LocalDate? = null
        // Asking the calendar only at the edges keeps this fast for very large libraries.
        var begin = 0L
        var end = 0L
        for ((index, time) in takenAt.withIndex()) {
            if (start != null && time in begin..<end) continue
            if (start != null) result += Section(start, from, index)
            val day = Instant.ofEpochMilli(time).atZone(zone).toLocalDate()
            val first = if (grouping == Grouping.DAY) day else day.withDayOfMonth(1)
            val next = if (grouping == Grouping.DAY) first.plusDays(1) else first.plusMonths(1)
            start = first
            begin = first.atStartOfDay(zone).toInstant().toEpochMilli()
            end = next.atStartOfDay(zone).toInstant().toEpochMilli()
            from = index
        }
        if (start != null) result += Section(start, from, takenAt.size)
        return result
    }

    fun sectionOf(index: Int, sections: List<Section>): Int =
        sections.binarySearch { if (index < it.from) 1 else if (index >= it.to) -1 else 0 }
}

object GridZoom {
    val levels = listOf(2, 3, 4, 6, 9)
    const val STANDARD = 4

    fun grouping(columns: Int) = if (columns >= 6) Grouping.MONTH else Grouping.DAY
    fun larger(columns: Int): Int? = levels.lastOrNull { it < columns }
    fun smaller(columns: Int): Int? = levels.firstOrNull { it > columns }

    /** A setting looks about the same on every screen, so wide screens get more photos per row. */
    fun columnsOnScreen(columns: Int, widthDp: Float): Int = columns * maxOf(1, (widthDp / 340).toInt())
}

/**
 * Where every photo and heading sits, in pixels from the top of the list. Known without laying anything out,
 * which is what makes jumping through time and zooming around a photo exact.
 */
class GridGeometry(
    val sections: List<Section>,
    val columns: Int,
    private val width: Int,
    val spacing: Int,
    val headerHeight: Int,
) {
    data class Position(val item: Int, val offset: Int)

    val side: Int = ((width - spacing * (columns - 1)) / columns).coerceAtLeast(1)
    private val row = side + spacing
    private val tops = LongArray(sections.size + 1)

    init {
        for ((index, section) in sections.withIndex()) tops[index + 1] = tops[index] + headerHeight + rows(section) * row.toLong()
    }

    val height: Long get() = tops.last()

    private fun rows(section: Section) = (section.count + columns - 1) / columns

    fun itemOfHeader(section: Int): Int = sections[section].from + section

    fun topOfHeader(section: Int): Long = tops[section]

    fun topOfPhoto(photo: Int): Long {
        val section = Timeline.sectionOf(photo, sections)
        return tops[section] + headerHeight + (photo - sections[section].from) / columns * row.toLong()
    }

    /** The list item at the upper edge and how far it is scrolled out. */
    fun positionAt(y: Long): Position {
        if (sections.isEmpty()) return Position(0, 0)
        val section = sectionAt(y)
        val inside = (y.coerceAtLeast(0) - tops[section]).toInt()
        if (inside < headerHeight) return Position(itemOfHeader(section), inside)
        val line = ((inside - headerHeight) / row).coerceAtMost(rows(sections[section]) - 1)
        return Position(itemOfHeader(section) + 1 + line * columns, inside - headerHeight - line * row)
    }

    /** The reverse of [positionAt]. */
    fun yOf(position: Position): Long {
        if (sections.isEmpty()) return 0
        val section = sectionOfItem(position.item)
        val inside = position.item - itemOfHeader(section)
        val top = if (inside == 0) tops[section] else tops[section] + headerHeight + (inside - 1) / columns * row.toLong()
        return top + position.offset
    }

    fun sectionAt(y: Long): Int {
        val found = tops.binarySearch(y.coerceIn(0, (height - 1).coerceAtLeast(0)))
        return (if (found >= 0) found else -found - 2).coerceIn(0, (sections.size - 1).coerceAtLeast(0))
    }

    /** `null` on headings and empty places. */
    fun photoAt(x: Float, y: Long): Int? {
        if (sections.isEmpty() || y < 0 || y >= height) return null
        val section = sectionAt(y)
        val inside = y - tops[section] - headerHeight
        if (inside < 0) return null
        val column = (x / row).toInt().coerceIn(0, columns - 1)
        return (sections[section].from + (inside / row).toInt() * columns + column).takeIf { it < sections[section].to }
    }

    /** Like [photoAt], but always finds the closest photo. */
    fun nearestPhoto(x: Float, y: Long): Int? {
        if (sections.isEmpty()) return null
        photoAt(x, y)?.let { return it }
        val section = sectionAt(y)
        val inside = (y - tops[section] - headerHeight).coerceAtLeast(0)
        val column = (x / row).toInt().coerceIn(0, columns - 1)
        return (sections[section].from + (inside / row).toInt() * columns + column).coerceIn(sections[section].from, sections[section].to - 1)
    }

    private fun sectionOfItem(item: Int): Int {
        var low = 0
        var high = sections.size - 1
        while (low < high) {
            val middle = (low + high + 1) / 2
            if (itemOfHeader(middle) <= item) low = middle else high = middle - 1
        }
        return low
    }
}
