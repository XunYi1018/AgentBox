package io.github.ccch1mneyyy.dsh_app.runtime

import android.content.Context
import android.os.Process as AndroidProcess
import java.io.File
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
        // 启动前先通过 Unix Socket 通知旧守护优雅退出（利用 SO_PEERCRED，无需二次拉起 su），避免残留孤儿进程
        sendShutdownSignal(bridgeBin)
        socketFile.delete()

        val allowUid = AndroidProcess.myUid()
        val effectiveExecUid = if (execUid == 2000) 2000 else 0
        val args = mutableListOf(
            bridgeBin.canonicalPath,
            "server",
            "--socket", socketFile.canonicalPath,
            "--allow-uid", allowUid.toString(),
            "--exec-uid", effectiveExecUid.toString(),
            "--rootfs", rootfs.canonicalPath,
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
        val pidFile = File("${socketFile.absolutePath}.pid")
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
            append("if [ -r \"/proc/\$p/cmdline\" ]; then ")
            append("c=\$(tr '\\0' ' ' < \"/proc/\$p/cmdline\" 2>/dev/null); ")
            append("case \"\$c\" in *hostbridge*|*su*) kill -TERM \"\$p\" 2>/dev/null ;; esac; ")
            append("fi; done; ")
            append("sleep 0.2; ")
            append("for p in ").append(pidsArg).append("; do ")
            append("if [ -r \"/proc/\$p/cmdline\" ]; then ")
            append("c=\$(tr '\\0' ' ' < \"/proc/\$p/cmdline\" 2>/dev/null); ")
            append("case \"\$c\" in *hostbridge*|*su*) kill -KILL \"\$p\" 2>/dev/null ;; esac; ")
            append("fi; done; ")
            // 同步清理历史上同一 socket 路径的无 pid 文件孤儿 hostbridge
            append("for f in /proc/[0-9]*/cmdline; do ")
            append("c=\$(tr '\\0' ' ' < \"\$f\" 2>/dev/null); ")
            append("case \"\$c\" in *libhostbridge.so*").append(RootChrootLaunch.shellQuote(sockPath)).append("*) ")
            append("op=\${f#/proc/}; op=\${op%/cmdline}; kill -KILL \"\$op\" 2>/dev/null ;; esac; ")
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
    }
}
