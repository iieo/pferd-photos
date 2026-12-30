package photos.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import photos.app.data.ExifDates
import photos.app.data.GridGeometry
import photos.app.data.GridZoom
import photos.app.data.Grouping
import photos.app.data.Section
import photos.app.data.Timeline
import java.time.LocalDate
import java.time.LocalDateTime
import java.time.ZoneId

class TimelineTest {
    private val berlin = ZoneId.of("Europe/Berlin")
    private fun at(text: String) = LocalDateTime.parse(text).atZone(berlin).toInstant().toEpochMilli()

    @Test
    fun groupsByDayAtMidnightOfTheLocalTimeZone() {
        val times = listOf(at("2026-06-14T00:00"), at("2026-06-13T23:59:59"), at("2026-06-13T08:00"), at("2025-06-13T08:00"))
        assertEquals(
            listOf(Section(LocalDate.of(2026, 6, 14), 0, 1), Section(LocalDate.of(2026, 6, 13), 1, 3), Section(LocalDate.of(2025, 6, 13), 3, 4)),
            Timeline.sections(times, Grouping.DAY, berlin),
        )
    }

    @Test
    fun daysWithADifferentLengthStayTogether() {
        // The clocks change on 25 October 2026, that day has 25 hours.
        val times = listOf(at("2026-10-26T00:10"), at("2026-10-25T23:50"), at("2026-10-25T00:10"))
        assertEquals(listOf(1, 2), Timeline.sections(times, Grouping.DAY, berlin).map { it.count })
    }

    @Test
    fun datesFromExif() {
        assertEquals(at("2024-08-09T13:01:00"), ExifDates.parse("2024:08:09 13:01:00", null, berlin))
        assertEquals(at("2024-08-09T13:01:00"), ExifDates.parse("2024:08:09 14:01:00", "+03:00", berlin))
        assertEquals(at("2024-08-09T13:01:00"), ExifDates.parse("2024:08:09 13:01:00", "?", berlin))
        for (text in listOf(null, "", "0000:00:00 00:00:00", "    :  :     :  :  ")) assertEquals(0L, ExifDates.parse(text, null, berlin))
    }

    @Test
    fun groupsByMonth() {
        val times = listOf(at("2026-06-14T12:00"), at("2026-06-01T00:00"), at("2026-05-31T23:59"))
        assertEquals(listOf(LocalDate.of(2026, 6, 1), LocalDate.of(2026, 5, 1)), Timeline.sections(times, Grouping.MONTH, berlin).map { it.start })
        assertTrue(Timeline.sections(emptyList(), Grouping.MONTH, berlin).isEmpty())
    }

    @Test
    fun zoomStepsAndGrouping() {
        assertEquals(listOf(2, 3, 4, 6, 9), GridZoom.levels)
        assertNull(GridZoom.larger(2))
        assertNull(GridZoom.smaller(9))
        assertEquals(3, GridZoom.larger(4))
        assertEquals(6, GridZoom.smaller(4))
        assertEquals(listOf(Grouping.DAY, Grouping.DAY, Grouping.DAY, Grouping.MONTH, Grouping.MONTH), GridZoom.levels.map(GridZoom::grouping))
        assertEquals(4, GridZoom.columnsOnScreen(4, 411f))
        assertEquals(12, GridZoom.columnsOnScreen(4, 1100f))
    }

    private val sections = listOf(Section(LocalDate.of(2026, 6, 14), 0, 5), Section(LocalDate.of(2026, 6, 12), 5, 6), Section(LocalDate.of(2026, 6, 10), 6, 14))
    private val geometry = GridGeometry(sections, columns = 4, width = 406, spacing = 2, headerHeight = 50)

    @Test
    fun geometryKnowsEveryPlace() {
        assertEquals(100, geometry.side)
        assertEquals(3 * 50L + 5 * 102, geometry.height)
        assertEquals(50L, geometry.topOfPhoto(3))
        assertEquals(152L, geometry.topOfPhoto(4))
        assertEquals(254L + 50, geometry.topOfPhoto(5))
        assertNull(geometry.photoAt(10f, 20))
        assertEquals(1, geometry.photoAt(110f, 60))
        assertNull("behind the last photo of a day", geometry.photoAt(300f, 160))
        assertEquals(4, geometry.nearestPhoto(300f, 160))
        assertEquals(13, geometry.nearestPhoto(405f, 100_000))
        assertNull(geometry.photoAt(0f, geometry.height))
    }

    @Test
    fun positionsAndDistancesMatch() {
        for (y in 0..<geometry.height) {
            assertEquals(y, geometry.yOf(geometry.positionAt(y)))
        }
        for (photo in 0..<14) {
            assertEquals(photo, geometry.photoAt((photo - sections.last { it.from <= photo }.from) % 4 * 102f, geometry.topOfPhoto(photo)))
        }
    }

    @Test
    fun largeLibrariesAreFast() {
        val times = List(100_000) { 1_780_000_000_000 - it * 1_000_000L }
        val start = System.nanoTime()
        val days = Timeline.sections(times, Grouping.DAY, berlin)
        val large = GridGeometry(days, 4, 1080, 4, 130)
        assertEquals(99_999, large.nearestPhoto(1080f, large.height))
        assertEquals(100_000, days.sumOf { it.count })
        assertTrue((System.nanoTime() - start) / 1_000_000 < 1_000)
    }
}
