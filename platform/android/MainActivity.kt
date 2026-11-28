package com.instax.studio.instax_studio

import android.content.ContentUris
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import android.provider.MediaStore
import androidx.exifinterface.media.ExifInterface
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.charset.StandardCharsets
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone

class MainActivity : FlutterActivity() {
    private val channelName = "instax_studio/media_metadata"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getPhotoDateMetadata" -> {
                        val uriText = call.argument<String>("uri")
                        val displayName = call.argument<String>("displayName")
                        val sizeBytes = call.argument<Number>("sizeBytes")?.toLong()
                        val filePath = call.argument<String>("filePath")
                        Thread {
                            // Trust the timestamp embedded in the selected image first.
                            // Some gallery providers/cache copies have an index timestamp
                            // that differs from the camera's original EXIF capture time.
                            val payload = try {
                                val uri = uriText?.takeIf { it.isNotBlank() }?.let { Uri.parse(it) }
                                val embeddedDate = queryExifOriginalDate(filePath, uri)
                                val indexedDate = if (embeddedDate == null) {
                                    if (uri == null) {
                                        queryByDisplayName(displayName, sizeBytes, MediaStore.Images.Media.DATE_TAKEN, 1L)
                                    } else {
                                        queryDateTaken(uri, displayName, sizeBytes)
                                    }
                                } else null
                                val retrieverDate = if (embeddedDate == null && indexedDate == null) {
                                    queryMediaMetadataDate(uriText, filePath)
                                } else null
                                val capture = embeddedDate
                                    ?: indexedDate?.let { it to "Android 相册拍摄时间" }
                                    ?: retrieverDate?.let { it to "媒体元数据拍摄时间" }
                                val modifiedDate = if (uri == null) {
                                    queryByDisplayName(displayName, sizeBytes, MediaStore.Images.Media.DATE_MODIFIED, 1000L)
                                } else {
                                    queryDateModified(uri, displayName, sizeBytes)
                                }
                                hashMapOf<String, Any?>(
                                    "captureDateMillis" to capture?.first,
                                    "captureDateSource" to capture?.second,
                                    "modifiedDateMillis" to modifiedDate,
                                )
                            } catch (error: Exception) {
                                android.util.Log.w("InstaxStudio", "Photo date metadata lookup failed", error)
                                hashMapOf<String, Any?>(
                                    "captureDateMillis" to null,
                                    "captureDateSource" to null,
                                    "modifiedDateMillis" to null,
                                )
                            }
                            runOnUiThread { result.success(payload) }
                        }.start()
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun parseCaptureDateValue(raw: String?, offset: String? = null, subsecond: String? = null): Long? {
        if (raw.isNullOrBlank()) return null
        val value = raw.trim().replace('\u0000', ' ').trim()
        val dateTime = Regex(
            """^(\d{4})[:-](\d{2})[:-](\d{2})[ T](\d{2}):(\d{2}):(\d{2})(?:[.,](\d+))?(Z|[+-]\d{2}:?\d{2})?$""",
            RegexOption.IGNORE_CASE
        ).find(value)
        val compactIso = Regex(
            """^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})(?:[.,](\d+))?(Z|[+-]\d{2}:?\d{2})?$""",
            RegexOption.IGNORE_CASE
        ).find(value)
        val dateOnly = Regex("""^(\d{4})[-:](\d{2})[-:](\d{2})$""").find(value)
        val match = dateTime ?: compactIso ?: dateOnly ?: return null
        val normalized = when {
            compactIso != null -> listOf(1, 2, 3, 4, 5, 6).joinToString(":") { compactIso.groupValues[it] }
            dateOnly != null -> "${dateOnly.groupValues[1]}:${dateOnly.groupValues[2]}:${dateOnly.groupValues[3]}:00:00:00"
            else -> (1..6).joinToString(":") { match.groupValues[it] }
        }
        val parser = SimpleDateFormat("yyyy:MM:dd:HH:mm:ss", Locale.US).apply { isLenient = false }
        val embeddedZone = dateTime?.groupValues?.getOrNull(8)
            ?: compactIso?.groupValues?.getOrNull(8)
        val zoneValue = offset?.trim()?.takeIf { Regex("^[+-]\\d{2}:?\\d{2}$").matches(it) }
            ?: embeddedZone?.takeIf { it.isNotBlank() }
        if (zoneValue.equals("Z", ignoreCase = true)) {
            parser.timeZone = TimeZone.getTimeZone("UTC")
        } else if (zoneValue != null) {
            val sign = if (zoneValue.startsWith("-")) -1 else 1
            val digits = zoneValue.substring(1).replace(":", "")
            val hours = digits.take(2).toIntOrNull() ?: return null
            val minutes = digits.drop(2).take(2).toIntOrNull() ?: return null
            if (hours > 23 || minutes > 59) return null
            parser.timeZone = java.util.SimpleTimeZone(sign * (hours * 60 + minutes) * 60 * 1000, "CaptureOffset")
        } else {
            parser.timeZone = TimeZone.getDefault()
        }
        return try {
            val base = parser.parse(normalized)?.time ?: return null
            val fraction = subsecond?.filter { it.isDigit() }
                ?: dateTime?.groupValues?.getOrNull(7)?.filter { it.isDigit() }
                ?: compactIso?.groupValues?.getOrNull(7)?.filter { it.isDigit() }
            val millis = fraction?.take(3)?.padEnd(3, '0')?.toIntOrNull() ?: 0
            (base + millis).takeIf { it > 0L }
        } catch (_: Exception) { null }
    }

    private fun queryExifOriginalDate(path: String?, uri: Uri?): Pair<Long, String>? {
        return try {
            val exif = when {
                !path.isNullOrBlank() && File(path).isFile -> ExifInterface(path)
                uri != null && uri.scheme == "content" -> contentResolver.openInputStream(uri)?.use { ExifInterface(it) }
                else -> null
            } ?: return null
            val candidates = listOf(
                parseCaptureDateValue(
                    exif.getAttribute(ExifInterface.TAG_DATETIME_ORIGINAL),
                    exif.getAttribute(ExifInterface.TAG_OFFSET_TIME_ORIGINAL),
                    exif.getAttribute(ExifInterface.TAG_SUBSEC_TIME_ORIGINAL),
                )?.let { it to "EXIF 原始拍摄时间" },
                // XMP original-capture tags outrank generic digitized/file dates.
                queryXmpDate(exif.getAttributeBytes(ExifInterface.TAG_XMP)?.let { String(it, StandardCharsets.UTF_8) }),
                // Some camera/phone containers expose XMP as a string attribute.
                queryXmpDate(exif.getAttribute("Xmp")),
                parseCaptureDateValue(
                    exif.getAttribute(ExifInterface.TAG_DATETIME_DIGITIZED),
                    exif.getAttribute(ExifInterface.TAG_OFFSET_TIME_DIGITIZED),
                )?.let { it to "EXIF 数字化时间" },
                parseCaptureDateValue(
                    exif.getAttribute(ExifInterface.TAG_DATETIME),
                    exif.getAttribute(ExifInterface.TAG_OFFSET_TIME),
                )?.let { it to "EXIF 图像创建时间" },
                parseCaptureDateValue(exif.getAttribute("XPDateTime"))?.let { it to "Windows 图片日期" },
                exif.getGpsDateTime()?.takeIf { it > 0L }?.let { it to "EXIF GPS 日期" },
            )
            candidates.firstOrNull { it != null }
        } catch (_: Exception) { null }
    }

    private fun queryXmpDate(xmp: String?): Pair<Long, String>? {
        if (xmp.isNullOrBlank()) return null
        val fields = listOf(
            "DateTimeOriginal" to "XMP 原始拍摄时间",
            "DateOriginal" to "XMP 原始日期",
            "OriginalDateTime" to "XMP 原始日期时间",
            "DateTaken" to "XMP 拍摄日期",
            "DateAcquired" to "XMP 获取日期",
            "DateCreated" to "XMP 内容创建日期",
            "CreateDate" to "XMP 创建时间",
            "DateTimeDigitized" to "XMP 数字化时间",
            "DigitalCreationDate" to "XMP 数字创建时间",
            "DateTimeCreated" to "XMP 创建日期",
        )
        for ((localName, source) in fields) {
            val escaped = Regex.escape(localName)
            val attribute = Regex("""(?:[A-Za-z_][A-Za-z0-9_.-]*:)?$escaped\s*=\s*['"]([^'"]+)['"]""", RegexOption.IGNORE_CASE)
                .find(xmp)?.groupValues?.getOrNull(1)
            val element = Regex("""<(?:[A-Za-z_][A-Za-z0-9_.-]*:)?$escaped(?:\s+[^>]*)?>([^<]+)</(?:[A-Za-z_][A-Za-z0-9_.-]*:)?$escaped\s*>""", RegexOption.IGNORE_CASE)
                .find(xmp)?.groupValues?.getOrNull(1)
            val raw = attribute ?: element ?: continue
            parseCaptureDateValue(raw)?.let { return it to source }
        }
        return null
    }

    private fun queryMediaMetadataDate(uriText: String?, path: String?): Long? {
        val retriever = MediaMetadataRetriever()
        return try {
            var configured = false
            if (!path.isNullOrBlank()) {
                try { retriever.setDataSource(path); configured = true } catch (_: Exception) { }
            }
            if (!configured && !uriText.isNullOrBlank()) {
                try { retriever.setDataSource(this, Uri.parse(uriText)); configured = true } catch (_: Exception) { }
            }
            if (!configured) return null
            parseCaptureDateValue(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DATE))
        } catch (_: Exception) { null }
        finally { try { retriever.release() } catch (_: Exception) { } }
    }

    private fun mediaUriCandidates(uri: Uri): LinkedHashSet<Uri> {
        val candidates = linkedSetOf(uri)
        try {
            if (DocumentsContract.isDocumentUri(this, uri)) {
                val documentId = DocumentsContract.getDocumentId(uri)
                val parts = documentId.split(":", limit = 2)
                if (parts.size == 2 && parts[0] == "image") {
                    parts[1].toLongOrNull()?.let {
                        candidates.add(ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, it))
                    }
                }
            }
        } catch (_: Exception) { }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try { MediaStore.getMediaUri(this, uri)?.let { candidates.add(it) } } catch (_: Exception) { }
        }
        return candidates
    }

    private fun queryDateTaken(uri: Uri, displayName: String?, sizeBytes: Long?): Long? {
        for (candidate in mediaUriCandidates(uri)) {
            queryMediaStoreColumn(candidate, MediaStore.Images.Media.DATE_TAKEN, 1L)?.let { return it }
        }
        return queryByDisplayName(displayName ?: uri.lastPathSegment, sizeBytes, MediaStore.Images.Media.DATE_TAKEN, 1L)
    }

    private fun queryDateModified(uri: Uri, displayName: String?, sizeBytes: Long?): Long? {
        // DocumentsProvider COLUMN_LAST_MODIFIED is already milliseconds.
        try {
            if (DocumentsContract.isDocumentUri(this, uri)) {
                contentResolver.query(uri, arrayOf(DocumentsContract.Document.COLUMN_LAST_MODIFIED), null, null, null)?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        val index = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED)
                        if (index >= 0 && !cursor.isNull(index)) {
                            cursor.getLong(index).takeIf { it > 0L }?.let { return it }
                        }
                    }
                }
            }
        } catch (_: Exception) { }
        for (candidate in mediaUriCandidates(uri)) {
            queryMediaStoreColumn(candidate, MediaStore.Images.Media.DATE_MODIFIED, 1000L)?.let { return it }
        }
        return queryByDisplayName(displayName ?: uri.lastPathSegment, sizeBytes, MediaStore.Images.Media.DATE_MODIFIED, 1000L)
    }

    private fun queryMediaStoreColumn(uri: Uri, column: String, multiplier: Long): Long? {
        if (uri.scheme != "content") return null
        return try {
            contentResolver.query(uri, arrayOf(column), null, null, null)?.use { cursor ->
                if (!cursor.moveToFirst()) return@use null
                val index = cursor.getColumnIndex(column)
                if (index < 0 || cursor.isNull(index)) return@use null
                val value = cursor.getLong(index)
                if (value <= 0L) null else value * multiplier
            }
        } catch (_: Exception) { null }
    }

    private fun queryByDisplayName(displayName: String?, sizeBytes: Long?, column: String, multiplier: Long): Long? {
        return try {
            val name = displayName?.substringAfterLast('/')?.takeIf { it.isNotBlank() }
                ?: return queryByUniqueSize(sizeBytes, column, multiplier)

            // First require both display name and byte size. This is the safest
            // match when image_picker has copied the original file into cache.
            if (sizeBytes != null && sizeBytes > 0L) {
                querySingleMediaStoreValue(
                    "${MediaStore.Images.Media.DISPLAY_NAME} = ? AND ${MediaStore.Images.Media.SIZE} = ?",
                    arrayOf(name, sizeBytes.toString()), column
                )?.let { return it * multiplier }
            }

            // Some providers normalize/rewrite the picked file and its byte size
            // changes. Use the filename only if it identifies exactly one row.
            querySingleMediaStoreValue(
                "${MediaStore.Images.Media.DISPLAY_NAME} = ?",
                arrayOf(name), column
            )?.let { return it * multiplier }

            // Final conservative fallback: a byte size that identifies exactly
            // one image in the library. Ambiguous matches are intentionally ignored.
            queryByUniqueSize(sizeBytes, column, multiplier)
        } catch (_: Exception) { null }
    }

    private fun querySingleMediaStoreValue(selection: String, args: Array<String>, column: String): Long? {
        return try {
            contentResolver.query(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                arrayOf(column), selection, args,
                "${MediaStore.Images.Media.DATE_ADDED} DESC"
            )?.use { cursor ->
                if (cursor.count != 1 || !cursor.moveToFirst()) return@use null
                val index = cursor.getColumnIndex(column)
                if (index < 0 || cursor.isNull(index)) null
                else cursor.getLong(index).takeIf { it > 0L }
            }
        } catch (_: Exception) { null }
    }

    // image_picker can copy a selected image into the app cache and replace the
    // original filename. As a carefully guarded fallback, use the size only when
    // exactly one MediaStore image has that exact byte count; ambiguous matches
    // are rejected rather than guessing a date from a different photo.
    private fun queryByUniqueSize(sizeBytes: Long?, column: String, multiplier: Long): Long? {
        if (sizeBytes == null || sizeBytes <= 0L) return null
        return try {
            contentResolver.query(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                arrayOf(column),
                "${MediaStore.Images.Media.SIZE} = ?",
                arrayOf(sizeBytes.toString()),
                "${MediaStore.Images.Media.DATE_ADDED} DESC"
            )?.use { cursor ->
                if (cursor.count != 1 || !cursor.moveToFirst()) return@use null
                val index = cursor.getColumnIndex(column)
                if (index < 0 || cursor.isNull(index)) return@use null
                cursor.getLong(index).takeIf { it > 0L }?.times(multiplier)
            }
        } catch (_: Exception) { null }
    }
}
