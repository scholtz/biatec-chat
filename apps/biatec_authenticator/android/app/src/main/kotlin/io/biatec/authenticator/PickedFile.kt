package io.biatec.authenticator

/**
 * The request code of `file_selector_android` for one file (`FileSelectorApiImpl.OPEN_FILE`). The plugin makes a buffer of the size the chosen app reports for its file, before it reads anything
 * (0.5.2+11), so a wrong size (negative, or larger than the memory) throws in the activity's result callback and would end the app.
 */
internal const val PICK_ONE_FILE = 221

/**
 * Hands the result of an activity to the plugins with [deliver]. When the file picker fails on what another app answered, the same result is handed over without a file ([deliverNoFile]): the plugin
 * then tells Dart that the file could not be read, and the screen says so. Whatever else throws is a fault of the app and is not hidden.
 */
internal fun deliverActivityResult(requestCode: Int, deliver: () -> Unit, deliverNoFile: () -> Unit) {
    try {
        deliver()
    } catch (e: Exception) {
        if (requestCode != PICK_ONE_FILE) throw e
        deliverNoFile()
    } catch (e: OutOfMemoryError) {
        // One array that did not fit: nothing else is short of memory.
        if (requestCode != PICK_ONE_FILE) throw e
        deliverNoFile()
    }
}
