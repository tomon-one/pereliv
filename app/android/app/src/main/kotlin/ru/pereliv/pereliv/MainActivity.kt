package ru.pereliv.pereliv

import android.accessibilityservice.AccessibilityServiceInfo
import android.content.Context
import android.content.ContentUris
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.provider.MediaStore
import android.os.Looper
import android.view.accessibility.AccessibilityManager
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodChannel
import java.io.File

// Активность audio_service: служба звука и окно — один движок Flutter.
class MainActivity : AudioServiceActivity() {
    companion object {

        /// Службы, которым дерево доступности не нужно (KDE Connect: удалённый ввод, экран не читает).
        private val treeless = listOf("org.kde.kdeconnect")

        /// Настройки запуска Flutter (FlutterActivityLaunchConfigs): снаружи им взяться неоткуда.
        private val flutterExtras = listOf(
            "cached_engine_id", "cached_engine_group_id", "destroy_engine_with_activity", "background_mode",
            "enable_state_restoration", "route", "initial_route", "dart_entrypoint", "dart_entrypoint_uri",
            "dart_entrypoint_args",
        )

        private const val TRASH_REQUEST = 4242
        private const val WRITE_REQUEST = 4243
        private const val RESTORE_REQUEST = 4244

        /// Закрыт человеком: кнопки гарнитуры плеер не поднимают (читает MediaButtonReceiver audio_service).
        fun setClosed(context: Context, closed: Boolean) {
            context.getSharedPreferences("pereliv.media_button", Context.MODE_PRIVATE).edit().putBoolean("closed", closed).commit()
        }
    }

    private val main = Handler(Looper.getMainLooper())

    private var trashResult: MethodChannel.Result? = null

    private var writeResult: MethodChannel.Result? = null

    // Активность открыта наружу: эти extra чужого приложения роняли процесс
    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        try {
            for (name in flutterExtras) intent?.removeExtra(name)
        } catch (e: RuntimeException) {
            intent?.replaceExtras(android.os.Bundle())
        }
        super.onCreate(savedInstanceState)
        setClosed(this, false)
        opened(intent)
    }

    /// Путь файла из «Открыть с помощью»; ждёт первого кадра, если окно ещё не готово.
    private val toOpen = mutableListOf<String>()
    private var uiReady = false

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        opened(intent)
    }

    private fun opened(intent: Intent?) {
        if (intent?.action != Intent.ACTION_VIEW) return
        val uri = intent.data ?: return
        toOpen += pathOf(uri) ?: return
        if (uiReady) sendOpened()
    }

    private fun sendOpened() {
        val messenger = flutterEngine?.dartExecutor?.binaryMessenger ?: return
        if (toOpen.isEmpty()) return
        MethodChannel(messenger, "pereliv/window").invokeMethod("open", toOpen.toList())
        toOpen.clear()
    }

    /// Файл медиатеки — его путь (доступ к музыке уже есть); иначе — копия в кэше: у чужого FileProvider пути нет.
    /// Ни так, ни так — пустая строка: плеер скажет «не открылся».
    private fun pathOf(uri: android.net.Uri): String {
        if (uri.scheme == "file") return uri.path ?: ""
        try {
            contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.DATA), null, null, null)?.use { c ->
                if (c.moveToFirst() && !c.isNull(0)) {
                    val path = c.getString(0)
                    if (File(path).canRead()) return path
                }
            }
        } catch (e: Exception) {
            // У чужого поставщика столбца нет
        }
        return try {
            var name = "трек"
            contentResolver.query(uri, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst() && !c.isNull(0)) name = File(c.getString(0)).name
            }
            // Одна копия за раз: прошлая уже не нужна
            val dir = File(cacheDir, "opened").apply { deleteRecursively(); mkdirs() }
            val copy = File(dir, name)
            contentResolver.openInputStream(uri)!!.use { input -> copy.outputStream().use { input.copyTo(it) } }
            copy.path
        } catch (e: Exception) {
            ""
        }
    }

    // Движок общий со службой звука: окно его не гасит, что бы ни просили extra (музыка осталась бы без управления)
    override fun shouldDestroyEngineWithHost(): Boolean = false

    private fun replaceMark() = File(filesDir, "replacing")
    private fun replaceCopy() = File(filesDir, "replacing.audio")

    // Заменить оригинал целой копией и убрать её; сбой посреди — отметка и копия остаются, запись повторится при запуске
    private fun finishReplace() {
        val mark = replaceMark()
        if (!mark.exists()) return
        val path = mark.readText()
        val copy = replaceCopy()
        // Нет самой папки — том (карта, флешка) снят: копия и отметка ждут его, иначе вернувшийся файл остался бы обрезанным
        if (File(path).parentFile?.isDirectory != true) return
        // Файл успели убрать: возвращать некуда и незачем
        if (!File(path).exists()) copy.delete()
        if (copy.exists()) {
            try {
                val uri = if (Build.VERSION.SDK_INT >= 30) mediaUri(path) else null
                // До диска, а не до кэша: обрыв после стёртой копии оставил бы испорченный звук
                val pfd = if (uri != null) contentResolver.openFileDescriptor(uri, "wt") else null
                val out = if (pfd != null) java.io.FileOutputStream(pfd.fileDescriptor) else java.io.FileOutputStream(path)
                try {
                    copy.inputStream().use { it.copyTo(out) }
                    out.flush()
                    out.fd.sync()
                } finally {
                    out.close()
                    pfd?.close()
                }
            } catch (e: Exception) {
                return
            }
            copy.delete()
            android.media.MediaScannerConnection.scanFile(this, arrayOf(path), null, null)
        }
        mark.delete()
    }

    /// Плеер погиб посреди замены: разрешение умерло с процессом, файл обрезан, целая копия ждёт — спросить заново.
    private fun askToFinishReplace() {
        if (!replaceMark().exists() || Build.VERSION.SDK_INT < 30) return
        val uri = mediaUri(replaceMark().readText()) ?: return
        try {
            val ask = MediaStore.createWriteRequest(contentResolver, listOf(uri))
            startIntentSenderForResult(ask.intentSender, RESTORE_REQUEST, null, 0, 0, 0)
        } catch (e: Exception) {
        }
    }

    private fun mediaUri(path: String): android.net.Uri? {
        val audio = MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
        contentResolver.query(
            audio,
            arrayOf(MediaStore.Audio.Media._ID),
            "${MediaStore.Audio.Media.DATA} = ?",
            arrayOf(path),
            null,
        )?.use { c -> if (c.moveToFirst()) return ContentUris.withAppendedId(audio, c.getLong(0)) }
        return null
    }

    @Deprecated("Ответ на окно системы «в корзину»")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == RESTORE_REQUEST && resultCode == RESULT_OK) finishReplace()
        if (requestCode == WRITE_REQUEST) {
            writeResult?.success(resultCode == RESULT_OK)
            writeResult = null
        }
        if (requestCode != TRASH_REQUEST) return
        trashResult?.success(resultCode == RESULT_OK)
        trashResult = null
    }

    /// Без «Доступа ко всем файлам» чужой файл меняется только с разрешения человека (окно системы на пачку); до Android 11 окна нет.
    private fun files(call: io.flutter.plugin.common.MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "allowWrite" -> {
                if (Build.VERSION.SDK_INT < 30) return result.success(true)
                val uris = (call.arguments as List<*>).map {
                    mediaUri(it as String) ?: return result.error("allowWrite", "файла нет в медиатеке (папка с .nomedia?), без неё система не даёт его менять", null)
                }
                try {
                    val ask = MediaStore.createWriteRequest(contentResolver, uris)
                    writeResult = result
                    startIntentSenderForResult(ask.intentSender, WRITE_REQUEST, null, 0, 0, 0)
                } catch (e: Exception) {
                    result.error("allowWrite", e.message, null)
                }
            }
            "replace" -> {
                val args = call.arguments as List<*>
                val path = args[0] as String
                val temp = File(args[1] as String)
                try {
                    finishReplace()
                    if (replaceMark().exists()) throw Exception("прежняя замена не закончена")
                    // Запись обрежет оригинал: целая копия — в память плеера, с отметкой
                    if (!temp.renameTo(replaceCopy())) {
                        temp.copyTo(replaceCopy(), true)
                        java.io.RandomAccessFile(replaceCopy(), "rw").use { it.fd.sync() }
                        temp.delete()
                    }
                    java.io.FileOutputStream(replaceMark()).use {
                        it.write(path.toByteArray())
                        it.fd.sync()
                    }
                    finishReplace()
                    if (replaceMark().exists()) throw Exception("файл не записан, копия цела")
                    result.success(null)
                } catch (e: Exception) {
                    temp.delete()
                    // Отметка и копия остались — оригинал мог быть уже обрезан: «файл не тронут» здесь было бы ложью
                    val half = replaceMark().exists() && replaceCopy().exists()
                    result.error(if (half) "replaceHalf" else "replace", e.message, null)
                }
            }
            "rename" -> {
                val args = call.arguments as List<*>
                val from = args[0] as String
                val name = args[1] as String
                try {
                    if (Build.VERSION.SDK_INT < 30) {
                        if (!File(from).renameTo(File(File(from).parentFile, name))) throw Exception("не переименовался")
                        return result.success(null)
                    }
                    val uri = mediaUri(from) ?: throw Exception("файла нет в медиатеке")
                    val values = android.content.ContentValues()
                    values.put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                    if (contentResolver.update(uri, values, null, null) != 1) throw Exception("система не сменила имя")
                    result.success(null)
                } catch (e: Exception) {
                    result.error("rename", e.message, null)
                }
            }
            "sdk" -> result.success(Build.VERSION.SDK_INT)
            "installer" -> result.success(
                try {
                    if (Build.VERSION.SDK_INT >= 30) {
                        packageManager.getInstallSourceInfo(packageName).installingPackageName
                    } else {
                        @Suppress("DEPRECATION")
                        packageManager.getInstallerPackageName(packageName)
                    }
                } catch (e: Exception) {
                    null
                },
            )
            else -> result.notImplemented()
        }
    }
    private val accessibility by lazy { getSystemService(Context.ACCESSIBILITY_SERVICE) as AccessibilityManager }
    private val stateChanged = AccessibilityManager.AccessibilityStateChangeListener { main.post { pruneSemantics() } }
    private val touchChanged = AccessibilityManager.TouchExplorationStateChangeListener { main.post { pruneSemantics() } }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        finishReplace()
        askToFinishReplace()
        WidgetBridge.attach(this, flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "pereliv/files").setMethodCallHandler(::files)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "pereliv/update").setMethodCallHandler { call, result ->
            when (call.method) {
                "share" -> try {
                    val uri = FileProvider.getUriForFile(this, "$packageName.updates", File(call.arguments as String))
                    val send = Intent(Intent.ACTION_SEND)
                        .setType("text/plain")
                        .putExtra(Intent.EXTRA_STREAM, uri)
                        .putExtra(Intent.EXTRA_SUBJECT, "Журнал Перелива")
                        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    startActivity(Intent.createChooser(send, "Журнал плеера").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    result.success(null)
                } catch (e: Exception) {
                    result.error("share", e.message, null)
                }
                // «Удалить файл…» (trash.dart): в корзину через MediaStore, система переспросит; ответ — в onActivityResult
                "trash", "erase" -> {
                    val path = call.arguments as String
                    val uri = mediaUri(path)
                    val erase = call.method == "erase"
                    // Без медиатеки и до Android 11 окна нет: хватает прав на файл
                    if (erase && (uri == null || Build.VERSION.SDK_INT < 30)) {
                        if (File(path).delete()) return@setMethodCallHandler result.success(true)
                        // false здесь — отказ системы, а не «человек передумал»: молчание оставляло плитку без слова
                        val why = if (uri == null) "файла нет в медиатеке (папка с .nomedia?), без неё система не даёт стереть" else "система не дала стереть файл"
                        return@setMethodCallHandler result.error("erase", why, null)
                    }
                    if (uri == null) return@setMethodCallHandler result.error("trash", "файла нет в медиатеке", null)
                    if (Build.VERSION.SDK_INT < 30) return@setMethodCallHandler result.error("trash", "корзины нет до Android 11", null)
                    try {
                        val ask = if (erase) {
                            MediaStore.createDeleteRequest(contentResolver, listOf(uri))
                        } else {
                            MediaStore.createTrashRequest(contentResolver, listOf(uri), true)
                        }
                        trashResult = result
                        startIntentSenderForResult(ask.intentSender, TRASH_REQUEST, null, 0, 0, 0)
                    } catch (e: Exception) {
                        result.error("trash", e.message, null)
                    }
                }
                "closed" -> {
                    setClosed(this, true)
                    result.success(null)
                }
                "remind" -> {
                    SeasonNote.keep(this, call.arguments as String)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    // Первый кадр дорисован: заставка уходит, плеер начинает вступление (main.dart _Intro)
    override fun onFlutterUiDisplayed() {
        super.onFlutterUiDisplayed()
        pruneSemantics()
        val messenger = flutterEngine?.dartExecutor?.binaryMessenger ?: return
        MethodChannel(messenger, "pereliv/window").invokeMethod("shown", null)
        uiReady = true
        sendOpened()
    }

    override fun onResume() {
        super.onResume()
        accessibility.addAccessibilityStateChangeListener(stateChanged)
        accessibility.addTouchExplorationStateChangeListener(touchChanged)
        main.post { pruneSemantics() }
    }

    override fun onPause() {
        accessibility.removeAccessibilityStateChangeListener(stateChanged)
        accessibility.removeTouchExplorationStateChangeListener(touchChanged)
        super.onPause()
    }

    /// Flutter строит дерево доступности, едва Android скажет «служба включена», какая бы она ни была:
    /// с KDE Connect это 10–18 мс на кадр анимации, читать некому. Только такие службы — дерево выключается;
    /// любая другая (TalkBack, Voice Access, Switch Access) — как есть. Зовётся после встройки Flutter (main.post): та включает дерево сама.
    private fun pruneSemantics() {
        val renderer = flutterEngine?.renderer ?: return
        if (!accessibility.isEnabled) return
        val services = accessibility.getEnabledAccessibilityServiceList(AccessibilityServiceInfo.FEEDBACK_ALL_MASK)
        val needed = services.any { info -> treeless.none { info.id.startsWith(it) } }
        if (!needed) renderer.setSemanticsEnabled(false)
    }
}
