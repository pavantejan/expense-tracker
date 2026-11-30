package com.example.expense_tracker

import android.content.Intent
import android.graphics.Bitmap
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import com.tom_roush.pdfbox.android.PDFBoxResourceLoader
import com.tom_roush.pdfbox.pdmodel.PDDocument
import com.tom_roush.pdfbox.pdmodel.encryption.InvalidPasswordException
import com.tom_roush.pdfbox.rendering.PDFRenderer
import com.tom_roush.pdfbox.text.PDFTextStripper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import java.util.concurrent.Executors

/**
 * Module 7 native helpers.
 *
 * - `expense_tracker/import`: PDF text per page (PDFBox) and page
 *   rendering for OCR of scanned pages. PDF passwords are only passed
 *   through in memory and are never stored or logged.
 * - `expense_tracker/share`: files and text shared from other apps
 *   (ACTION_SEND / ACTION_SEND_MULTIPLE), cold and warm start. Shared
 *   files are copied into app-private storage immediately, because the
 *   source URI may stop working once the sharing app closes.
 *
 * Nothing here logs document content.
 */
class MainActivity : FlutterActivity() {
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var shareChannel: MethodChannel? = null
    private var pendingShare: List<Map<String, String>>? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // A recreated activity (e.g. after rotation) must not re-import.
        if (savedInstanceState == null) {
            captureShare(intent)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        captureShare(intent)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        PDFBoxResourceLoader.init(applicationContext)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        MethodChannel(messenger, "expense_tracker/import").setMethodCallHandler { call, result ->
            when (call.method) {
                "pdfText" -> runInBackground(result) { pdfText(call) }
                "renderPdfPage" -> runInBackground(result) { renderPdfPage(call) }
                else -> result.notImplemented()
            }
        }
        shareChannel = MethodChannel(messenger, "expense_tracker/share").also {
            it.setMethodCallHandler { call, result ->
                when (call.method) {
                    "takeShare" -> {
                        result.success(pendingShare)
                        pendingShare = null
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    private class ImportError(val code: String, message: String) : Exception(message)

    private fun runInBackground(result: MethodChannel.Result, work: () -> Any?) {
        worker.execute {
            try {
                val value = work()
                main.post { result.success(value) }
            } catch (e: ImportError) {
                main.post { result.error(e.code, e.message, null) }
            } catch (e: Throwable) {
                main.post { result.error("read_failed", "The document could not be read.", null) }
            }
        }
    }

    private fun openPdf(call: MethodCall): PDDocument {
        val path = call.argument<String>("path") ?: throw ImportError("read_failed", "No file.")
        val password = call.argument<String>("password")
        return try {
            if (password == null) PDDocument.load(File(path)) else PDDocument.load(File(path), password)
        } catch (e: InvalidPasswordException) {
            if (password == null) {
                throw ImportError("password_required", "This PDF needs a password.")
            }
            throw ImportError("wrong_password", "The password is not correct.")
        }
    }

    private fun pdfText(call: MethodCall): Map<String, Any> {
        openPdf(call).use { doc ->
            val pages = ArrayList<String>()
            val stripper = PDFTextStripper().apply { sortByPosition = true }
            for (i in 1..doc.numberOfPages) {
                stripper.startPage = i
                stripper.endPage = i
                pages.add(stripper.getText(doc))
            }
            return mapOf("pages" to pages, "encrypted" to doc.isEncrypted)
        }
    }

    private fun renderPdfPage(call: MethodCall): String {
        val page = call.argument<Int>("page") ?: 0
        val out = call.argument<String>("out") ?: throw ImportError("read_failed", "No output.")
        openPdf(call).use { doc ->
            val bitmap = PDFRenderer(doc).renderImageWithDPI(page, 200f)
            try {
                FileOutputStream(out).use { stream ->
                    bitmap.compress(Bitmap.CompressFormat.PNG, 100, stream)
                }
            } finally {
                bitmap.recycle()
            }
        }
        return out
    }

    // -----------------------------------------------------------------
    // Share intake.
    // -----------------------------------------------------------------

    private fun captureShare(intent: Intent?) {
        if (intent == null) return
        val action = intent.action
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return
        val items = ArrayList<Map<String, String>>()
        val uris = ArrayList<Uri>()
        if (action == Intent.ACTION_SEND) {
            streamExtra(intent)?.let { uris.add(it) }
        } else {
            streamListExtra(intent)?.let { uris.addAll(it) }
        }
        for (uri in uris) {
            copyShared(uri, intent.type)?.let { items.add(it) }
        }
        val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
        if (!text.isNullOrBlank() && uris.isEmpty()) {
            items.add(mapOf("kind" to "text", "text" to text.take(20000)))
        }
        // Handled once: a later recreation must not deliver it again.
        intent.action = Intent.ACTION_MAIN
        if (items.isEmpty()) return
        val channel = shareChannel
        if (channel != null) {
            channel.invokeMethod("shareReceived", items)
        } else {
            pendingShare = items
        }
    }

    @Suppress("DEPRECATION")
    private fun streamExtra(intent: Intent): Uri? =
        if (Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            intent.getParcelableExtra(Intent.EXTRA_STREAM) as? Uri
        }

    @Suppress("DEPRECATION")
    private fun streamListExtra(intent: Intent): List<Uri>? =
        if (Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
        }

    private fun copyShared(uri: Uri, intentType: String?): Map<String, String>? {
        val inbox = File(filesDir, "share_inbox").apply { mkdirs() }
        val target = File(inbox, UUID.randomUUID().toString())
        return try {
            val resolver = contentResolver
            val mime = resolver.getType(uri) ?: intentType ?: "application/octet-stream"
            var name: String? = null
            resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst()) name = c.getString(0)
            }
            val maxBytes = 25L * 1024 * 1024
            val input = resolver.openInputStream(uri) ?: return null
            input.use {
                FileOutputStream(target).use { output ->
                    val buffer = ByteArray(64 * 1024)
                    var total = 0L
                    while (true) {
                        val read = it.read(buffer)
                        if (read < 0) break
                        total += read
                        if (total > maxBytes) throw ImportError("too_large", "File too large.")
                        output.write(buffer, 0, read)
                    }
                }
            }
            mapOf(
                "kind" to "file",
                "path" to target.absolutePath,
                "mime" to mime,
                "name" to (name ?: "shared file"),
            )
        } catch (e: Throwable) {
            target.delete()
            null
        }
    }

    override fun onDestroy() {
        worker.shutdown()
        super.onDestroy()
    }
}
