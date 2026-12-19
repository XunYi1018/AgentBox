package io.github.ccch1mneyyy.dsh_app.runtime

import android.content.Context
import android.net.Uri
import android.os.Environment
import android.system.Os
import android.system.OsConstants
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.OutputStream
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.LinkOption
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.zip.GZIPOutputStream

/**
 * 容器备份导出（.tar.gz）与自定义 rootfs 导入（支持 .tar.xz / .tar.gz / .tar）。
 * 导入后会自动叠加当前 APK 托管的 host-arm64-v8a.tar.xz（/opt/agent-host 与静态助手），
 * 确保任意自定义 Debian/备份镜像导入后均可立即启动 agent-host。
 */
object ContainerArchiveManager {
    private val EXCLUDED_TOP = setOf("proc", "sys", "dev", "tmp", "run", "sdcard", "storage")

    /** 脱敏导出时排除的 OAuth 凭据、密钥、环境变量与大体积缓存路径前缀（相对于 rootfs）。 */
    private val SANITIZE_EXCLUDED_PREFIXES = listOf(
        "root/.dsh/.env",
        "root/.dsh/auth",
        "root/.gemini/oauth",
        "root/.gemini/google_accounts",
        "root/.gemini/antigravity-cli/auth",
        "root/.gemini/antigravity-cli/oauth",
        "root/.gemini/antigravity-cli/credentials",
        "root/.gemini/antigravity-cli/tokens",
        "root/.gemini/antigravity-cli/log",
        "root/.minimax/auth",
        "root/.minimax/v2/sqlite",
        "root/.pi/agent/auth.json",
        "root/.claude/.credentials",
        "root/.codex/auth.json",
        "root/.dsh-go/agents/mcp-servers.json",
        "root/.gemini/config/mcp_config.json",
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
                GZIPOutputStream(BufferedOutputStream(fos, 1 shl 16)).use { gz ->
                    entries = writeTarTree(rootfs, "", gz, sanitize)
                    gz.write(ByteArray(1024)) // tar EOF 两个 512B 零块
                }
            }
            if (target.exists()) target.delete()
            check(part.renameTo(target)) { "failed to finalize exported archive" }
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
        val staging = File(baseDir, "staging")
        staging.deleteRecursivelySafely()
        staging.mkdirs()

        val nameHint: String
        onLog("[agentbox] importing custom rootfs from $source")
        if (source.startsWith("content://")) {
            val uri = Uri.parse(source)
            nameHint = uri.lastPathSegment ?: "rootfs.tar.gz"
            val stream = context.contentResolver.openInputStream(uri)
                ?: throw IllegalStateException("cannot open selected file URI")
            stream.use { input ->
                TarExtractor(staging, cleanTarget = true, onProgress = {}).extract(input, nameHint)
            }
        } else {
            val file = File(source)
            require(file.isFile) { "archive file not found: $source" }
            nameHint = file.name
            FileInputStream(file).use { input ->
                TarExtractor(staging, cleanTarget = true, onProgress = {}).extract(input, nameHint)
            }
        }

        val hasShell = File(staging, "bin/sh").exists() || File(staging, "usr/bin/sh").exists()
        check(hasShell) { "invalid rootfs archive: missing /bin/sh" }

        // 叠加当前 APK 托管的 agent-host 层，确保导入后可直接启动管理台
        val hostLayer = manifest.archives.lastOrNull()
        if (hostLayer != null && manifest.isSlimSchema) {
            onLog("[agentbox] overlaying managed agent-host layer (${hostLayer.asset})")
            val assetPath = "${RuntimeManifest.ASSET_DIR}/${hostLayer.asset}"
            context.assets.open(assetPath).use { raw ->
                TarExtractor(staging, cleanTarget = false, onProgress = {}).extract(raw, hostLayer.asset)
            }
        }

        listOf("root", "root/workspace", "tmp", "dev", "proc", "sys", "run/agentbox-host", "sdcard", "var/lib/dsh-app/empty", "var/lib/dsh-app/shm")
            .forEach { File(staging, it).mkdirs() }
        File(staging, "tmp").setWritable(true, false)

        val rootfs = installer.rootfs
        val retired = File(baseDir, "rootfs.old")
        retired.deleteRecursivelySafely()
        if (rootfs.exists() && !rootfs.renameTo(retired)) rootfs.deleteRecursivelySafely()
        check(staging.renameTo(rootfs)) { "failed to activate imported rootfs" }
        syncFilesystems()
        publishRuntimeVersion(baseDir, manifest.runtimeVersion, ::syncDirectory)
        retired.deleteRecursivelySafely()
        onLog("[agentbox] custom rootfs imported and activated")
        return mapOf("ok" to true, "version" to manifest.runtimeVersion)
    }

    private fun writeTarTree(dir: File, prefix: String, out: OutputStream, sanitize: Boolean): Int {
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
                    count += writeTarTree(child, rel, out, sanitize)
                }
                OsConstants.S_ISREG(st.st_mode) -> {
                    val size = st.st_size
                    writeTarHeader(out, rel, mode, size, st.st_mtime, '0'.code.toByte(), "")
                    FileInputStream(child).use { fis ->
                        val buf = ByteArray(1 shl 16)
                        var remaining = size
                        while (remaining > 0) {
                            val r = fis.read(buf, 0, minOf(buf.size.toLong(), remaining).toInt())
                            if (r <= 0) break
                            out.write(buf, 0, r)
                            remaining -= r
                        }
                        if (remaining > 0) out.write(ByteArray(remaining.toInt()))
                    }
                    val pad = (512 - (size % 512)) % 512
                    if (pad > 0) out.write(ByteArray(pad.toInt()))
                    count++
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
        val text = java.lang.Long.toOctalString(value).padStart(width - 1, '0').takeLast(width - 1)
        val bytes = text.toByteArray(StandardCharsets.US_ASCII)
        System.arraycopy(bytes, 0, buf, offset, bytes.size)
        buf[offset + width - 1] = 0
    }
}
