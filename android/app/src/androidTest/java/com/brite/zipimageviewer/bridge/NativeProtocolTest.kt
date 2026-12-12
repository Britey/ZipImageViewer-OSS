package com.brite.zipimageviewer.bridge

import android.app.Application
import android.net.Uri
import android.os.SystemClock
import androidx.test.platform.app.InstrumentationRegistry
import com.brite.zipimageviewer.AppCoordinator
import com.brite.zipimageviewer.AppRepository
import com.facebook.react.bridge.BridgeReactContext
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.drop

import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.io.File

/** Exercises the shipping native boundary and process owner, independently of a JS runtime. */
class NativeProtocolTest {
    private val instrumentation get() = InstrumentationRegistry.getInstrumentation()
    private val app get() = instrumentation.targetContext.applicationContext as Application
    private lateinit var coordinator: AppCoordinator
    @Before fun before() {
        runBlocking { AppRepository.resetForTests() }
        File(app.filesDir, "archive-library").deleteRecursively()
        app.getSharedPreferences("reader", 0).edit().clear().commit()
        app.getSharedPreferences("archive-repository", 0).edit().clear().commit()
        main { coordinator = AppCoordinator.get(app) }
        await { coordinator.ready }
    }
    @After fun after() {
        runBlocking { AppRepository.resetForTests() }
        File(app.cacheDir, "bridge-reader-fixture.cbz").delete()
    }
    // Only the instrumentation thread waits. Suspending a dispatch leaves Main free for the save callback.
    private fun main(block: suspend CoroutineScope.() -> Unit) = runBlocking {
        withTimeout(30_000) { withContext(Dispatchers.Main, block) }
    }
    private inline fun rejects(block: () -> Unit) {
        assertTrue(runCatching(block).exceptionOrNull() is IllegalArgumentException)
    }
    private fun await(predicate: () -> Boolean) {
        val deadline = SystemClock.uptimeMillis() + 30_000
        var satisfied = false
        while (!satisfied && SystemClock.uptimeMillis() < deadline) {
            main { satisfied = predicate() }
            if (!satisfied) SystemClock.sleep(20)
        }
        assertTrue("Native operation did not finish", satisfied)
    }
    private fun snapshot(): JSONObject {
        lateinit var result: JSONObject
        main { result = JSONObject(coordinator.protocol.snapshot()) }
        return result
    }
    private fun command(command: JSONObject): JSONObject {
        lateinit var result: JSONObject
        main { result = JSONObject(coordinator.protocol.dispatch(command.toString(), null)) }
        return result
    }
    private fun readerFixture(): File {
        val file = File(app.cacheDir, "bridge-reader-fixture.cbz")
        instrumentation.context.assets.open("archive-fixtures/field-notes.cbz").use { input ->
            file.outputStream().use { input.copyTo(it) }
        }
        return file
    }
    @Test fun nativeOnlyObserversReceiveAsyncImportBeforeAnyComposeViewExists() {
        var readerEvent: JSONObject? = null
        val source = readerFixture()
        lateinit var observer: Job
        main {
            observer = CoroutineScope(Dispatchers.Main.immediate).launch {
                coordinator.changes.drop(1).collect {
                    val state = JSONObject(coordinator.protocol.snapshot())
                    if (!state.isNull("reader")) readerEvent = state
                }
            }
            coordinator.import(Uri.fromFile(source))
        }
        try {
            await { readerEvent != null || coordinator.error != null }
            assertNull(coordinator.error)
            assertEquals(coordinator.currentArchive!!.id, readerEvent!!.getJSONObject("reader").getString("archiveId"))
        } finally { main { observer.cancel(); coordinator.closeReader() } }
    }
    @Test fun snapshotsHaveStableRevisionsAndDurablePreferencesHaveOneOwner() {
        val first = snapshot()
        assertEquals(first.getLong("revision"), snapshot().getLong("revision"))
        val preferences = first.getJSONObject("preferences").put("showSlider", false)
        val changed = command(JSONObject().put("type", "updatePreferences").put("preferences", preferences))
        assertTrue(changed.getLong("revision") > first.getLong("revision"))
        assertFalse(app.getSharedPreferences("reader", 0).getBoolean("slider", true))
        assertFalse(changed.getJSONObject("preferences").getBoolean("showSlider"))
        main { assertSame(coordinator, AppCoordinator.get(app)) }
    }
    @Test fun doubleTapZoomDefaultsOnAndPersistsAcrossOwnerRecreation() {
        val first = snapshot()
        assertTrue(first.getJSONObject("preferences").getBoolean("doubleTapZoom"))
        command(JSONObject().put("type", "updatePreferences").put("preferences",
            first.getJSONObject("preferences").put("doubleTapZoom", false)))
        assertFalse(app.getSharedPreferences("reader", 0).getBoolean("doubleTapZoom", true))
        runBlocking { AppRepository.resetForTests() }
        main { coordinator = AppCoordinator.get(app) }
        await { coordinator.ready }
        assertFalse(snapshot().getJSONObject("preferences").getBoolean("doubleTapZoom"))
    }
    @Test fun moduleDetachPreservesStagedPasswordSessionAndRejectsLatePassword() {
        val source = File(app.cacheDir, "bridge-encrypted.zip")
        instrumentation.context.assets.open("archive-fixtures/encrypted.zip").use { input -> source.outputStream().use { input.copyTo(it) } }
        main { coordinator.import(Uri.fromFile(source)) }
        await { coordinator.passwordPrompt != null }
        val pending = snapshot().getJSONObject("import")
        val operationId = pending.getString("id")
        source.delete() // A reconnect/password retry must use native staged bytes.
        main {
            ZipImageViewerModule(BridgeReactContext(app)).invalidate()
            assertSame(coordinator, AppCoordinator.get(app))
        }
        assertEquals(operationId, snapshot().getJSONObject("import").getString("id"))
        command(JSONObject().put("type", "submitPassword").put("operationId", operationId).put("password", "test-password"))
        await { coordinator.currentArchive != null || coordinator.error != null }
        assertNull(coordinator.error)
        assertNotNull(coordinator.currentArchive)
        assertFalse(snapshot().toString().contains("test-password"))
        main {
            rejects {
                coordinator.protocol.dispatch(JSONObject().put("type", "submitPassword").put("operationId", operationId).put("password", "ignored").toString(), null)
            }
            coordinator.closeReader()
            coordinator.closeReader() // Close is idempotent and does not release a second lease.
        }
        assertTrue(snapshot().isNull("reader"))
    }
    @Test fun directionReplyReflectsTheSaveAndImmediateReopenCannotPassIt() {
        val source = readerFixture()
        main {
            coordinator.import(Uri.fromFile(source))
            coordinator.changes.first { !coordinator.busy }
            val id = coordinator.readerSessionId!!
            val direction = JSONObject().put("type", "setArchiveDirection").put("readerId", id)
            val state = JSONObject(coordinator.protocol.dispatch(direction.put("direction", "rtl").toString(), null))
            assertFalse(state.getJSONObject("preferences").getBoolean("reversed"))
            assertEquals("rtl", state.getJSONObject("reader").getJSONObject("ui").getString("directionOverride"))
            assertEquals(true, coordinator.archives.value.single().readingDirectionOverride)

            // Start a save, close and reopen on the same Main turn, before its callback can run.
            val save = async(start = CoroutineStart.UNDISPATCHED) {
                runCatching { coordinator.protocol.dispatch(direction.put("direction", "ltr").toString(), null) }
            }
            assertFalse(save.isCompleted)
            coordinator.closeReader()
            coordinator.open(coordinator.archives.value.single())
            assertTrue(save.await().exceptionOrNull() is IllegalArgumentException)
            coordinator.changes.first { !coordinator.busy }
            assertEquals(false, coordinator.currentArchive!!.readingDirectionOverride)
            rejects { coordinator.setArchiveDirection(id, true) }
            coordinator.setArchiveDirection(coordinator.readerSessionId!!, null)
            assertNull(coordinator.currentArchive!!.readingDirectionOverride)
            coordinator.closeReader()
        }
    }

    @Test fun removedRecordRejectsDirectionWriteWithoutChangingTheReader() {
        val source = readerFixture()
        main {
            coordinator.import(Uri.fromFile(source))
            coordinator.changes.first { !coordinator.busy }
            val record = coordinator.currentArchive!!
            coordinator.repository.remove(record.id)
            val command = JSONObject().put("type", "setArchiveDirection").put("readerId", coordinator.readerSessionId)
                .put("direction", "rtl")
            val failure = runCatching { coordinator.protocol.dispatch(command.toString(), null) }.exceptionOrNull()
            assertTrue(failure is IllegalStateException)
            assertEquals(record, coordinator.currentArchive)
            coordinator.closeReader()
        }
    }

    @Test fun bookmarksRejectStaleSelectionsAndReplyWithTheSavedFullPageIndex() {
        val source = readerFixture()
        main {
            coordinator.import(Uri.fromFile(source))
            coordinator.changes.first { !coordinator.busy }
            val id = coordinator.readerSessionId!!
            val order = JSONObject().put("sortCriterion", "filename").put("descending", false)
            val toggle = JSONObject().put("type", "toggleBookmark").put("readerId", id).put("order", order).put("page", 2)
            val path = coordinator.readerCoverPage(id, 1)!!.originalPath
            val canvas = coordinator.attachReaderAdapter(id)
            val surface = coordinator.readerSurface.copy(page = 2, displayedPage = 2, rotationPagePath = path)
            canvas.onState(surface)
            coordinator.progress(path)
            coordinator.readerAction(id, "openPages", null, false, null)
            rejects { coordinator.toggleBookmark("closed", 2) }
            rejects { coordinator.toggleBookmark(id, 1) }
            canvas.onState(surface.copy(scrubbing = true))
            rejects { coordinator.toggleBookmark(id, 2) }
            canvas.onState(surface)

            val save = async(start = CoroutineStart.UNDISPATCHED) { coordinator.protocol.dispatch(toggle.toString(), null) }
            assertFalse(save.isCompleted)
            rejects { coordinator.protocol.dispatch(toggle.toString(), null) }
            val ui = JSONObject(save.await()).getJSONObject("reader").getJSONObject("ui")
            assertEquals("[2]", ui.getJSONArray("bookmarkedPages").toString())
            assertEquals(setOf(path), coordinator.archives.value.single().bookmarks)

            val page = surface.count - 1
            coordinator.updatePreferences(coordinator.preferences.copy(descending = true))
            rejects { coordinator.toggleBookmark(id, 2) }
            canvas.onState(surface.copy(descending = true, page = page, displayedPage = page))
            assertEquals(listOf(page), coordinator.bookmarkedPages())
            toggle.put("page", page)
            rejects { coordinator.protocol.dispatch(toggle.toString(), null) }
            order.put("descending", true)
            val remove = async(start = CoroutineStart.UNDISPATCHED) {
                runCatching { coordinator.protocol.dispatch(toggle.toString(), null) }
            }
            coordinator.closeReader()
            coordinator.open(coordinator.archives.value.single())
            assertTrue(remove.await().exceptionOrNull() is IllegalArgumentException)
            coordinator.changes.first { !coordinator.busy }
            assertTrue(coordinator.currentArchive!!.bookmarks.isEmpty())
            coordinator.closeReader()
        }
    }

    @Test fun readerCommandsRejectOldSessionsAndOutOfOrderScrubsWithoutClosingTheirLeases() {
        val source = readerFixture()
        main { coordinator.import(Uri.fromFile(source)) }
        await { coordinator.currentArchive != null && !coordinator.busy }
        val id = snapshot().getJSONObject("reader").getString("id")
        val selected = mutableListOf<Pair<Int?, Boolean>>()
        main { coordinator.attachReaderAdapter(id).action = { action, page, scrub -> if (action == "seek") selected += page to scrub } }
        fun seek(sequence: Long, page: Int, scrub: Boolean) = command(JSONObject().put("type", "readerAction")
            .put("readerId", id).put("action", "seek").put("page", page).put("scrubbing", scrub).put("sequence", sequence))
        main {
            for (invalid in listOf(1.5, "2", -1, Double.POSITIVE_INFINITY)) {
                val raw = JSONObject().put("type", "readerAction").put("readerId", id).put("action", "seek")
                    .put("page", if (invalid == Double.POSITIVE_INFINITY) 2 else invalid).put("sequence", if (invalid == Double.POSITIVE_INFINITY) 9_007_199_254_740_992L else 1)
                rejects { coordinator.protocol.dispatch(raw.toString(), null) }
            }
        }
        seek(10, 2, true); seek(11, 3, false); seek(9, 1, true)
        assertEquals(listOf(2 to true, 3 to false), selected)
        main {
            rejects {
                coordinator.readerAction("expired", "close", null, false, null)
            }
            assertNotNull(coordinator.currentArchive)
        }
        main {
            val previous = coordinator.attachReaderAdapter(id)
            previous.onState(com.brite.zipimageviewer.reader.ReaderSurfaceState(count = 3, controls = false))
            previous.action = null
            val reconnected = coordinator.attachReaderAdapter(id)
            assertNotSame(previous, reconnected)
            assertFalse(reconnected.initialControls)
            previous.onState(com.brite.zipimageviewer.reader.ReaderSurfaceState(count = 3, controls = true))
            assertFalse(coordinator.readerSurface.controls)
        }
        command(JSONObject().put("type", "readerAction").put("readerId", id).put("action", "openPages"))
        assertEquals("pages", snapshot().getJSONObject("reader").getJSONObject("ui").getString("tool"))
        command(JSONObject().put("type", "readerAction").put("readerId", id).put("action", "back"))
        assertTrue(snapshot().getJSONObject("reader").getJSONObject("ui").isNull("tool"))
        command(JSONObject().put("type", "readerAction").put("readerId", id).put("action", "close"))
        assertTrue(snapshot().isNull("reader"))
        main { rejects { coordinator.readerAction(id, "close", null, false, null) } }
    }
    @Test fun storageWorkRemainsBusyAndRejectsOverlappingCommands() {
        main {
            val result = JSONObject(coordinator.protocol.dispatch("{\"type\":\"clearArchives\"}", null))
            assertTrue(result.getBoolean("busy"))
            rejects {
                coordinator.protocol.dispatch("{\"type\":\"pickArchive\"}", null)
            }
        }
        await { !coordinator.cacheSettingsBusy }
        assertFalse(snapshot().getBoolean("busy"))
    }
    @Test fun dismissedQuotaPreviewCannotBeCommittedByDelayedJavascript() {
        command(JSONObject().put("type", "previewCacheLimits").put("limits",
            JSONObject().put("maximumBytes", 500_000_000).put("maximumArchiveCount", 5)))
        await { coordinator.cachePreview != null && !coordinator.cacheSettingsBusy }
        val token = snapshot().getJSONObject("cachePreview").getString("token")
        command(JSONObject().put("type", "dismissCachePreview"))
        main {
            rejects {
                coordinator.protocol.dispatch(JSONObject().put("type", "applyCachePreview").put("token", token).toString(), null)
            }
        }
        assertEquals(2_000_000_000L, snapshot().getJSONObject("cache").getLong("maximumBytes"))
        assertTrue(snapshot().isNull("cachePreview"))
    }
    @Test fun staleIdsAndInvalidPreferenceValuesDoNotMutateState() {
        val before = snapshot()
        main {
            rejects { coordinator.protocol.dispatch("{\"type\":\"openArchive\",\"id\":\"missing\"}", null) }
            rejects {
                coordinator.protocol.dispatch(JSONObject().put("type", "updatePreferences")
                    .put("preferences", before.getJSONObject("preferences").put("tapRatio", 3)).toString(), null)
            }
        }
        assertEquals(.3, snapshot().getJSONObject("preferences").getDouble("tapRatio"), .00001)
        assertTrue(snapshot().getJSONArray("archives").length() == 0)
    }
}
