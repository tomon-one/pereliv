package ru.pereliv.blik

import android.app.*
import android.Manifest.permission
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.database.ContentObserver
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.*
import android.provider.MediaStore
import android.util.Log
import android.util.LruCache
import android.widget.Toast
import java.io.File
import java.util.concurrent.CountDownLatch
import org.json.JSONArray
import org.json.JSONObject

class Track(val title: String, val artist: String, val path: String?, val embedded: Boolean, val key: Long, val seconds: Int = 0)

class State(val index: Int, val playing: Boolean, val held: Boolean, val position: Long, val duration: Long,
    val repeat: Int, val shuffled: Boolean, val outputLost: Boolean, val skipped: Int,
    val source: Int, val queueRevision: Int, val available: Int, val level:Float, val output: Int)

class ImportResult(val message: String, val order: IntArray)

class Playlist(val name: String, val tracks: IntArray, val cover: String?)

enum class Action {
    PREVIOUS, NEXT, PLAY, PAUSE, SEEK, POLL, PLAY_QUEUED, PLAY_WIDGET, REPEAT_OFF, REPEAT_ALL, REPEAT_ONE,
    SELECT, SHUFFLE, SHUFFLE_UPCOMING, PLAY_NEXT, ADD_TO_END,
    REMOVE, MOVE, PLAY_LIST, USE_LIST, MOVE_IN_LIST, GAIN, DUCK, HOLD, OUTPUT
}

internal fun Exception.reason() = message?.removePrefix("Rust error: ") ?: toString()

internal object Native {
    init {
        System.loadLibrary("pereliv_session")
        setLanguage(Ui.locale.language)
    }
    external fun setLanguage(code:String)
    external fun resetSettings()
    external fun journal(flags: Int): String
    external fun notices(): String
    external fun open(folder: String, dir: String, recovered: String?, backup: String?, docs: String?, audible: Boolean): Int
    external fun close()
    external fun supportsAudio(extension: String): Boolean
    external fun usesFile(path: String): Boolean
    external fun openFile(path: String, displayName: String?): Int
    external fun musicDocuments(tree: MusicTree, paths: String)
    external fun backups(flags: Int = -1): Int
    external fun reminders(setting: Int): Int
    external fun updates(action: String, data: ByteArray = byteArrayOf()): String
    external fun releaseRedirect(url: String): Boolean
    external fun scene(index: Int): ByteArray
    external fun look(patch: String, year: Int, day: Int): String
    external fun sound(): IntArray
    external fun setSound(blendMs: Int, backMs: Int, leveling: Boolean, direct: Boolean)
    external fun layout(): IntArray
    external fun setLayout(key: String, value: Int)
    external fun network(): String
    external fun catalogSearch(artist: String, title: String, shop: Boolean): String
    external fun catalogResults(artist: String, title: String, shop: Boolean, apple: ByteArray, deezer: ByteArray): String
    external fun catalogDetail(album: Long, image: String): String
    external fun albumYear(data: ByteArray): String?
    external fun catalogCover(data: ByteArray): ByteArray
    external fun setNetwork(online: Boolean, apple: Boolean, shops: Boolean, proxy: String)
    external fun nextSeason(missing: Int, year: Int, day: Int): IntArray
    external fun mediaTarget(path: String, stamp: String, stem: String): String
    external fun stamp(path: String): String
    external fun librarySummary(): String
    external fun eraseNow(setting: Int = -1): Boolean
    external fun refresh(change: String?, reread: Boolean): IntArray?
    external fun refreshCovers(allowed: Boolean): IntArray?
    external fun editor(index: Int, fileOnly: Boolean): String
    external fun prepareCover(fd: Int): ByteArray
    external fun nameByTags(artist: String, title: String): String
    external fun renamePlan(): String
    external fun rename(snapshot: String, selected: ByteArray): String
    external fun saveTrack(snapshot: String, title: String, artist: String, album: String, year: String,
        genre: String, stem: String, jpeg: ByteArray?, copy: String?): String
    external fun readError(index: Int): String?
    external fun track(index: Int): Track
    // Вызов из JNI. На Android 8 и при отказе декодера остаётся путь через Rust.
    @Suppress("unused")
    fun scaledJpeg(bytes: ByteArray, side: Int): ByteArray? {
        if (Build.VERSION.SDK_INT < 28) return null
        return try {
            val source = ImageDecoder.createSource(java.nio.ByteBuffer.wrap(bytes))
            val bitmap = ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
                val w = info.size.width
                val h = info.size.height
                val longest = maxOf(w, h)
                if (longest !in 1..8192) throw java.io.IOException()
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                if (longest > side) {
                    fun scaled(n: Int) = maxOf(1, (n * side + longest / 2) / longest)
                    decoder.setTargetSize(scaled(w), scaled(h))
                }
            }
            try {
                val out = java.io.ByteArrayOutputStream()
                if (bitmap.compress(Bitmap.CompressFormat.JPEG, 90, out)) out.toByteArray() else null
            } finally { bitmap.recycle() }
        } catch (_: java.io.IOException) { null }
    }

    external fun thumbnail(path: String, embedded: Boolean, key: Long, cache: String, side: Int, cachedOnly: Boolean): ByteArray?
    external fun command(action: String, value: Long, target: Int, list: Int, results: IntArray? = null): State
    external fun widget(): String
    external fun currentAlbum(index:Int):String
    external fun order(list: Int = -1): IntArray
    external fun listName(index: Int): String?
    external fun importCollection(path: String, origin: String): ImportResult
    external fun exportCollection(playlist: String = ""): ByteArray
    external fun collection(op: String, list: Int, row: Int, text: String, jpeg: ByteArray? = null): IntArray
    external fun listCover(list: Int): String?
    external fun sorting(lists: Boolean): String
}

internal const val collectionName = "Перелив — коллекция.pereliv"
internal val audioPermission = if (Build.VERSION.SDK_INT >= 33) permission.READ_MEDIA_AUDIO
    else permission.READ_EXTERNAL_STORAGE

internal fun Context.granted(name: String) =
    checkSelfPermission(name) == android.content.pm.PackageManager.PERMISSION_GRANTED

internal enum class PhotoAccess { NONE, SELECTED, FULL }

internal fun Context.photoAccess() = when {
    Build.VERSION.SDK_INT < 33 || granted(permission.READ_MEDIA_IMAGES) -> PhotoAccess.FULL
    Build.VERSION.SDK_INT >= 34 && granted(permission.READ_MEDIA_VISUAL_USER_SELECTED) -> PhotoAccess.SELECTED
    else -> PhotoAccess.NONE
}

internal val Context.thumbnailSide get() = (113 * resources.displayMetrics.density).toInt().coerceIn(1, 384)

class Playback : Service() {
    inner class Connection : Binder() {
        val service get() = this@Playback
    }

    // При пересоздании окна прежняя служба ещё может дописывать файлы.
    // Открываем профиль после завершения её очереди, не блокируя UI.
    private companion object {
        var previousSession: CountDownLatch? = null
    }
    private val released = CountDownLatch(1)
    private val thread = object : HandlerThread("Playback") {
        override fun run() {
            try { super.run() } finally {
                Native.close()
                released.countDown()
            }
        }
    }
    private lateinit var worker: Handler
    private val pictures = HandlerThread("Covers", Process.THREAD_PRIORITY_BACKGROUND)
    private lateinit var images: Handler
    private class Thumbnail(val bitmap: Bitmap, val compact: Boolean)
    private val thumbnails = object : LruCache<Long, Thumbnail>(4 * 1024 * 1024) {
        override fun sizeOf(key: Long, value: Thumbnail) = value.bitmap.allocationByteCount
    }
    private val side by lazy { thumbnailSide }
    private val rowSide by lazy { (40 * resources.displayMetrics.density).toInt().coerceIn(1, side) }
    private val cache by lazy { File(cacheDir, "thumbs").path }
    private var currentCover: Bitmap? = null
    private val main = Handler(Looper.getMainLooper())
    private lateinit var media: MediaSession
    @Volatile private var closed = false
    private var started = false
    var tracks = emptyList<Track>()
        private set
    var playlists = emptyList<Playlist>()
        private set
    var currentAlbum = ""
        private set
    var queue = IntArray(0)
        private set
    var state: State? = null
        private set
    var error: String? = null
        private set
    var readErrors = emptyList<String>()
        private set
    interface Listener {
        fun refresh()
        fun displayLook(data: JSONObject)
        fun refreshUpdates()
    }

    internal val listeners = mutableSetOf<Listener>()
    private fun changed() = listeners.forEach { it.refresh() }

    internal val shared by lazy { granted(audioPermission) }
    internal val usesMediaStore get() = shared && Build.VERSION.SDK_INT >= 30
    @Suppress("DEPRECATION")
    private val folder by lazy {
        if (shared) Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MUSIC) else filesDir
    }
    // У 0.1.1 профиль лежит прямо в filesDir. Демо и стенд хранят данные отдельно.
    private val installedPlayer get() = packageName == "ru.pereliv.pereliv"
    private val musicProfile by lazy { if (installedPlayer) filesDir else File(filesDir, "media") }
    private val profile by lazy { if (shared) musicProfile else File(filesDir, "profile") }
    internal val files by lazy { MediaFiles(contentResolver, profile) }
    internal var recovery: JSONObject? = null
        private set

    override fun onBind(intent: Intent) = Connection()
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action ?: return START_NOT_STICKY
        // Виджет может быть первым запуском после перезагрузки. Сначала
        // вывести уведомление, команду поставить после открытия профиля.
        if (!started) {
            startForeground(1, Notification.Builder(this, "playback")
                .setSmallIcon(android.R.drawable.ic_media_play).setContentTitle(ui(R.string.p_opening_library))
                .setContentIntent(media.controller.sessionActivity).build())
        }
        worker.post {
            if (closed) return@post
            if (workerTracks.isEmpty()) report(ui(R.string.p_open_to_check_library))
            else {
                val command = if (action == "TOGGLE") {
                    if (widgetPlaying) Action.PAUSE else Action.PLAY
                } else Action.valueOf(action)
                execute(command, intent.getLongExtra("key", 0), intent.getIntExtra("at", -1))
            }
            main.post {
                if (!closed && !started && stopSelfResult(startId)) stopForeground(STOP_FOREGROUND_REMOVE)
            }
        }
        return START_NOT_STICKY
    }

    override fun onCreate() {
        super.onCreate()
        thread.start()
        worker = Handler(thread.looper)
        previousSession?.let { previous -> worker.post { previous.await() } }
        previousSession = released
        registerReceiver(noisy, IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY), null, worker)
        pictures.start()
        images = Handler(pictures.looper)
        PlayerWidget.live = this
        widgetsChanged()
        media = MediaSession(this, "Луч").apply {
            setCallback(object : MediaSession.Callback() {
                override fun onPlay() = send(Action.PLAY)
                override fun onPause() = send(Action.PAUSE)
                override fun onSkipToPrevious() = send(Action.PREVIOUS)
                override fun onSkipToNext() = send(Action.NEXT)
                override fun onSeekTo(pos: Long) = send(Action.SEEK, pos)
                override fun onStop() = stopPlayer()
            })
            setSessionActivity(PendingIntent.getActivity(this@Playback, 0,
                playerIntent(), PendingIntent.FLAG_IMMUTABLE))
        }
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel("playback", ui(R.string.p_playback), NotificationManager.IMPORTANCE_LOW)
        )
        openLibrary()
    }

    var needsWelcome = false
        private set
    var lostAccess = false
        private set

    fun openLibrary(demo: Boolean = false) {
        needsWelcome = false
        worker.post {
            try {
                if (!shared) {
                    val missing = File(musicProfile, "library.json").isFile || File(musicProfile, "state.json").isFile
                    if (!demo && (missing || !File(profile, "library.json").isFile)) {
                        main.post {
                            if (!closed) {
                                lostAccess = missing
                                needsWelcome = true
                                changed()
                            }
                        }
                        return@post
                    }
                }
                if (!shared && !File(profile, "library.json").isFile) {
                    for (name in assets.list("")!!.filter { it.endsWith(".flac") }) {
                        val file = File(filesDir, name)
                        if (file.isFile) continue
                        val temp = File(filesDir, "$name.part")
                        assets.open(name).use { input -> temp.outputStream().use { input.copyTo(it) } }
                        check(temp.renameTo(file)) { ui(R.string.p_couldnt_save, name) }
                    }
                }
                if (usesMediaStore && files.pending) scanDocuments()
                if (shared && files.pending) {
                    val plan = try { files.recovery() } catch (e: Exception) {
                        report(ui(R.string.p_save_interrupted_reason, e.reason()))
                        reload(null)
                        return@post
                    }
                    if (plan.has("edit")) {
                        main.post { recovery = plan; changed() }
                        return@post
                    }
                    reload(files.apply(plan, true))
                } else rescan.run()
            } catch (e: Exception) {
                fail(e)
            }
        }
    }

    internal fun openAudio(uri: android.net.Uri) {
        if (!shared) return report(ui(R.string.p_open_music_to_play_tracks))
        images.post {
            try {
                val (file, displayName) = audioFile(uri)
                val temporary = file.parentFile == cacheDir
                fun discardCopy() {
                    if (temporary && !file.delete()) Log.w("Блик", "Не удалось удалить временный трек")
                }
                val posted = worker.post play@{
                    if (closed) return@play discardCopy()
                    try {
                        if (focus == null && !requestFocus()) {
                            discardCopy()
                            report(ui(R.string.p_audio_in_use))
                            return@play
                        }
                        val count = Native.openFile(file.path, displayName)
                        if (count != workerTracks.size) {
                            workerTracks = List(count) { workerTracks.getOrNull(it) ?: Native.track(it) }
                            publishLibrary = true
                        }
                        execute(Action.POLL, 0)
                    } catch (e: Exception) {
                        // Ошибка сохранения возможна уже после добавления в очередь.
                        if (temporary && !Native.usesFile(file.path)) discardCopy()
                        if (!widgetPlaying) releaseFocus()
                        report(e.reason())
                    }
                }
                if (!posted) discardCopy()
            } catch (e: Exception) { report(ui(R.string.p_couldnt_open_the_track, e.reason())) }
        }
    }

    @Suppress("DEPRECATION")
    private fun audioFile(uri: android.net.Uri): Pair<File, String?> {
        if (usesMediaStore) MusicTree.original(uri)?.let { return it to null }
        val direct = when (uri.scheme) {
            "file" -> uri.path
            "content" -> if (uri.authority == MediaStore.AUTHORITY) {
                contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.DATA), null, null, null)?.use {
                    if (it.moveToFirst()) it.getString(0) else null
                }
            } else null
            else -> error(ui(R.string.p_select_a_local_audio_file))
        }
        if (direct != null) {
            val file = File(direct).canonicalFile
            if (file.toPath().startsWith(Environment.getExternalStorageDirectory().canonicalFile.toPath())
                && file.isFile && file.canRead()
                && (uri.scheme == "file" || Native.supportsAudio(file.extension))) return file to null
        }
        check(uri.scheme == "content") { ui(R.string.p_file_unavailable) }
        // У стороннего поставщика нет общего пути. Сохраняем отдельную копию для очереди.
        val column = android.provider.OpenableColumns.DISPLAY_NAME
        val name = contentResolver.query(uri, arrayOf(column), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        }
        val extension = name?.let { File(it).extension }.orEmpty().ifEmpty {
            android.webkit.MimeTypeMap.getSingleton().getExtensionFromMimeType(contentResolver.getType(uri)).orEmpty()
        }
        val input = contentResolver.openInputStream(uri) ?: error(ui(R.string.p_file_unavailable))
        return input.buffered().use { stream ->
            // Поставщик может отдать файл без расширения и с типом application/octet-stream.
            val suffix = if (Native.supportsAudio(extension)) extension else {
                stream.mark(4)
                val header = CharArray(4) { stream.read().toChar() }.concatToString()
                stream.reset()
                val detected = when (header) {
                    "ZVLG" -> "zvell"
                    "wvpk" -> "wv"
                    "MAC " -> "ape"
                    "0&\u00b2u" -> "wma"
                    else -> error(ui(R.string.p_unknown_audio_format))
                }
                check(Native.supportsAudio(detected)) { ui(R.string.p_unknown_audio_format) }
                detected
            }
            val copy = File.createTempFile("opened-", ".$suffix", cacheDir)
            try {
                copy.outputStream().use { stream.copyTo(it) }
                copy to name?.let { File(it).nameWithoutExtension }
            } catch (e: Exception) {
                copy.delete()
                throw e
            }
        }
    }

    private var widgets: WidgetPanel? = null
    private var widgetIndex = -1
    private var widgetPlaying = false

    internal fun widgetsChanged(ids: IntArray? = null, deleted: Boolean = false) {
        worker.post {
            if (closed) return@post
            val panel = widgets
            if (ids != null && panel != null) {
                images.post {
                    panel.resize(ids, deleted, ::thumbnail)
                    if (!panel.installed) widgetsChanged()
                }
            } else {
                widgets = WidgetPanel(this).takeIf { it.installed }
                if (opened) updateWidgets(true)
            }
        }
    }

    private fun updateWidgets(changed: Boolean) {
        val panel = widgets ?: return
        if (changed) try {
            panel.rows = if (workerTracks.isEmpty()) "[]" else Native.widget()
        } catch (e: Exception) {
            Log.w("Блик", "Очередь виджета недоступна", e)
            return
        }
        // При запуске кнопкой сначала приходит восстановленная пауза, затем сама команда.
        worker.removeCallbacks(publishWidgets)
        worker.post(publishWidgets)
    }

    private val publishWidgets = Runnable {
        val panel = widgets ?: return@Runnable
        val rows = panel.rows
        val playing = widgetPlaying
        cancelCover(PlayerWidget)
        images.postAtTime({
            if (!closed) panel.show(rows, playing, load = ::thumbnail)
        }, PlayerWidget, SystemClock.uptimeMillis())
    }

    private var audioChanges: ContentObserver? = null

    private fun scheduleRescan() {
        if (closed) return
        worker.removeCallbacks(rescan)
        if (saving) deferred = true else worker.postDelayed(rescan, 300)
    }

    private val watchers = mutableMapOf<File, FileObserver>()
    private var opened = false
    private var workerTracks = emptyList<Track>()
    private var publishLibrary = true
    private var publishLists = false
    private var changedList = -1
    private var lastListSort = "own"
    var librarySort = "artist"
        private set
    var listSort = "own"
        private set
    private var foldersChanged = false

    @Suppress("DEPRECATION")
    private fun watchFolders() {
        val folders = folder.walkTopDown().onEnter { it != profile && !java.nio.file.Files.isSymbolicLink(it.toPath()) }
            .filter { it.isDirectory }.toSet()
        for (dir in watchers.keys - folders) watchers.remove(dir)?.stopWatching()
        val mask = FileObserver.CLOSE_WRITE or FileObserver.MOVED_TO or FileObserver.MOVED_FROM or
            FileObserver.CREATE or FileObserver.DELETE or FileObserver.DELETE_SELF or FileObserver.MOVE_SELF
        for (dir in folders - watchers.keys) {
            val observer = object : FileObserver(dir.path, mask) {
                override fun onEvent(event: Int, path: String?) {
                    worker.post {
                        val file = path?.let { File(dir, it) }
                        if (file == profile) return@post
                        if (file == null || file in watchers || file.isDirectory) {
                            foldersChanged = true
                            watchers.remove(file ?: dir)?.stopWatching()
                        }
                        scheduleRescan()
                    }
                }
            }
            watchers[dir] = observer
            observer.startWatching()
        }
        foldersChanged = false
    }

    private var saving = false
    private var deferred = false
    private val rescan = Runnable { if (saving || shared && files.pending) deferred = true else reload(null) }

    private var photos = PhotoAccess.NONE

    internal fun checkPhotos() {
        if (!shared || Build.VERSION.SDK_INT < 33) return
        worker.post {
            if (!opened || closed) return@post
            val access = photoAccess()
            // Состав выбранных фото может измениться без смены самого разрешения.
            if (access == photos && access != PhotoAccess.SELECTED) return@post
            try {
                val changed = Native.refreshCovers(access != PhotoAccess.NONE)
                photos = access
                if (changed == null) return@post
                val items = workerTracks.toMutableList()
                for (i in changed) items[i] = Native.track(i)
                workerTracks = items
                updateWidgets(true)
                main.post publish@{
                    if (closed) return@publish
                    val now = state
                    val previous = now?.let { tracks[it.index] }
                    tracks = items
                    if (now != null && previous !== items[now.index]) {
                        updateCover(items[now.index], now)
                        if (started) notification(items[now.index], now.playing)
                    }
                    changed()
                }
            } catch (e: Exception) { report(ui(R.string.p_couldnt_update_covers, e.reason())) }
        }
    }

    internal fun postponeRecovery() {
        worker.post { if (workerTracks.isEmpty()) reload(null) }
    }

    var eraseNow = false
        private set

    fun setPermanent(on: Boolean) {
        worker.post {
            try {
                val saved = Native.eraseNow(if (on) 1 else 0)
                main.post { eraseNow = saved }
            } catch (e: Exception) { report(ui(R.string.p_couldnt_save_deletion_settings, e.reason())) }
        }
    }

    fun librarySummary(show: (String) -> Unit) {
        worker.post {
            try {
                val summary = Native.librarySummary()
                main.post { if (!closed) show(summary) }
            } catch (e: Exception) { report(e.reason()) }
        }
    }

    fun refreshLibrary(reread: Boolean) {
        worker.post {
            if (closed) return@post
            if (saving || shared && files.pending) {
                report(ui(R.string.p_finish_editing_files_first))
                return@post
            }
            worker.removeCallbacks(rescan)
            reload(null, reread, manual = true)
        }
    }

    private fun scanDocuments() {
        try { MusicTree.scan(applicationContext.contentResolver) }
        catch (e: Exception) { report(ui(R.string.p_music_error, e.reason())) }
    }

    private fun reload(change: String?, reread: Boolean = false, manual: Boolean = false) {
        try {
            // При ограниченном доступе файл виден только после индексации, уже после CLOSE_WRITE.
            if (shared && audioChanges == null) try {
                val observer = object : ContentObserver(worker) {
                    override fun onChange(selfChange: Boolean) = scheduleRescan()
                }
                contentResolver.registerContentObserver(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, true, observer)
                audioChanges = observer
            } catch (e: SecurityException) { report(ui(R.string.p_cant_access_media_library_changes, e.reason())) }
            if (usesMediaStore) scanDocuments()
            if (foldersChanged || watchers.isEmpty()) watchFolders()
            val items = if (!opened) {
                if (shared) photos = photoAccess()
                val count = Native.open(folder.path, profile.path, change,
                    if (shared) androidCopy.path else null, if (shared) documents.path else null,
                    audible = shared && installedPlayer)
                val access = JSONObject(Native.network())
                setAccess(access.getBoolean("online"), access.getBoolean("apple"), access.getBoolean("shops"))
                val display = Display(Native.layout())
                val permanent = Native.eraseNow()
                main.post { displayOptions = display; eraseNow = permanent }
                opened = true
                loadLook()
                updateReminders()
                if (shared) try { watchCollection() }
                catch (e: Exception) { report(ui(R.string.p_backup_unavailable, e.reason())) }
                List(count) { Native.track(it) }
            } else {
                Native.refresh(change, reread)?.let { reuse ->
                    List(reuse.size) { i -> workerTracks.getOrNull(reuse[i]) ?: Native.track(i) }
                }
            }
            if (items != null) workerTracks = items
            publishErrors()
            if (manual) report(if (reread) ui(R.string.p_tags_reloaded) else ui(R.string.p_library_refreshed))
            if (shared && change != null && files.pending) {
                files.finish()
                main.post { recovery = null }
            }
            if (items == null) return
            publishLibrary = true
            execute(Action.POLL, 0)
        } catch (e: Exception) {
            fail(e)
        }
    }

    fun album(index: Int, track: Track, ready: (String) -> Unit) {
        worker.post {
            if (closed || workerTracks.getOrNull(index)!==track) return@post
            try {
                val value=Native.currentAlbum(index)
                main.post { if (!closed && tracks.getOrNull(index)===track) ready(value) }
            } catch (e: Exception) { report(e.reason()) }
        }
    }

    fun edit(track: Track, fileOnly: Boolean = false, ready: (String) -> Unit) {
        worker.post {
            try {
                val snapshot = Native.editor(workerTracks.indexOf(track), fileOnly)
                main.post { if (!closed) ready(snapshot) }
            } catch (e: Exception) {
                fail(e)
            }
        }
    }

    fun renamePlan(ready: (String, List<Pair<String,String>>, ByteArray) -> Unit) {
        worker.post {
            try {
                val snapshot = Native.renamePlan()
                val prefix = folder.path + "/"
                val rows = JSONArray(snapshot)
                val selected = ByteArray(rows.length())
                val captions = List(rows.length()) { i ->
                    val row = rows.getJSONObject(i)
                    val from = row.getString("from").removePrefix(prefix)
                    if (row.isNull("blocked")) {
                        selected[i] = 1
                        "${row.getString("stem")}.${from.substringAfterLast('.')}" to from
                    } else {
                        selected[i] = -1
                        from to row.getString("blocked")
                    }
                }
                main.post { if (!closed) ready(snapshot, captions, selected) }
            } catch (e: Exception) {
                fail(e)
            }
        }
    }

    internal fun request(rows: List<JSONObject>, operation: MediaAction, ready: (PendingIntent?, String?) -> Unit) {
        images.post {
            try {
                val ask = files.request(rows, operation)
                main.post { if (!closed) ready(ask, null) }
            } catch (e: Exception) {
                main.post { if (!closed) ready(null, e.reason()) }
            }
        }
    }

    fun saveFiles(write: () -> String, recovering: Boolean = false, done: (Int, String?) -> Unit) {
        worker.post {
            if (!recovering && shared && files.pending) {
                main.post { done(0, ui(R.string.p_finish_the_interrupted_save_first)) }
                return@post
            }
            if (saving) {
                main.post { done(0, ui(R.string.p_wait_for_files)) }
                return@post
            }
            saving = true
            images.post {
                var count = 0
                var problem: String? = null
                val change = try {
                    val raw = write()
                    val result = JSONObject(raw)
                    count = result.getJSONObject("moved").length()
                    val errors = result.getJSONArray("errors")
                    if (errors.length() > 0) {
                        problem = (0 until errors.length()).joinToString("\n") {
                            errors.getString(it).removePrefix(folder.path + "/")
                        }
                    }
                    raw.takeIf { !result.isNull("removed") || count > 0 || !result.isNull("edit") || shared && files.pending }
                } catch (e: Exception) {
                    problem = e.reason()
                    null
                }
                val interrupted = change == null && shared && files.pending
                worker.post {
                    saving = false
                    if (interrupted) {
                        try {
                            val plan = files.recovery()
                            if (recovering) plan.put("recoveryError", problem)
                            main.post { recovery = plan; changed() }
                        } catch (e: Exception) { fail(e) }
                    }
                    // Объединяем события FileObserver со всеми успешными изменениями.
                    if (change != null || deferred && !interrupted) {
                        deferred = false
                        worker.removeCallbacks(rescan)
                        reload(change)
                    }
                    main.post { if (!closed) done(count, problem) }
                }
            }
        }
    }

    // При смене языка окно пересоздаётся, а служба с готовыми строками может остаться.
    private var errorLanguage = Ui.locale.language
    internal fun refreshErrorLanguage() {
        val language = Ui.locale.language
        if (errorLanguage == language) return
        errorLanguage = language
        readErrors = emptyList()
        worker.post { if (opened && !closed) publishErrors() }
    }

    private fun publishErrors() {
        val language = Ui.locale.language
        val prefix = folder.path + "/"
        val errors = buildList<String> {
            while (true) {
                val message = Native.readError(size) ?: break
                add(message.removePrefix(prefix))
            }
        }
        main.post {
            if (!closed && language == errorLanguage && readErrors != errors) {
                readErrors = errors
                changed()
            }
        }
    }

    private fun readLists() = buildList {
        while (true) {
            val name = Native.listName(size) ?: break
            add(Playlist(name, Native.order(size), Native.listCover(size)))
        }
    }

    private val poll = Runnable { execute(Action.POLL, 0) }

    // Таймер принадлежит сеансу. Пересоздание окна или смена трека его не сбрасывает.
    var sleepMinutes = 0
        private set
    private var sleepAt = 0L
    private val pauseForSleep = Runnable {
        if (!closed && sleepAt != 0L) {
            scheduleSleep(0)
            send(Action.PAUSE)
            changed()
        }
    }

    fun scheduleSleep(minutes: Int) {
        main.removeCallbacks(pauseForSleep)
        sleepMinutes = minutes
        val delay = minutes * 60_000L
        sleepAt = if (minutes > 0) SystemClock.elapsedRealtime() + delay else 0L
        if (minutes > 0) main.postDelayed(pauseForSleep, delay)
    }

    private val androidCopy by lazy { File(filesDir, "backup/$collectionName") }
    @Suppress("DEPRECATION")
    private val documentsDir by lazy {
        val name = if (installedPlayer) "Перелив" else "Перелив · Блик"
        File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOCUMENTS), name)
    }
    private val spare by lazy { File(documentsDir, "Перелив — коллекция (эта установка).pereliv") }
    private val documents by lazy {
        val main = File(documentsDir, collectionName)
        if (spare.lastModified() > main.lastModified()) spare else main
    }
    private var collectionObserver: FileObserver? = null
    private var backupFlags = 0
    private val backup = Runnable { writeCopies() }
    private var pendingCopy = false

    @Suppress("DEPRECATION")
    private fun watchCollection() {
        val names = setOf("lists.json", "collection.dat", "look.json")
        applyCopies(Native.backups())
        collectionObserver = object : FileObserver(profile.path, FileObserver.MOVED_TO or FileObserver.CLOSE_WRITE) {
            override fun onEvent(event: Int, path: String?) {
                if (path in names) worker.post {
                    worker.removeCallbacks(backup)
                    pendingCopy = backupFlags != 0
                    if (pendingCopy) worker.postDelayed(backup, 2000)
                }
            }
        }.also { it.startWatching() }
        // После принудительной остановки таймер мог не успеть записать изменения.
        val changed = names.maxOf { File(profile, it).lastModified() }
        if (changed > 0 && (backupFlags and 1 != 0 && changed > documents.lastModified() ||
                backupFlags and 2 != 0 && changed > androidCopy.lastModified())) writeCopies()
    }

    @Volatile private var missingSeasons = -1
    val reminders get() = missingSeasons >= 0

    class Display(data: IntArray) {
        var row = data[0]
        var columns = data[1]
        var clock = data[2]
        var listening = data[3] != 0
    }

    var displayOptions: Display? = null
        private set

    fun saveLayout(key: String, value: Int) {
        worker.post {
            if (opened && !closed) try { Native.setLayout(key, value) }
            catch (e: Exception) { report(ui(R.string.p_couldnt_save_the_library_view, e.reason())) }
        }
    }

    var look: JSONObject? = null
        private set
    private var lookDay: java.time.LocalDate? = null

    private fun loadLook(patch: String = "{}") {
        try {
            val today = java.time.LocalDate.now()
            val next = JSONObject(Native.look(patch, today.year, today.dayOfYear))
            lookDay = today
            main.post {
                look = next
                listeners.forEach { it.displayLook(next) }
            }
        } catch (e: Exception) {
            report(ui(R.string.p_appearance_error, e.reason()))
            main.post { look?.let { data -> listeners.forEach { it.displayLook(data) } } }
        }
    }

    fun changeLook(patch: JSONObject) {
        worker.post { if (opened && !closed) loadLook(patch.toString()) }
    }

    fun checkReminders() {
        worker.post {
            if (opened && !closed && lookDay != java.time.LocalDate.now()) {
                loadLook()
                updateReminders()
            } else if (!closed && missingSeasons > 0) updateReminders(null)
        }
    }

    fun setReminders(enable: Boolean) {
        worker.post { updateReminders(if (enable) 1 else 0) }
    }

    private fun updateReminders(setting: Int? = -1) {
        try {
            if (setting != null) missingSeasons = Native.reminders(setting)
            SeasonNote.schedule(this, missingSeasons)
        } catch (e: Exception) { report(ui(R.string.p_couldnt_update_reminders, e.reason())) }
    }

    var showShops = false
        private set

    var catalogs: String? = null
        private set

    var updates: JSONObject? = null
        private set
    private var request: HttpsRequests? = null
    private var updateAccess = false
    private val automatic = Runnable { checkUpdates() }
    private val timeout = Runnable {
        cancelCheck()
        updateState("failed")
    }

    @Suppress("DEPRECATION")
    private val playInstall by lazy {
        try {
            val installer = if (Build.VERSION.SDK_INT >= 30)
                packageManager.getInstallSourceInfo(packageName).installingPackageName
            else packageManager.getInstallerPackageName(packageName)
            installer == "com.android.vending"
        } catch (e: Exception) {
            report(ui(R.string.p_unknown_installation_source_update_checks_disabled))
            true
        }
    }

    private fun cancelCheck() {
        worker.removeCallbacks(automatic)
        worker.removeCallbacks(timeout)
        request?.let { it.canceled = true; it.disconnect() }
        request = null
    }

    fun updateAction(action: String) {
        worker.post {
            if (action == "check") checkUpdates() else updateState(action)
        }
    }

    private fun publishUpdates(next: JSONObject?) {
        main.post {
            if (closed) return@post
            updates = next
            listeners.forEach { it.refreshUpdates() }
        }
    }

    private fun updateState(action: String, data: ByteArray = byteArrayOf()) {
        if (!updateAccess || closed) return
        try {
            val next = JSONObject(Native.updates(action, data))
            worker.removeCallbacks(automatic)
            if (next.getBoolean("auto") && request == null)
                worker.postDelayed(automatic, next.getLong("delay") * 1000)
            publishUpdates(next.put("busy", request != null))
        } catch (e: Exception) {
            report(e.reason())
            publishUpdates(null)
        }
    }

    private fun checkUpdates() {
        if (closed || !updateAccess || request != null) return
        val query = try { JSONObject(Native.updates("request")) } catch (e: Exception) {
            report(e.reason())
            updateState("failed")
            return
        }
        val http = HttpsRequests()
        request = http
        updateState("state")
        worker.postDelayed(timeout, 30000)
        java.util.concurrent.ForkJoinPool.commonPool().execute {
            var action = "ok"
            val raw = try { http.read(query, 1 shl 20, 4) }
            catch (_: MissingRelease) { action = "missing"; byteArrayOf() }
            catch (_: Exception) { action = "failed"; byteArrayOf() }
            worker.post {
                if (request !== http || closed) return@post
                worker.removeCallbacks(timeout)
                request = null
                updateState(action, raw)
            }
        }
    }

    private fun setAccess(online: Boolean, apple: Boolean, shops: Boolean) {
        cancelCheck()
        updateAccess = online && !playInstall
        if (updateAccess) updateState("state") else publishUpdates(null)
        main.post {
            showShops = online && shops
            catalogs = when {
                !online -> null
                apple -> ui(R.string.p_apple_music_and_deezer)
                else -> "Deezer"
            }
        }
    }

    internal fun catalog(action: () -> String, ready: (Result<String>) -> Unit) {
        worker.post {
            val result = try { Result.success(action()) } catch (e: Exception) { Result.failure(e) }
            main.post { if (!closed) ready(result) }
        }
    }

    fun soundSettings(show: (IntArray) -> Unit) {
        worker.post {
            try {
                val data = Native.sound()
                main.post { if (!closed) show(data) }
            } catch (e: Exception) { report(e.reason()) }
        }
    }

    fun setSound(blendMs: Int, backMs: Int, leveling: Boolean, direct: Boolean) {
        worker.post {
            try { Native.setSound(blendMs, backMs, leveling, direct) }
            catch (e: Exception) { report(ui(R.string.p_couldnt_save_audio_settings, e.reason())) }
        }
    }

    fun networkSettings(show: (JSONObject) -> Unit) {
        worker.post {
            try {
                val data = JSONObject(Native.network())
                main.post { if (!closed) show(data) }
            } catch (e: Exception) { report(e.reason()) }
        }
    }

    fun setNetwork(online: Boolean, apple: Boolean, shops: Boolean, proxy: String, done: (String?) -> Unit) {
        worker.post {
            val error = try {
                Native.setNetwork(online, apple, shops, proxy)
                setAccess(online, apple, shops)
                null
            } catch (e: Exception) { e.reason() }
            main.post { if (!closed) done(error) }
        }
    }

    fun copySettings(show: (Int) -> Unit) {
        worker.post { val flags = backupFlags; main.post { if (!closed) show(flags) } }
    }

    private fun applyCopies(flags: Int) {
        backupFlags = flags
        if (flags and 2 == 0) images.post {
            if (androidCopy.exists() && !androidCopy.delete()) report(ui(R.string.p_couldnt_remove_the_android_backup))
        }
    }

    fun setCopies(flags: Int) {
        worker.post {
            try {
                if (backupFlags == flags) return@post
                applyCopies(Native.backups(flags))
                // Запись look.json вызовет тот же обработчик, что и изменение списков.
            } catch (e: Exception) { report(e.reason()) }
        }
    }

    private fun writeCopies() {
        pendingCopy = false
        val flags = backupFlags
        if (flags == 0) return
        try {
            val bytes = Native.exportCollection()
            images.post {
                fun store(file: File) {
                    val parent = checkNotNull(file.parentFile)
                    if (!parent.isDirectory && !parent.mkdirs()) error(ui(R.string.p_cant_access_folder, parent))
                    val temp = File.createTempFile("collection-", ".tmp", if (file == androidCopy) filesDir else parent)
                    try {
                        temp.outputStream().use { out -> out.write(bytes); out.fd.sync() }
                        android.system.Os.rename(temp.path, file.path)
                    } finally { temp.delete() }
                }
                if (flags and 2 != 0) try { store(androidCopy) }
                catch (e: Exception) { report(ui(R.string.p_couldnt_save_the_android_backup, e.reason())) }
                if (flags and 1 != 0) try {
                    // Android может не разрешить замену файла прежней установки.
                    try { store(documents) } catch (e: android.system.ErrnoException) {
                        if (documents == spare) throw e
                        store(spare)
                    }
                } catch (e: Exception) { report(ui(R.string.p_couldnt_save_the_backup_to_documents, e.reason())) }
            }
        } catch (e: Exception) { report(e.reason()) }
    }

    private fun report(message: String) {
        main.post { Toast.makeText(this, message, Toast.LENGTH_LONG).show() }
    }

    fun resetSettings(languageChanged: () -> Unit) {
        worker.post {
            if (!opened || closed) return@post
            try {
                Native.resetSettings()
                val previous = Ui.locale.language
                Ui.select(this,0)
                Ui.start(application)
                if (Ui.locale.language != previous) main.post { languageChanged() }
                val display = Display(Native.layout())
                main.post { displayOptions = display; eraseNow = false; changed() }
                setAccess(true, true, false)
                if (shared) applyCopies(Native.backups())
                loadLook()
                updateReminders()
                report(ui(R.string.p_settings_reset))
            } catch (e: Exception) { report(ui(R.string.p_some_settings_couldnt_be_reset, e.reason())) }
        }
    }

    fun clearData(mask: Int) {
        fun done() {
            if (mask and 1 == 0) return report(ui(R.string.p_data_cleared))
            images.post {
                try {
                    val folder = File(cache)
                    if (folder.exists()) {
                        check(!android.system.OsConstants.S_ISLNK(android.system.Os.lstat(cache).st_mode))
                        val files = folder.listFiles() ?: error(ui(R.string.p_cache_unavailable))
                        for (file in files) if (file.name.endsWith(".thumb") && !file.delete())
                            error(ui(R.string.p_couldnt_remove_the_thumbnail))
                    }
                    thumbnails.evictAll()
                    report(ui(R.string.p_data_cleared))
                } catch (e: Exception) { report(ui(R.string.p_some_cache_files_couldnt_be_cleared, e.reason())) }
            }
        }
        if (mask == 1) done() else collection("clear", mask, done = ::done)
    }

    fun journal(flags: Int = -1, ready: (JSONObject) -> Unit = {}) {
        worker.post {
            try {
                val data = JSONObject(Native.journal(flags))
                main.post { if (!closed) ready(data) }
            } catch (e: Exception) { report(e.reason()) }
        }
    }

    fun shareJournal(uri: android.net.Uri, ready: () -> Unit) {
        journal { data ->
            images.post {
                try {
                    val out = contentResolver.openOutputStream(uri, "wt") ?: error(ui(R.string.p_file_unavailable))
                    out.use { File(data.getString("path")).inputStream().use { input -> input.copyTo(it) } }
                    main.post { if (!closed) ready() }
                } catch (e: Exception) { report(e.reason()) }
            }
        }
    }

    fun transfer(uri: android.net.Uri, importing: Boolean, playlist: String?) {
        // Провайдер документов может быть сетевым. Поток команд работает только с локальными данными.
        if (importing) {
            images.post {
                try {
                    val file = File.createTempFile("collection-", ".tmp", cacheDir)
                    try {
                        val origin = if (playlist == null) "" else {
                            val column = android.provider.OpenableColumns.DISPLAY_NAME
                            contentResolver.query(uri, arrayOf(column), null, null, null)?.use {
                                if (it.moveToFirst()) it.getString(0)?.let { name -> File(name).name } else null
                            }?.takeIf { it.isNotBlank() } ?: "Playlist.m3u8"
                        }
                        readCollection(uri, file)
                        check(worker.post { importFile(file, origin, ::report) }) { ui(R.string.p_service_stopped) }
                    } catch (e: Exception) {
                        file.delete()
                        throw e
                    }
                } catch (e: Exception) { report(e.reason()) }
            }
            return
        }
        worker.post {
            try {
                val bytes = Native.exportCollection(playlist.orEmpty())
                images.post {
                    try {
                        val out = contentResolver.openOutputStream(uri, "wt") ?: error(ui(R.string.p_file_unavailable))
                        out.use { it.write(bytes) }
                        report(if (playlist == null) ui(R.string.p_collection_saved) else ui(R.string.p_playlist_saved))
                    } catch (e: Exception) { report(e.reason()) }
                }
            } catch (e: Exception) { report(e.reason()) }
        }
    }

    private fun readCollection(uri: android.net.Uri, file: File) {
        val stream = contentResolver.openInputStream(uri) ?: error(ui(R.string.p_file_unavailable))
        stream.use { input ->
            file.outputStream().use { out ->
                val buffer = ByteArray(32768)
                var total = 0
                while (true) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    total += n
                    check(total <= 64 * 1024 * 1024) { ui(R.string.p_file_exceeds_64_mib) }
                    out.write(buffer, 0, n)
                }
            }
        }
    }

    private fun importFile(file: File, origin: String, report: (String) -> Unit) {
        try {
            val result = Native.importCollection(file.path, origin)
            if (origin.isNotEmpty()) publishLists = true
            if (result.order.isNotEmpty()) {
                workerTracks = List(workerTracks.size) { i -> workerTracks[result.order.getOrNull(i) ?: i] }
            }
            if (origin.isEmpty()) publishLibrary = true
            execute(Action.POLL, 0)
            report(result.message)
        } catch (e: Exception) {
            report(e.reason())
        } finally {
            file.delete()
            // Даже при ошибке списков темы могли сохраниться.
            if (origin.isEmpty()) {
                loadLook()
                updateReminders()
            }
        }
    }

    fun search(query: String, ready: (IntArray) -> Unit) {
        val displayed = tracks
        worker.post {
            if (displayed !== workerTracks || closed) return@post
            try {
                val matches = Native.collection("search", -1, -1, query)
                main.post { if (!closed && tracks === displayed) ready(matches) }
            } catch (e: Exception) { fail(e) }
        }
    }

    fun collection(op: String, list: Int = -1, row: Int = -1, text: String = "", jpeg: ByteArray? = null,
                   done: () -> Unit = {}) {
        if (closed || tracks.isEmpty() && op != "clear") return
        val displayed = tracks
        worker.post {
            if (closed || displayed !== workerTracks && op != "clear") return@post
            try {
                val ids = Native.collection(op, list, row, text, jpeg)
                if (ids.isNotEmpty()) {
                    workerTracks = List(workerTracks.size) { i -> workerTracks[ids.getOrNull(i) ?: i] }
                    publishLibrary = true
                }
                if (changedList >= 0) publishLists = true
                when (op) {
                    "add", "remove", "cover", "rename" -> changedList = list
                    else -> publishLists = true
                }
                execute(Action.POLL, 0, keepListOrder = op == "cover" || op == "rename")
                main.post { if (!closed) done() }
            } catch (e: Exception) { report(e.reason()) }
        }
    }

    fun stopPlayer() {
        scheduleSleep(0)
        send(Action.PAUSE)
        media.isActive=false
        stopForeground(STOP_FOREGROUND_REMOVE)
        started=false
        stopSelf()
    }

    fun send(action: Action, value: Long = 0, target: Int = 0, list: Int = -1, results: IntArray? = null) {
        if (tracks.isEmpty() || closed) return
        val displayed = tracks
        worker.post {
            // Номера из старой сетки после сортировки относятся к другим файлам.
            if (displayed !== workerTracks && action in indexedActions) return@post
            execute(action, value, target, list, results)
        }
    }

    private val indexedActions = setOf(Action.SELECT, Action.PLAY_QUEUED, Action.PLAY_LIST,
        Action.PLAY_NEXT, Action.ADD_TO_END, Action.REMOVE, Action.MOVE, Action.MOVE_IN_LIST)
    private var queueRevision = -1

    // События фокуса и гарнитуры идут в ту же очередь, что и кнопки плеера.
    private val audio by lazy { getSystemService(AudioManager::class.java) }
    private var focus: AudioFocusRequest? = null
    private val outputs = object : AudioDeviceCallback() {
        override fun onAudioDevicesRemoved(removed: Array<out AudioDeviceInfo>) {
            val current = state ?: return
            if (closed || current.output == 0 || removed.none { it.id == current.output }) return
            if (current.playing) send(Action.PAUSE)
            send(Action.OUTPUT, 0)
            report(ui(R.string.output_unavailable))
        }
    }

    private val noisy = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (focus != null && !closed) execute(Action.PAUSE, 0)
        }
    }

    private fun requestFocus(): Boolean {
        lateinit var request: AudioFocusRequest
        request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
            // Приглушением управляет микшер. Android должен сообщить и о возврате.
            .setWillPauseWhenDucked(true)
            .setOnAudioFocusChangeListener({ change ->
                if (!closed && focus === request) when (change) {
                    AudioManager.AUDIOFOCUS_GAIN -> execute(Action.GAIN, 0)
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> execute(Action.DUCK, 0)
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> execute(Action.HOLD, 0)
                    AudioManager.AUDIOFOCUS_LOSS -> execute(Action.PAUSE, 0)
                }
            }, worker).build()
        if (audio.requestAudioFocus(request) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
            audio.abandonAudioFocusRequest(request)
            return false
        }
        focus = request
        return true
    }

    private fun releaseFocus() {
        val request = focus ?: return
        focus = null
        audio.abandonAudioFocusRequest(request)
    }

    private fun execute(action: Action, value: Long, target: Int = 0, list: Int = -1, results: IntArray? = null,
                        keepListOrder: Boolean = false) {
        try {
            if (focus == null) when (action) {
                Action.PLAY, Action.SELECT, Action.PLAY_LIST, Action.PLAY_QUEUED,
                Action.PLAY_WIDGET, Action.PREVIOUS, Action.NEXT -> if (!requestFocus()) {
                    report(ui(R.string.p_audio_in_use))
                    return
                }
                else -> Unit
            }
            worker.removeCallbacks(poll)
            val result = Native.command(action.name, value, target, list, results)
            if (!result.playing) releaseFocus()
            val order = if (publishLibrary || result.queueRevision != queueRevision) Native.order() else null
            val items = if (publishLibrary) workerTracks else null
            val updateLists = publishLibrary || publishLists || (action == Action.MOVE_IN_LIST && Native.sorting(true) != lastListSort)
            val lists = if (updateLists) readLists() else null
            val changedId = if (action == Action.MOVE_IN_LIST) list else changedList
            val name = if (!updateLists && changedId >= 0) Native.listName(changedId)!! else null
            val cover = if (name != null) Native.listCover(changedId) else null
            val listOrder = if (name != null && !keepListOrder) Native.order(changedId) else null
            val by = if (updateLists) Native.sorting(false) else null
            val byList = if (updateLists) Native.sorting(true).also { lastListSort = it } else null
            publishLists = false
            changedList = -1
            // Не дублируем в Kotlin альбом каждого трека и не создаём строку при каждом опросе.
            val album=if (publishLibrary || widgetIndex!=result.index) Native.currentAlbum(result.index) else null
            val changed = order != null || widgetIndex != result.index
            val toggle = widgetPlaying != result.playing
            widgetIndex = result.index
            widgetPlaying = result.playing
            if (changed || toggle) updateWidgets(changed)
            queueRevision = result.queueRevision
            publishLibrary = false
            main.post {
                if (!closed) {
                    // Отложенный вызов Handler не считает глубокий сон устройства.
                    if (sleepAt != 0L && SystemClock.elapsedRealtime() >= sleepAt) pauseForSleep.run()
                    val previous = state?.let { tracks[it.index] }
                    if (items != null) tracks = items
                    if (lists != null) {
                        playlists = lists
                        librarySort = by!!
                        listSort = byList!!
                    } else if (name != null) {
                        playlists = playlists.toMutableList().apply {
                            this[changedId] = Playlist(name, listOrder ?: this[changedId].tracks, cover)
                        }
                    }
                    if (album!=null) currentAlbum=album
                    if (order != null) queue = order
                    if (tracks.isEmpty()) {
                        state = null
                        error = ui(R.string.p_no_tracks_available)
                        currentCover = null
                        cancelCover(media)
                        media.setMetadata(null)
                        media.setPlaybackState(null)
                        media.isActive = false
                        stopForeground(STOP_FOREGROUND_REMOVE)
                        if (started) stopSelf()
                        started = false
                        changed()
                    } else update(result, action, previous !== tracks[result.index])
                }
            }
            if (result.playing && !result.held) worker.postDelayed(poll, 200)
            // На паузе ждём только восстановления выхода, в том числе после долгого запуска.
            else if (action == Action.OUTPUT || (result.outputLost && workerTracks.isNotEmpty()))
                worker.postDelayed(poll, 500)
        } catch (e: Exception) {
            if (action == Action.PLAY_WIDGET) {
                if (!widgetPlaying) releaseFocus()
                report(e.reason())
            }
            fail(e)
            // Ошибка записи состояния не должна остановить обработку событий движка.
            worker.postDelayed(poll, if (action == Action.POLL) 1000L else 200L)
        }
    }

    private fun fail(e: Exception) {
        main.post {
            if (!closed) {
                error = e.reason()
                changed()
            }
        }
    }

    fun collage(list: Playlist, owner: Any, ready: (Bitmap) -> Unit) {
        val items = tracks
        images.postAtTime({
            val own = list.cover?.let { BitmapFactory.decodeFile(it, BitmapFactory.Options().apply { inSampleSize = 4 }) }
            val result = own ?: Bitmap.createBitmap(128, 128, Bitmap.Config.ARGB_8888).also { bitmap ->
                val canvas = android.graphics.Canvas(bitmap)
                canvas.drawColor(0xff293950.toInt())
                val paint = android.graphics.Paint(android.graphics.Paint.FILTER_BITMAP_FLAG)
                val n = if (list.tracks.size >= 4) 4 else minOf(1, list.tracks.size)
                val size = if (n == 4) 64 else 128
                for (i in 0 until n) {
                    val item = items.getOrNull(list.tracks[i]) ?: continue
                    val image = try { thumbnail(item) } catch (e: Exception) {
                        Log.w("Блик", "Обложка плейлиста", e)
                        null
                    }
                    val x = i%2*size
                    val y = i/2*size
                    if (image != null) canvas.drawBitmap(image, null, android.graphics.Rect(x,y,x+size,y+size), paint)
                    else NoCover(item.title, true).apply {
                        setBounds(x,y,x+size,y+size)
                        draw(canvas)
                    }
                }
            }
            main.post { if (!closed) ready(result) }
        }, owner, SystemClock.uptimeMillis())
    }

    fun cancelCover(owner: Any) = images.removeCallbacksAndMessages(owner)

    fun glow(bitmap:Bitmap, owner:Any, ready:(Bitmap,Int)->Unit) {
        cancelCover(owner)
        images.postAtTime({
            val (halo,tint)=coverGlow(bitmap)
            main.post { if (!closed) ready(halo,tint) }
        },owner,SystemClock.uptimeMillis())
    }

    // У плитки и уведомления своя отмена. Повторные запросы одного альбома
    // получают один Bitmap, даже если пришли до конца первого декодирования.
    fun cover(item: Track, owner: Any, large: Boolean = false, rowPixels: Int = 0, ready: (Bitmap) -> Unit): Bitmap? {
        cancelCover(owner)
        if (item.path == null) return null
        val compact = rowPixels in 1..rowSide
        if (!large) cached(item, compact)?.let { return it }
        fun load(cachedOnly: Boolean) {
            try {
                val bitmap = if (large) readThumbnail(item, cache, 600)
                    else thumbnail(item, rowPixels, cachedOnly)
                if (bitmap != null) main.post { if (!closed) ready(bitmap) }
                else if (cachedOnly && !closed) {
                    // Сначала отдать видимые миниатюры с диска, потом уменьшать оригиналы.
                    images.postAtTime({ load(false) }, owner, SystemClock.uptimeMillis())
                }
            } catch (e: Exception) {
                Log.w("Блик", "Обложка «${item.title}»", e)
            }
        }
        images.postAtTime({ load(!large) }, owner, SystemClock.uptimeMillis())
        return null
    }

    // Уведомление и сетка могут поделиться обложкой со строкой, обратное даст размытие.
    private fun cached(item: Track, compact: Boolean): Bitmap? =
        thumbnails.get(item.key)?.takeIf { compact || !it.compact }?.bitmap

    private fun thumbnail(item: Track, rowPixels: Int = 0, cachedOnly: Boolean = false): Bitmap? {
        val compact = rowPixels in 1..rowSide
        // Один размер для всех компактных строк, даже после изменения их высоты.
        val pixels = if (compact) rowSide else side
        cached(item, compact)?.let { return it }
        val bitmap = readThumbnail(item, cache, pixels, rowPixels, cachedOnly)
            ?: if (cachedOnly && compact) readThumbnail(item, cache, side, rowPixels, true) else null
        if (bitmap != null) thumbnails.put(item.key, Thumbnail(bitmap, compact))
        return bitmap
    }

    private var mediaStart = 0L

    private fun update(next: State, action: Action, changed: Boolean) {
        tracks.getOrNull(next.skipped)?.let {
            Toast.makeText(this, ui(R.string.p_couldnt_open, it.title), Toast.LENGTH_SHORT).show()
        }
        val restarted = next.position < (state?.position ?: 0L)
        val refresh = changed || next.playing != state?.playing
        val heldChanged = next.held != state?.held
        val oldOutput = state?.output ?: 0
        if (oldOutput == 0 && next.output != 0) audio.registerAudioDeviceCallback(outputs, main)
        if (oldOutput != 0 && next.output == 0) {
            audio.unregisterAudioDeviceCallback(outputs)
            if (action != Action.OUTPUT) report(ui(R.string.output_unavailable))
        }
        state = next
        error = if (next.outputLost) ui(R.string.p_no_audio_output) else null
        changed()
        val now = SystemClock.elapsedRealtime()
        if (!refresh && !restarted && !heldChanged) when (action) {
            // MediaSession продолжает отсчёт даже при остановившемся аудиовыходе.
            Action.POLL, Action.DUCK, Action.GAIN, Action.HOLD ->
                if (!next.playing || next.held || kotlin.math.abs(now - mediaStart - next.position) < 400L) return
            else -> Unit
        }
        val item = tracks[next.index]
        if (changed) updateCover(item, next)
        val mode = if (next.playing) PlaybackState.STATE_PLAYING else PlaybackState.STATE_PAUSED
        mediaStart = now - next.position
        media.setPlaybackState(PlaybackState.Builder()
            .setActions(PlaybackState.ACTION_PLAY or PlaybackState.ACTION_PAUSE or
                PlaybackState.ACTION_PLAY_PAUSE or PlaybackState.ACTION_SKIP_TO_NEXT or
                PlaybackState.ACTION_SKIP_TO_PREVIOUS or PlaybackState.ACTION_SEEK_TO or PlaybackState.ACTION_STOP)
            .setState(mode, next.position, if (next.playing && !next.held) 1f else 0f, now)
            .build())
        if (!started && next.playing) {
            startService(Intent(this, Playback::class.java))
            started = true
            media.isActive = true
        }
        if (started && refresh) notification(item, next.playing)
    }

    private fun updateCover(item: Track, next: State) {
        currentCover = cover(item, media) { bitmap ->
            val now = state ?: return@cover
            if (tracks[now.index] !== item) return@cover
            currentCover = bitmap
            metadata(item, now)
            if (started) notification(item, now.playing)
        }
        metadata(item, next)
    }

    private fun metadata(item: Track, state: State) {
        media.setMetadata(MediaMetadata.Builder()
            .putString(MediaMetadata.METADATA_KEY_TITLE, item.title)
            .putString(MediaMetadata.METADATA_KEY_ARTIST, item.artist)
            .putBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART, currentCover)
            .putLong(MediaMetadata.METADATA_KEY_DURATION, state.duration)
            .build())
    }

    private fun notification(item: Track, playing: Boolean) {
        val style = Notification.MediaStyle().setMediaSession(media.sessionToken)
        val notification = Notification.Builder(this, "playback")
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setContentIntent(media.controller.sessionActivity)
            .setContentTitle(item.title).setContentText(item.artist)
            .setLargeIcon(currentCover).setOnlyAlertOnce(true)
        if (Build.VERSION.SDK_INT < 33) {
            notification.addAction(control(Action.PREVIOUS, android.R.drawable.ic_media_previous, ui(R.string.p_back)))
            notification.addAction(if (playing) control(Action.PAUSE, android.R.drawable.ic_media_pause, ui(R.string.p_pause))
                else control(Action.PLAY, android.R.drawable.ic_media_play, ui(R.string.p_play)))
            notification.addAction(control(Action.NEXT, android.R.drawable.ic_media_next, ui(R.string.p_notification_next)))
            style.setShowActionsInCompactView(0, 1, 2)
        }
        startForeground(1, notification.setStyle(style).build())
    }

    private fun control(action: Action, icon: Int, label: String): Notification.Action {
        val intent = Intent(this, Playback::class.java).setAction(action.name)
        val pending = PendingIntent.getService(this, 0, intent, PendingIntent.FLAG_IMMUTABLE)
        return Notification.Action.Builder(android.graphics.drawable.Icon.createWithResource(this, icon),
            label, pending).build()
    }

    override fun onDestroy() {
        closed = true
        scheduleSleep(0)
        PlayerWidget.live = null
        unregisterReceiver(noisy)
        audio.unregisterAudioDeviceCallback(outputs)
        worker.removeCallbacks(poll)
        worker.removeCallbacks(rescan)
        worker.post {
            cancelCheck()
            if (focus != null) {
                try { Native.command(Action.PAUSE.name, 0, 0, -1) }
                catch (e: Exception) { report(e.reason()) }
                releaseFocus()
            }
            val panel = widgets
            if (panel != null && opened) images.post { panel.show(panel.rows, false, load = ::thumbnail) }
            audioChanges?.let { contentResolver.unregisterContentObserver(it) }
            collectionObserver?.stopWatching()
            if (pendingCopy) writeCopies()
            watchers.values.forEach { it.stopWatching() }
            // Сначала вернуть результат записи в сессию, чтобы сохранились новые пути.
            images.post { thread.quitSafely() }
            pictures.quitSafely()
        }
        media.release()
        super.onDestroy()
    }
}

internal fun readThumbnail(item: Track, cache: String, side: Int, rowPixels: Int = 0, cachedOnly: Boolean = false): Bitmap? {
    val path = item.path ?: return null
    val bytes = Native.thumbnail(path, item.embedded, item.key, cache, side, cachedOnly) ?: return null
    val options = BitmapFactory.Options()
    if (rowPixels in 1..side/2 || bytes.firstOrNull() != 0xff.toByte()) {
        options.inJustDecodeBounds = true
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
        val size = maxOf(options.outWidth, options.outHeight)
        check(size in 1..2048) { ui(R.string.p_invalid_gif_or_bmp_size) }
        options.inJustDecodeBounds = false
        options.inSampleSize = 1
        while (size / options.inSampleSize >= 2 * side) options.inSampleSize *= 2
        if (rowPixels > 0 && minOf(options.outWidth, options.outHeight) / options.inSampleSize >= 2 * rowPixels)
            options.inSampleSize *= 2
    }
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
        ?: error(ui(R.string.p_couldnt_read_the_thumbnail))
}
