package io.github.ccch1mneyyy.dsh_app.runtime

import android.content.Context
import android.os.Process as AndroidProcess
import android.system.Os
import java.io.File
import java.io.RandomAccessFile
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * Android 宿主命令透明直通守护进程管理器：
 * 在 Root 模式下以 su -mm 常驻 libhostbridge.so server，监听绑定到容器内的 Unix Domain Socket，
 * 配合 SO_PEERCRED 仅放行当前 App UID，支持在容器内原生执行 am/pm/cmd/dumpsys/settings/input/su/sudo/host-sh。
 */
class HostExecBridge(
    private val context: Context,
    private val rootfs: File,
    private val execUid: Int = 0,
    private val onLog: (String) -> Unit = {},
) {
    val socketDir: File = File(context.filesDir, "runtime/host-bridge")
    val socketFile: File = File(socketDir, "bridge.sock")
    val pidFile: File = pidFileOf(context)
    val auditFile: File = auditFileOf(context)
    val guardFile: File = guardFileOf(context)

    @Volatile private var process: Process? = null
    @Volatile private var ready = false

    fun start(): Boolean {
        val su = RootChrootLaunch.findSu() ?: return false
        val nativeDir = context.applicationInfo.nativeLibraryDir
        val bridgeBin = File(nativeDir, BRIDGE_LIB)
        val launcherBin = File(nativeDir, RootChrootLaunch.LAUNCHER_LIB)
        if (!bridgeBin.canExecute()) {
            onLog("[agentbox] host bridge binary missing: ${bridgeBin.path}")
            return false
        }
        socketDir.mkdirs()
        auditFile.parentFile?.mkdirs()
        pidFile.parentFile?.mkdirs()
        ensureDefaultGuardFile(context)
        // 启动前先通过 Unix Socket 通知旧守护优雅退出（利用 SO_PEERCRED，无需二次拉起 su），避免残留孤儿进程
        sendShutdownSignal(bridgeBin)
        socketFile.delete()

        val allowUid = AndroidProcess.myUid()
        val effectiveExecUid = if (execUid == 2000) 2000 else 0
        val args = mutableListOf(
            bridgeBin.canonicalPath,
            "server",
            "--socket", socketFile.canonicalPath,
            "--pid-file", pidFile.absolutePath,
            "--allow-uid", allowUid.toString(),
            "--exec-uid", effectiveExecUid.toString(),
            "--rootfs", rootfs.canonicalPath,
            "--audit-file", auditFile.absolutePath,
            "--guard-file", guardFile.absolutePath,
        )
        if (launcherBin.canExecute()) {
            args += listOf("--rootlaunch", launcherBin.canonicalPath)
        }
        val cmd = "exec " + args.joinToString(" ") { RootChrootLaunch.shellQuote(it) }
        val pb = ProcessBuilder(su, "-mm", "-c", cmd).redirectErrorStream(true)
        val p = pb.start()
        process = p

        val latch = CountDownLatch(1)
        thread(name = "agentbox-hostbridge", isDaemon = true) {
            try {
                p.inputStream.bufferedReader().useLines { lines ->
                    lines.forEach { line ->
                        if (line.startsWith("HOSTBRIDGE_READY")) {
                            ready = true
                            latch.countDown()
                        } else if (line.isNotBlank()) {
                            onLog("[hostbridge] $line")
                        }
                    }
                }
            } catch (_: Exception) {
            } finally {
                latch.countDown()
            }
        }

        val ok = latch.await(5, TimeUnit.SECONDS) && ready && p.isAlive
        if (ok) {
            onLog("[agentbox] host command bridge ready (execUid=$effectiveExecUid)")
        } else {
            onLog("[agentbox] host command bridge failed to become ready")
            stop()
        }
        return ok
    }

    fun stop() {
        val p = process
        process = null
        ready = false
        val bridgeBin = File(context.applicationInfo.nativeLibraryDir, BRIDGE_LIB)
        val savedPid = runCatching { pidFile.takeIf { it.isFile }?.readText()?.trim()?.toIntOrNull() }.getOrNull()
        sendShutdownSignal(bridgeBin)
        var exited = p == null || !p.isAlive
        if (p != null && !exited) {
            exited = runCatching { p.waitFor(1200, TimeUnit.MILLISECONDS) }.getOrDefault(false)
        }
        // 在 Android SELinux 强制模式下，App 进程(untrusted_app)无法向 su 域进程发信号，
        // 若 Unix Socket 优雅关闭未生效则通过 su 兜底清理已记录的 hostbridge PID，避免残留孤儿进程。
        if (!exited || pidFile.exists()) {
            killStaleViaRoot(savedPid, p)
            if (p != null && p.isAlive) {
                runCatching { p.destroyForcibly() }
                runCatching { p.waitFor(1000, TimeUnit.MILLISECONDS) }
            }
        }
        if (p != null) {
            runCatching { p.outputStream.close() }
            runCatching { p.inputStream.close() }
            runCatching { p.errorStream.close() }
        }
        runCatching { socketFile.delete() }
        runCatching { pidFile.delete() }
    }

    private fun killStaleViaRoot(savedPid: Int?, proc: Process?) {
        val su = RootChrootLaunch.findSu() ?: return
        val procPid = proc?.let { extractPid(it) }
        val pids = listOfNotNull(savedPid, procPid).filter { it > 1 }.distinct()
        if (pids.isEmpty()) return
        val sockPath = runCatching { socketFile.canonicalPath }.getOrDefault(socketFile.absolutePath)
        val pidsArg = pids.joinToString(" ")
        val script = buildString {
            append("for p in ").append(pidsArg).append("; do ")
            append("if [ \"\$p\" = \"\$\$\" ] || [ \"\$p\" = \"\$PPID\" ]; then continue; fi; ")
            append("if [ -r \"/proc/\$p/cmdline\" ]; then ")
            append("c=\$(tr '\\0' ' ' < \"/proc/\$p/cmdline\" 2>/dev/null); ")
            append("case \"\$c\" in *libhostbridge.so*) kill -TERM \"\$p\" 2>/dev/null ;; esac; ")
            append("fi; done; ")
            append("sleep 0.2; ")
            append("for p in ").append(pidsArg).append("; do ")
            append("if [ \"\$p\" = \"\$\$\" ] || [ \"\$p\" = \"\$PPID\" ]; then continue; fi; ")
            append("if [ -r \"/proc/\$p/cmdline\" ]; then ")
            append("c=\$(tr '\\0' ' ' < \"/proc/\$p/cmdline\" 2>/dev/null); ")
            append("case \"\$c\" in *libhostbridge.so*) kill -KILL \"\$p\" 2>/dev/null ;; esac; ")
            append("fi; done; ")
            // 同步清理历史上同一 socket 路径的无 pid 文件孤儿 hostbridge
            append("for f in /proc/[0-9]*/cmdline; do ")
            append("op=\${f#/proc/}; op=\${op%/cmdline}; ")
            append("if [ \"\$op\" = \"\$\$\" ] || [ \"\$op\" = \"\$PPID\" ]; then continue; fi; ")
            append("c=\$(tr '\\0' ' ' < \"\$f\" 2>/dev/null); ")
            append("case \"\$c\" in *libhostbridge.so*").append(RootChrootLaunch.shellQuote(sockPath)).append("*) ")
            append("kill -KILL \"\$op\" 2>/dev/null ;; esac; ")
            append("done")
        }
        runCatching {
            val killer = ProcessBuilder(su, "-c", script).redirectErrorStream(true).start()
            if (!killer.waitFor(2500, TimeUnit.MILLISECONDS)) killer.destroyForcibly()
        }
    }

    private fun extractPid(p: Process): Int? = runCatching {
        val f = p.javaClass.getDeclaredField("pid")
        f.isAccessible = true
        (f.get(p) as? Number)?.toInt()
    }.getOrNull()

    private fun sendShutdownSignal(bridgeBin: File) {
        if (!bridgeBin.canExecute() || !socketFile.exists()) return
        runCatching {
            val stopProc = ProcessBuilder(
                bridgeBin.canonicalPath,
                "stop",
                "--socket",
                socketFile.canonicalPath,
            ).redirectErrorStream(true).start()
            stopProc.waitFor(2, TimeUnit.SECONDS)
        }
    }

    companion object {
        const val BRIDGE_LIB = "libhostbridge.so"
        const val GUEST_MOUNT_DIR = "/run/agentbox-host"
        const val GUEST_SOCKET_PATH = "$GUEST_MOUNT_DIR/bridge.sock"

        fun pidFileOf(context: Context): File = File(context.filesDir, "runtime/hostbridge.pid")
        fun auditFileOf(context: Context): File = File(context.filesDir, "runtime/host-audit.jsonl")
        fun guardFileOf(context: Context): File = File(context.filesDir, "runtime/host-guard.conf")

        fun ensureDefaultGuardFile(context: Context) {
            val f = guardFileOf(context)
            f.parentFile?.mkdirs()
            if (!f.isFile) {
                runCatching { f.writeText("enabled=1\n") }
            }
            if (f.isFile) {
                runCatching { Os.chmod(f.path, 0x180) } // 0600
            }
        }

        fun readSecurityState(context: Context, limit: Int = 120): Map<String, Any?> {
            ensureDefaultGuardFile(context)
            var guardEnabled = true
            val customRules = mutableListOf<String>()
            runCatching {
                guardFileOf(context).readLines().forEach { raw ->
                    val line = raw.trim()
                    when {
                        line == "enabled=0" -> guardEnabled = false
                        line == "enabled=1" -> guardEnabled = true
                        line.startsWith("deny=") && line.length > 5 -> customRules += line.substring(5)
                    }
                }
            }
            val entries = mutableListOf<Map<String, Any?>>()
            val af = auditFileOf(context)
            if (af.isFile) {
                runCatching {
                    val lines = af.readLines().filter { it.isNotBlank() }
                    for (line in lines.takeLast(limit).asReversed()) {
                        runCatching {
                            val obj = org.json.JSONObject(line)
                            entries += mapOf(
                                "ts" to obj.optLong("ts", 0L),
                                "uid" to obj.optInt("uid", 0),
                                "execUid" to obj.optInt("execUid", 0),
                                "exitCode" to obj.optInt("exitCode", 0),
                                "blocked" to obj.optBoolean("blocked", false),
                                "rule" to obj.optString("rule", ""),
                                "cwd" to obj.optString("cwd", "/"),
                                "cmd" to obj.optString("cmd", ""),
                            )
                        }
                    }
                }
            }
            return mapOf(
                "guardEnabled" to guardEnabled,
                "customDenyRules" to customRules,
                "builtInRules" to listOf(
                    "rm-critical-path (禁止递归删除 /data /system /sdcard 等核心分区)",
                    "dd-raw-block (禁止直接覆写 /dev/block 底层块设备)",
                    "filesystem-format (禁止 mkfs / wipefs / blkdiscard 格式化)",
                    "dangerous-reboot (禁止 reboot bootloader / recovery / edl / wipe_data)",
                    "pm-destructive (禁止 pm uninstall / pm clear / cmd package uninstall)",
                ),
                "entries" to entries,
            )
        }

        fun writeGuardConfig(context: Context, enabled: Boolean, customRules: List<String>) {
            val f = guardFileOf(context)
            f.parentFile?.mkdirs()
            val cleaned = customRules.map { it.replace("\r", "").replace("\n", "").trim() }.filter { it.isNotEmpty() }.take(32)
            val content = buildString {
                append("enabled=").append(if (enabled) "1" else "0").append('\n')
                for (r in cleaned) append("deny=").append(r).append('\n')
            }
            val tmp = File("${f.absolutePath}.tmp")
            try {
                tmp.writeText(content)
                runCatching { Os.chmod(tmp.path, 0x180) } // 0600
                check(tmp.renameTo(f)) { "failed to save host guard config" }
                runCatching { Os.chmod(f.path, 0x180) } // 0600
            } finally {
                if (tmp.exists()) runCatching { tmp.delete() }
            }
        }

        fun clearAudit(context: Context) {
            val af = auditFileOf(context)
            if (!af.isFile) return
            runCatching {
                RandomAccessFile(af, "rw").use { raf ->
                    raf.channel.use { ch ->
                        val lock = ch.lock()
                        try {
                            ch.truncate(0L)
                            ch.force(true)
                        } finally {
                            lock.release()
                        }
                    }
                }
                Os.chmod(af.path, 0x180) // 0600
            }
        }
    }
}
