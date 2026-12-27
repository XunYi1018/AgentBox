package io.github.ccch1mneyyy.dsh_app.runtime

import android.content.Context
import android.net.Uri
import android.os.Environment
import android.provider.OpenableColumns
import android.system.Os
import android.system.OsConstants
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.io.PushbackInputStream
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.zip.GZIPInputStream
import java.util.zip.GZIPOutputStream
import org.tukaani.xz.XZInputStream

/**
 * 容器备份导出（.tar.gz）与自定义 rootfs 导入（支持 .tar.xz / .tar.gz / .tar）。
 * 导入后会自动叠加当前 APK 托管的 host-arm64-v8a.tar.xz（/opt/agent-host 与静态助手），
 * 确保任意自定义 Debian/备份镜像导入后均可立即启动 agent-host。
 */
object ContainerArchiveManager {
    private val EXCLUDED_TOP = setOf("proc", "sys", "dev", "tmp", "run", "sdcard", "storage")
    private const val MAX_USTAR_FILE_SIZE = 1L shl 33 // 8 GiB exclusive (11 octal digits max)
    private const val MIN_IMPORT_SPACE_BYTES = 128L * 1024L * 1024L
    private const val DEFAULT_IMPORT_SPACE_BYTES = 256L * 1024L * 1024L

    /** 脱敏导出时排除的 OAuth 凭据、密钥、环境变量与大体积缓存路径前缀（相对于 rootfs）。 */
    private val SANITIZE_EXCLUDED_PREFIXES = listOf(
        "root/.dsh/.env",
        "root/.dsh/auth",
        "root/.dsh/profiles",
        "root/.dsh-go/migrations-backup",
        "root/.dsh-go/agents/mcp-servers.json",
        "root/.gemini/oauth",
        "root/.gemini/google_accounts",
        "root/.gemini/antigravity-cli/auth",
        "root/.gemini/antigravity-cli/oauth",
        "root/.gemini/antigravity-cli/credentials",
        "root/.gemini/antigravity-cli/tokens",
        "root/.gemini/antigravity-cli/log",
        "root/.gemini/config/mcp_config.json",
        "root/.minimax/auth",
        "root/.minimax/v2/sqlite",
        "root/.pi/agent/auth.json",
        "root/.pi/agent/mcp.json",
        "root/.pi/agent/models.json",
        "root/.claude/.credentials",
        "root/.codex/auth.json",
        "root/.ssh",
        "root/.netrc",
        "root/.git-credentials",
        "root/.npmrc",
        "root/.npm",
        "root/.cache",
        "var/cache/apt",
        "var/lib/apt/lists",
        "var/log",
    )

    private fun isSanitizedExcluded(rel: String): Boolean {
        val norm = rel.trimStart('/')
        return SANITIZE_EXCLUDED_PREFIXES.any { prefix ->
            norm == prefix || norm.startsWith("$prefix/") || norm.startsWith("$prefix.")
        }
    }

    private fun isSymlink(file: File): Boolean = try {
        OsConstants.S_ISLNK(Os.lstat(file.path).st_mode)
    } catch (_: Exception) {
        runCatching { Files.isSymbolicLink(file.toPath()) }.getOrDefault(false)
    }

    private fun checkNoSymlinkAlong(root: File, rel: String) {
        var cur = root
        for (part in rel.split('/').filter { it.isNotEmpty() }) {
            cur = File(cur, part)
            check(!isSymlink(cur)) { "refusing symlink path in rootfs: $rel" }
        }
    }

    private fun queryOpenableMetadata(context: Context, uri: Uri): Pair<String?, Long> = runCatching {
        context.contentResolver.query(
            uri,
            arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
            null,
            null,
            null,
        )?.use { c ->
            if (!c.moveToFirst()) return@use null to -1L
            val nameIdx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
            val sizeIdx = c.getColumnIndex(OpenableColumns.SIZE)
            val name = if (nameIdx >= 0 && !c.isNull(nameIdx)) c.getString(nameIdx) else null
            val size = if (sizeIdx >= 0 && !c.isNull(sizeIdx)) c.getLong(sizeIdx) else -1L
            name to size
        } ?: (null to -1L)
    }.getOrDefault(null to -1L)

    private fun openDecodedTar(raw: InputStream, nameHint: String): InputStream {
        val pb = PushbackInputStream(raw.buffered(1 shl 16), 8)
        val magic = ByteArray(6)
        var read = 0
        while (read < magic.size) {
            val n = pb.read(magic, read, magic.size - read)
            if (n < 0) break
            read += n
        }
        if (read > 0) pb.unread(magic, 0, read)
        val isGzip = read >= 2 &&
            (magic[0].toInt() and 0xFF) == 0x1F &&
            (magic[1].toInt() and 0xFF) == 0x8B
        val isXz = read >= 6 &&
            (magic[0].toInt() and 0xFF) == 0xFD &&
            magic[1] == 0x37.toByte() &&
            magic[2] == 0x7A.toByte() &&
            magic[3] == 0x58.toByte() &&
            magic[4] == 0x5A.toByte() &&
            magic[5] == 0x00.toByte()
        val lower = nameHint.lowercase(Locale.US)
        return when {
            isGzip -> GZIPInputStream(pb, 1 shl 16)
            isXz -> XZInputStream(pb)
            lower.endsWith(".gz") || lower.endsWith(".tgz") -> GZIPInputStream(pb, 1 shl 16)
            lower.endsWith(".xz") -> XZInputStream(pb)
            else -> pb
        }
    }

    /** 将整个容器 rootfs 导出为标准 POSIX USTAR .tar.gz 备份文件（默认写入 Download/AgentBox/）。 */
    fun exportToFile(
        context: Context,
        rootfs: File,
        destPath: String? = null,
        sanitize: Boolean = false,
        onLog: (String) -> Unit = {},
    ): Map<String, Any?> {
        check(rootfs.isDirectory) { "container rootfs does not exist" }
        val target = if (!destPath.isNullOrBlank()) {
            File(destPath).also { it.parentFile?.mkdirs() }
        } else {
            val downloads = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
            val dir = File(downloads, "AgentBox").apply { mkdirs() }
            val stamp = SimpleDateFormat("yyyyMMdd-HHmmss", Locale.US).format(Date())
            val suffix = if (sanitize) "-sanitized" else ""
            File(dir, "agentbox-container-$stamp$suffix.tar.gz")
        }
        onLog("[agentbox] exporting container (sanitize=$sanitize) to ${target.absolutePath}")
        var entries = 0
        val part = File("${target.absolutePath}.part")
        try {
            FileOutputStream(part).use { fos ->
                runCatching { Os.chmod(part.path, 0x180) } // 0600 when filesystem supports POSIX perms
                GZIPOutputStream(BufferedOutputStream(fos, 1 shl 16)).use { gz ->
                    entries = writeTarTree(rootfs, "", gz, sanitize, onLog)
                    gz.write(ByteArray(1024)) // tar EOF 两个 512B 零块
                }
            }
            if (target.exists()) target.delete()
            check(part.renameTo(target)) { "failed to finalize exported archive" }
            runCatching { Os.chmod(target.path, 0x180) } // 0600 when supported
        } catch (e: Throwable) {
            runCatching { part.delete() }
            throw e
        }
        onLog("[agentbox] export complete: $entries entries, ${target.length()} bytes")
        return mapOf(
            "path" to target.absolutePath,
            "bytes" to target.length(),
            "entries" to entries,
            "sanitized" to sanitize,
        )
    }

    /** 从本地文件路径或 SAF Content URI 导入自定义 rootfs，并叠加当前 APK 的 agent-host 引擎层。 */
    fun importFromPathOrUri(
        context: Context,
        installer: RuntimeInstaller,
        manifest: RuntimeManifest,
        source: String,
        onLog: (String) -> Unit = {},
    ): Map<String, Any?> {
        val baseDir = installer.baseDir
        baseDir.mkdirs()
        val staging = File(baseDir, "staging")
        staging.deleteRecursivelySafely()

        val nameHint: String
        val archiveBytes: Long
        if (source.startsWith("content://")) {
            val uri = Uri.parse(source)
            val (displayName, size) = queryOpenableMetadata(context, uri)
            nameHint = displayName ?: uri.lastPathSegment ?: "rootfs.tar.gz"
            archiveBytes = size
        } else {
            val file = File(source)
            require(file.isFile) { "archive file not found: $source" }
            nameHint = file.name
            archiveBytes = file.length()
        }

        val requiredBytes = if (archiveBytes > 0L) {
            maxOf(minOf(archiveBytes, Long.MAX_VALUE / 2L) * 2L, MIN_IMPORT_SPACE_BYTES)
        } else {
            DEFAULT_IMPORT_SPACE_BYTES
        }
        val freeBytes = baseDir.usableSpace
        check(freeBytes >= requiredBytes) {
            "insufficient storage space for import: need ${requiredBytes / (1024 * 1024)} MB, free ${freeBytes / (1024 * 1024)} MB"
        }

        staging.mkdirs()
        try {
            onLog("[agentbox] importing custom rootfs from $source")
            if (source.startsWith("content://")) {
                val uri = Uri.parse(source)
                val stream = context.contentResolver.openInputStream(uri)
                    ?: throw IllegalStateException("cannot open selected file URI")
                stream.use { input ->
                    val decoded = openDecodedTar(input, nameHint)
                    TarExtractor(staging, cleanTarget = true, onProgress = {}).extractDecoded(decoded)
                }
            } else {
                val file = File(source)
                FileInputStream(file).use { input ->
                    val decoded = openDecodedTar(input, nameHint)
                    TarExtractor(staging, cleanTarget = true, onProgress = {}).extractDecoded(decoded)
                }
            }

            val hasShell = File(staging, "bin/sh").exists() || File(staging, "usr/bin/sh").exists()
            check(hasShell) { "invalid rootfs archive: missing /bin/sh" }

            // Refuse symlink redirects before overlaying managed agent-host files or chmod/setWritable.
            for (rel in listOf("opt/agent-host", "opt/agentbox/bin", "tmp", "root")) {
                checkNoSymlinkAlong(staging, rel)
            }

            // 叠加当前 APK 托管的 agent-host 层，确保导入后可直接启动管理台
            val hostLayer = manifest.archives.lastOrNull()
            if (hostLayer != null && manifest.isSlimSchema) {
                onLog("[agentbox] overlaying managed agent-host layer (${hostLayer.asset})")
                val assetPath = "${RuntimeManifest.ASSET_DIR}/${hostLayer.asset}"
                context.assets.open(assetPath).use { raw ->
                    TarExtractor(staging, cleanTarget = false, onProgress = {}).extract(raw, hostLayer.asset)
                }
            }

            listOf("root", "root/workspace", "tmp", "dev", "proc", "sys", "run/agentbox-host", "sdcard", "storage", "var/lib/dsh-app/empty", "var/lib/dsh-app/shm")
                .forEach { rel ->
                    checkNoSymlinkAlong(staging, rel)
                    File(staging, rel).mkdirs()
                }
            checkNoSymlinkAlong(staging, "tmp")
            File(staging, "tmp").setWritable(true, false)

            val rootfs = installer.rootfs
            val retired = File(baseDir, "rootfs.old")
            retired.deleteRecursivelySafely()
            val hadOldRootfs = rootfs.exists() || isSymlink(rootfs)
            if (hadOldRootfs && !rootfs.renameTo(retired)) {
                throw IllegalStateException("failed to move existing rootfs aside for import")
            }
            if (!staging.renameTo(rootfs)) {
                if (hadOldRootfs) {
                    val rolledBack = retired.renameTo(rootfs)
                    check(rolledBack) { "failed to activate imported rootfs and rollback failed" }
                }
                throw IllegalStateException("failed to activate imported rootfs")
            }
            syncFilesystems()
            publishRuntimeVersion(baseDir, manifest.runtimeVersion, ::syncDirectory)
            retired.deleteRecursivelySafely()
            onLog("[agentbox] custom rootfs imported and activated")
            return mapOf("ok" to true, "version" to manifest.runtimeVersion)
        } catch (e: Throwable) {
            staging.deleteRecursivelySafely()
            throw e
        }
    }

    private fun writeTarTree(
        dir: File,
        prefix: String,
        out: OutputStream,
        sanitize: Boolean,
        onLog: (String) -> Unit,
    ): Int {
        var count = 0
        val children = dir.listFiles()?.sortedBy { it.name } ?: return 0
        for (child in children) {
            val rel = if (prefix.isEmpty()) child.name else "$prefix/${child.name}"
            if (prefix.isEmpty() && child.name in EXCLUDED_TOP) continue
            if (sanitize && isSanitizedExcluded(rel)) continue
            val st = try { Os.lstat(child.path) } catch (_: Exception) { continue }
            val mode = st.st_mode and 0x0FFF
            when {
                OsConstants.S_ISLNK(st.st_mode) -> {
                    val target = try { Os.readlink(child.path) } catch (_: Exception) { continue }
                    writeTarHeader(out, rel, mode, 0L, st.st_mtime, '2'.code.toByte(), target)
                    count++
                }
                OsConstants.S_ISDIR(st.st_mode) -> {
                    writeTarHeader(out, "$rel/", mode, 0L, st.st_mtime, '5'.code.toByte(), "")
                    count++
                    count += writeTarTree(child, rel, out, sanitize, onLog)
                }
                OsConstants.S_ISREG(st.st_mode) -> {
                    val size = st.st_size
                    if (size < 0L || size >= MAX_USTAR_FILE_SIZE) {
                        onLog("[agentbox] skipping file >= 8 GiB during export: $rel")
                        continue
                    }
                    // Open before writing the header so unreadable files are skipped without corrupting the tar stream.
                    val fis = try {
                        FileInputStream(child)
                    } catch (e: Exception) {
                        onLog("[agentbox] skipping unreadable file during export: $rel (${e.message})")
                        continue
                    }
                    fis.use { stream ->
                        writeTarHeader(out, rel, mode, size, st.st_mtime, '0'.code.toByte(), "")
                        val buf = ByteArray(1 shl 16)
                        var remaining = size
                        while (remaining > 0) {
                            val r = stream.read(buf, 0, minOf(buf.size.toLong(), remaining).toInt())
                            if (r <= 0) break
                            out.write(buf, 0, r)
                            remaining -= r
                        }
                        if (remaining > 0) {
                            val zeros = ByteArray(1 shl 16)
                            while (remaining > 0) {
                                val chunk = minOf(zeros.size.toLong(), remaining).toInt()
                                out.write(zeros, 0, chunk)
                                remaining -= chunk
                            }
                        }
                        val pad = (512 - (size % 512)) % 512
                        if (pad > 0) out.write(ByteArray(pad.toInt()))
                        count++
                    }
                }
            }
        }
        return count
    }

    private fun writeTarHeader(
        out: OutputStream,
        rawName: String,
        mode: Int,
        size: Long,
        mtime: Long,
        typeFlag: Byte,
        linkName: String,
    ) {
        val nameBytes = rawName.toByteArray(StandardCharsets.UTF_8)
        val linkBytes = linkName.toByteArray(StandardCharsets.UTF_8)
        if (nameBytes.size > 100) {
            writeGnuLongEntry(out, 'L'.code.toByte(), nameBytes)
        }
        if (linkBytes.size > 100) {
            writeGnuLongEntry(out, 'K'.code.toByte(), linkBytes)
        }
        val hdr = ByteArray(512)
        System.arraycopy(nameBytes, 0, hdr, 0, minOf(nameBytes.size, 100))
        putOctal(hdr, 100, 8, mode.toLong())
        putOctal(hdr, 108, 8, 0L)
        putOctal(hdr, 116, 8, 0L)
        putOctal(hdr, 124, 12, size)
        putOctal(hdr, 136, 12, mtime.coerceAtLeast(0L))
        for (i in 148 until 156) hdr[i] = ' '.code.toByte()
        hdr[156] = typeFlag
        System.arraycopy(linkBytes, 0, hdr, 157, minOf(linkBytes.size, 100))
        "ustar\u000000".toByteArray(StandardCharsets.US_ASCII).copyInto(hdr, 257)
        var sum = 0
        for (b in hdr) sum += b.toInt() and 0xFF
        putOctal(hdr, 148, 7, sum.toLong())
        hdr[155] = ' '.code.toByte()
        out.write(hdr)
    }

    private fun writeGnuLongEntry(out: OutputStream, typeFlag: Byte, data: ByteArray) {
        val withNull = ByteArray(data.size + 1)
        System.arraycopy(data, 0, withNull, 0, data.size)
        val hdr = ByteArray(512)
        "././@LongLink".toByteArray(StandardCharsets.US_ASCII).copyInto(hdr, 0)
        putOctal(hdr, 100, 8, 0x1A4)
        putOctal(hdr, 108, 8, 0L)
        putOctal(hdr, 116, 8, 0L)
        putOctal(hdr, 124, 12, withNull.size.toLong())
        putOctal(hdr, 136, 12, 0L)
        for (i in 148 until 156) hdr[i] = ' '.code.toByte()
        hdr[156] = typeFlag
        "ustar  \u0000".toByteArray(StandardCharsets.US_ASCII).copyInto(hdr, 257)
        var sum = 0
        for (b in hdr) sum += b.toInt() and 0xFF
        putOctal(hdr, 148, 7, sum.toLong())
        hdr[155] = ' '.code.toByte()
        out.write(hdr)
        out.write(withNull)
        val pad = (512 - (withNull.size % 512)) % 512
        if (pad > 0) out.write(ByteArray(pad))
    }

    private fun putOctal(buf: ByteArray, offset: Int, width: Int, value: Long) {
        require(value >= 0L) { "negative octal tar field: $value" }
        val text = java.lang.Long.toOctalString(value).padStart(width - 1, '0').takeLast(width - 1)
        val bytes = text.toByteArray(StandardCharsets.US_ASCII)
        System.arraycopy(bytes, 0, buf, offset, bytes.size)
        buf[offset + width - 1] = 0
    }
}
