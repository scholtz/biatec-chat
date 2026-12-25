package io.biatec.authenticator

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

/** T-290: another app that reports a wrong size for its file must not end this one. Runs on the developer's machine: gradlew :app:testDebugUnitTest. */
class PickedFileTest {
    private val calls = mutableListOf<String>()

    private fun deliver(code: Int, fault: () -> Unit) =
        deliverActivityResult(code, { calls += "file"; fault() }, { calls += "no file" })

    @Test
    fun aFileThatCanBeReadIsHandedOverOnce() {
        deliver(PICK_ONE_FILE) {}
        assertEquals(listOf("file"), calls)
    }

    @Test
    fun aWrongSizeBecomesAFileThatCannotBeRead() {
        for (size in listOf(-1, Int.MAX_VALUE)) {
            calls.clear()
            // What the plugin does with it: NegativeArraySizeException, OutOfMemoryError.
            deliver(PICK_ONE_FILE) { ByteArray(size) }
            assertEquals("$size", listOf("file", "no file"), calls)
        }
    }

    @Test
    fun theFaultOfAnythingElseIsNotHidden() {
        assertThrows(IllegalStateException::class.java) { deliver(PICK_ONE_FILE + 1) { error("a fault") } }
        assertEquals(listOf("file"), calls)
    }

    /** The code is a private constant of the plugin: an update that changes it would switch the guard off unseen. */
    @Test
    fun theCodeIsTheOneOfThePlugin() {
        val field = Class.forName("dev.flutter.packages.file_selector_android.FileSelectorApiImpl").getDeclaredField("OPEN_FILE")
        field.isAccessible = true
        assertEquals(PICK_ONE_FILE, field.getInt(null))
    }
}
