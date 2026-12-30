package photos.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import photos.app.data.DeviceEdits
import photos.app.data.Memories
import photos.app.data.Photo
import photos.app.data.SearchQuery
import photos.app.data.startMillis
import java.time.LocalDate
import java.time.ZoneOffset
import java.util.Locale

class SearchQueryTest {
    private fun parse(text: String, locale: Locale = Locale.GERMANY) = SearchQuery.parse(text, 2024..2026, locale)
    private fun days(from: String, until: String) = SearchQuery.Days(LocalDate.parse(from), LocalDate.parse(until))

    @Test
    fun understandsDatesInBothLanguages() {
        assertEquals(listOf(days("2024-06-01", "2024-07-01")), parse("Juni 2024")?.dates)
        assertEquals(listOf(days("2024-06-01", "2024-07-01")), parse("june 2024", Locale.US)?.dates)
        assertEquals(listOf(days("2026-06-14", "2026-06-15")), parse("14. Juni 2026")?.dates)
        assertEquals(listOf(days("2025-01-01", "2026-01-01")), parse("2025")?.dates)
        assertEquals(3, parse("März")?.dates?.size)
        assertEquals("only 2024 has this day", listOf(days("2024-02-29", "2024-03-01")), parse("29. Februar")?.dates)
    }

    @Test
    fun understandsKindsAndRejectsTheRest() {
        assertEquals(setOf(SearchQuery.Kind.VIDEOS), parse("Videos")?.kinds)
        assertEquals(setOf(SearchQuery.Kind.SCREENSHOTS), parse("Bildschirmfotos 2026")?.kinds)
        for (text in listOf("", "  ", "Hund", "14.", "31. Februar 2026", "Juni Mai", "99")) assertNull(text, parse(text))
    }

    @Test
    fun filtersByEverythingAtOnce() {
        val day = LocalDate.of(2026, 6, 14).startMillis(ZoneOffset.UTC)
        fun photo(id: String, at: Long, isVideo: Boolean) = Photo(id, isVideo, at, 1, 1, 0, false, false, null)
        val photos = listOf(photo("next", day + 86_400_000, true), photo("hit", day, true), photo("picture", day, false), photo("before", day - 1, true))
        assertEquals(listOf("hit"), parse("Video 14 Juni 2026")!!.filter(photos, ZoneOffset.UTC).map { it.id })
    }

    @Test
    fun memoriesSkipYearsWithoutThatDay() {
        assertEquals(listOf(1, 2), Memories.days(LocalDate.of(2026, 12, 29), 2024..2026).map { it.first })
        assertEquals(listOf(4), Memories.days(LocalDate.of(2024, 2, 29), 2019..2024).map { it.first })
    }

    @Test
    fun albumNames() {
        for (name in listOf("Urlaub 2026", "Küche & Garten", "ä")) assertTrue(name, DeviceEdits.isValidTitle(name))
        for (name in listOf("", " ", "../DCIM", "a/b", ".versteckt", "a\u0000b", "x".repeat(81))) assertFalse(name, DeviceEdits.isValidTitle(name))
    }
}
