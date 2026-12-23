package com.jianju.jianju

import android.Manifest
import android.app.PictureInPictureParams
import android.app.PendingIntent
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.Settings
import android.util.Rational
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.IOException

class MainActivity : FlutterActivity() {
    private var pipChannel: MethodChannel? = null
    private var updaterChannel: MethodChannel? = null
    private var exportChannel: MethodChannel? = null
    private var pendingExportItems: List<ExportItem>? = null
    private var pendingExportResult: MethodChannel.Result? = null

    private data class ExportItem(val path: String, val name: String)

    companion object {
        private const val EXPORT_PERMISSION_REQUEST = 4102
        private const val EXPORT_FOLDER_NAME = "简剧"
    }

    /** Flutter 侧告知“正在播放”（决定 Home 键是否自动进小窗） */
    private var pipEligible = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        pipChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "jianju/pip"
        )
        pipChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "enterPip" -> {
                    val ok = enterPipInternal()
                    result.success(ok)
                }
                "setActive" -> {
                    pipEligible = call.arguments as? Boolean ?: false
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        configureUpdater(flutterEngine)
        configureExport(flutterEngine)
        handleInstallStatus(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleInstallStatus(intent)
    }

    /**
     * 系统安装回执（PackageInstaller 异步回调，状态经 PendingIntent 回到本 Activity）：
     * - STATUS_PENDING_USER_ACTION：浮起系统确认框（不启动它则安装卡住无任何提示）
     * - 其余状态：转给 Dart 弹窗展示，失败不再停在「正在安装」或只报含糊错误码
     */
    private fun handleInstallStatus(intent: Intent?) {
        if (intent?.action != "$packageName.INSTALL_STATUS") return
        val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, -1)
        if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) {
            @Suppress("DEPRECATION")
            val confirm = intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
            if (confirm == null) {
                sendInstallStatus(PackageInstaller.STATUS_FAILURE, "缺少系统确认页")
            } else {
                try {
                    startActivity(confirm)
                } catch (e: Exception) {
                    sendInstallStatus(PackageInstaller.STATUS_FAILURE, e.message)
                }
            }
            return
        }
        sendInstallStatus(status, intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE))
    }

    private fun sendInstallStatus(status: Int, message: String?) {
        runOnUiThread {
            updaterChannel?.invokeMethod(
                "installStatus",
                mapOf("status" to status, "message" to (message ?: ""))
            )
        }
    }

    /** 应用内检查更新：授权查询 / 打开安装授权页 / 提交安装会话 */
    private fun configureUpdater(flutterEngine: FlutterEngine) {
        updaterChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "jianju/updater"
        )
        updaterChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "canInstall" -> result.success(packageManager.canRequestPackageInstalls())
                "openInstallSettings" -> {
                    startActivity(
                        Intent(
                            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                            Uri.parse("package:$packageName")
                        )
                    )
                    result.success(null)
                }
                "installApk" -> {
                    val path = call.arguments as? String
                    if (path.isNullOrBlank()) {
                        result.error("args", "缺少 APK 路径", null)
                        return@setMethodCallHandler
                    }
                    try {
                        installApkInternal(path)
                        result.success(null)
                    } catch (e: SecurityException) {
                        result.error("blocked", e.message, null)
                    } catch (e: Exception) {
                        result.error("install", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    /**
     * 导出离线下载到公共目录：
     * - Android 10+：MediaStore.Downloads 写入公共 `Download/简剧/`，无需存储权限；
     * - Android 8/9：申请 WRITE_EXTERNAL_STORAGE 后直接写入公共下载目录。
     */
    private fun configureExport(flutterEngine: FlutterEngine) {
        exportChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "jianju/export"
        )
        exportChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "exportFiles" -> {
                    val raw = call.arguments as? Map<*, *>
                    val rawFiles = raw?.get("files") as? List<*>
                    if (rawFiles == null || rawFiles.isEmpty()) {
                        result.error("args", "没有可导出的文件", null)
                        return@setMethodCallHandler
                    }
                    val items = ArrayList<ExportItem>()
                    for (entry in rawFiles) {
                        val m = entry as? Map<*, *> ?: continue
                        val path = (m["path"] as? String)?.trim().orEmpty()
                        val name = (m["name"] as? String)?.trim().orEmpty()
                        if (path.isNotEmpty() && name.isNotEmpty()) {
                            items.add(ExportItem(path, name))
                        }
                    }
                    if (items.isEmpty()) {
                        result.error("args", "没有可导出的文件", null)
                        return@setMethodCallHandler
                    }
                    startExport(items, result)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun startExport(items: List<ExportItem>, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q &&
            checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            pendingExportItems = items
            pendingExportResult = result
            requestPermissions(
                arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE),
                EXPORT_PERMISSION_REQUEST
            )
            return
        }
        runExport(items, result)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != EXPORT_PERMISSION_REQUEST) return
        val items = pendingExportItems
        val result = pendingExportResult
        pendingExportItems = null
        pendingExportResult = null
        if (items == null || result == null) return
        if (grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        ) {
            runExport(items, result)
        } else {
            result.error("permission", "未授予存储权限，无法导出到公共目录", null)
        }
    }

    private fun runExport(items: List<ExportItem>, result: MethodChannel.Result) {
        Thread {
            try {
                val exported = ArrayList<String>()
                val directoryLabel: String
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val resolver = applicationContext.contentResolver
                    val relativePath = Environment.DIRECTORY_DOWNLOADS + "/$EXPORT_FOLDER_NAME/"
                    directoryLabel = "${Environment.DIRECTORY_DOWNLOADS}/$EXPORT_FOLDER_NAME"
                    for (item in items) {
                        val source = File(item.path)
                        if (!source.isFile) continue
                        // 覆盖重名导出文件（删除自己应用此前导出的同名资源）
                        try {
                            resolver.delete(
                                MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                                "${MediaStore.Downloads.DISPLAY_NAME}=? AND " +
                                    "${MediaStore.Downloads.RELATIVE_PATH}=?",
                                arrayOf(item.name, relativePath)
                            )
                        } catch (_: Exception) {
                        }
                        val values = ContentValues().apply {
                            put(MediaStore.Downloads.DISPLAY_NAME, item.name)
                            put(MediaStore.Downloads.MIME_TYPE, mimeTypeOf(item.name))
                            put(MediaStore.Downloads.RELATIVE_PATH, relativePath)
                            put(MediaStore.Downloads.IS_PENDING, 1)
                        }
                        val uri = resolver.insert(
                            MediaStore.Downloads.EXTERNAL_CONTENT_URI, values
                        ) ?: throw IOException("无法创建公共目录文件：${item.name}")
                        try {
                            resolver.openOutputStream(uri)?.use { out ->
                                source.inputStream().use { input -> input.copyTo(out) }
                            } ?: throw IOException("无法写入公共目录文件：${item.name}")
                            val done = ContentValues().apply {
                                put(MediaStore.Downloads.IS_PENDING, 0)
                            }
                            resolver.update(uri, done, null, null)
                        } catch (e: Exception) {
                            try {
                                resolver.delete(uri, null, null)
                            } catch (_: Exception) {
                            }
                            throw e
                        }
                        exported.add(item.name)
                    }
                } else {
                    @Suppress("DEPRECATION")
                    val publicDir = File(
                        Environment.getExternalStoragePublicDirectory(
                            Environment.DIRECTORY_DOWNLOADS
                        ),
                        EXPORT_FOLDER_NAME
                    )
                    if (!publicDir.exists() && !publicDir.mkdirs()) {
                        throw IOException("无法创建公共目录：${publicDir.absolutePath}")
                    }
                    directoryLabel = publicDir.absolutePath
                    for (item in items) {
                        val source = File(item.path)
                        if (!source.isFile) continue
                        val dest = File(publicDir, item.name)
                        if (dest.exists()) {
                            try {
                                dest.delete()
                            } catch (_: Exception) {
                            }
                        }
                        source.inputStream().use { input ->
                            dest.outputStream().use { output -> input.copyTo(output) }
                        }
                        exported.add(dest.name)
                    }
                }
                if (exported.isEmpty()) {
                    throw IOException("没有可导出的已下载文件")
                }
                runOnUiThread {
                    result.success(
                        mapOf(
                            "directory" to directoryLabel,
                            "count" to exported.size,
                            "files" to exported
                        )
                    )
                }
            } catch (e: Exception) {
                runOnUiThread {
                    result.error("export", e.message ?: "导出失败", null)
                }
            }
        }.start()
    }

    private fun mimeTypeOf(name: String): String {
        val lower = name.lowercase()
        return when {
            lower.endsWith(".mp4") -> "video/mp4"
            lower.endsWith(".ts") -> "video/mp2t"
            else -> "application/octet-stream"
        }
    }

    /**
     * 交系统 PackageInstaller 安装：APK 写入安装会话后 commit，确认框浮在
     * 本应用之上（不离开软件）；会话按 sessionId 区分，重复提交互不冲突。
     */
    private fun installApkInternal(path: String) {
        val apk = File(path)
        if (!apk.isFile || apk.length() < 1024) {
            throw IllegalArgumentException("APK 文件无效")
        }
        // 用 PackageManager 直连系统服务：getSystemService(PackageInstaller::class.java)
        // 走 SystemServiceRegistry 的 class 查表，部分 ROM（如 EMUI / Android 10）
        // 没注册该 class，返回 null 后 createSession 直接 NPE（安装失败）
        val installer = packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(
            PackageInstaller.SessionParams.MODE_FULL_INSTALL
        ).apply { setAppPackageName(packageName) }

        val sessionId = installer.createSession(params)
        installer.openSession(sessionId).use { session ->
            session.openWrite("base.apk", 0, apk.length()).use { out ->
                FileInputStream(apk).use { input -> input.copyTo(out) }
                session.fsync(out)
            }
            val intent = Intent(this, MainActivity::class.java).apply {
                action = "$packageName.INSTALL_STATUS"
                putExtra(PackageInstaller.EXTRA_SESSION_ID, sessionId)
            }
            val pending = PendingIntent.getActivity(
                this,
                sessionId,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE
            )
            session.commit(pending.intentSender)
        }
    }

    private fun enterPipInternal(): Boolean {
        val params = PictureInPictureParams.Builder()
            .setAspectRatio(Rational(16, 9))
            .build()
        return try {
            enterPictureInPictureMode(params)
        } catch (e: Exception) {
            false
        }
    }

    /** 播放中按 Home/切后台：直接进画中画小窗，视频不中断 */
    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        if (pipEligible) {
            enterPipInternal()
        }
    }

    override fun onPictureInPictureModeChanged(
        isInPipMode: Boolean,
        newConfiguration: Configuration
    ) {
        super.onPictureInPictureModeChanged(isInPipMode, newConfiguration)
        pipChannel?.invokeMethod("onPipChanged", isInPipMode)
    }
}
