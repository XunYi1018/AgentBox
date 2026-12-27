package io.github.ccch1mneyyy.dsh_app.runtime

import android.content.Context
import android.os.Process as AndroidProcess
import java.io.File
import java.util.concurrent.TimeUnit

/**
 * Root 模式原生 chroot 启动器：
 * 通过 su -mm 拉起随包携带的微型 C 二进制 librootlaunch.so，在进程私有 mount namespace
 * (unshare(CLONE_NEWNS) + MS_PRIVATE) 中完成原生绑定挂载、chroot 并降权为 App 自身 UID 运行，
 * 零 ptrace/SIGSYS 虚拟化损耗、退出由内核自动卸载零残留、免 Root ↔ Root 文件权限无缝互通。
 */
object RootChrootLaunch {
    const val LAUNCHER_LIB = "librootlaunch.so"

    data class Plan(
        val argv: List<String>,
        val environment: Map<String, String>,
        val cwd: File,
        val redactedArgv: List<String> = argv,
    )

    /** 检查当前设备是否可无阻塞获得 Root（KernelSU / SukiSU / Magisk / APatch）。 */
    fun probeRoot(): Boolean {
        val su = findSu() ?: return false
        return try {
            val proc = ProcessBuilder(su, "-c", "id -u").redirectErrorStream(true).start()
            val finished = proc.waitFor(4, TimeUnit.SECONDS)
            if (!finished) {
                proc.destroyForcibly()
                return false
            }
            val out = proc.inputStream.bufferedReader().readText().trim()
            proc.exitValue() == 0 && out == "0"
        } catch (_: Exception) {
            false
        }
    }

    fun findSu(): String? {
        val candidates = listOf(
            "/system/bin/su",
            "/system/xbin/su",
            "/sbin/su",
            "/su/bin/su",
            "/vendor/bin/su",
            "/data/adb/ksu/bin/su",
            "/data/adb/ap/bin/su",
        )
        candidates.firstOrNull { File(it).canExecute() }?.let { return it }
        return try {
            val p = ProcessBuilder("/system/bin/sh", "-c", "command -v su").redirectErrorStream(true).start()
            if (!p.waitFor(2, TimeUnit.SECONDS)) {
                p.destroyForcibly()
                return null
            }
            val found = p.inputStream.bufferedReader().readText().trim()
            if (p.exitValue() == 0 && found.startsWith("/") && File(found).canExecute()) found else null
        } catch (_: Exception) {
            null
        }
    }

    fun unavailable(nativeLibraryDir: String): String? = when {
        !File(nativeLibraryDir, LAUNCHER_LIB).canExecute() -> "rootLauncherMissing"
        findSu() == null -> "suNotFound"
        else -> null
    }

    /** 读取当前 App 进程的附加组并确保包含 AID_INET(3003) 与常用存储组。 */
    fun currentGroupsCsv(): String {
        val groups = linkedSetOf(3003, 3004, 1028, 1015, 9997)
        runCatching {
            val status = File("/proc/self/status").readText()
            val line = status.lineSequence().firstOrNull { it.startsWith("Groups:") }
            line?.substringAfter(':')?.trim()?.split(Regex("\\s+"))
                ?.mapNotNull { it.toIntOrNull() }
                ?.forEach { groups += it }
        }
        return groups.joinToString(",")
    }

    fun prepare(
        context: Context,
        rootfs: File,
        port: Int,
        guestEnv: Map<String, String>,
        extraBinds: List<String>,
        hostBridgeDir: File?,
    ): Plan {
        val su = findSu() ?: throw IllegalStateException("root: su binary not found")
        val nativeDir = context.applicationInfo.nativeLibraryDir
        val launcher = File(nativeDir, LAUNCHER_LIB).canonicalPath
        require(File(launcher).canExecute()) { "root: $LAUNCHER_LIB missing" }

        val rootPath = rootfs.canonicalPath
        val uid = AndroidProcess.myUid()
        val groupsCsv = currentGroupsCsv()

        val inner = mutableListOf(
            launcher,
            "--rootfs", rootPath,
            "--uid", uid.toString(),
            "--gid", uid.toString(),
            "--groups", groupsCsv,
            "--cwd", "/root",
        )

        val seenGuests = linkedSetOf<String>()
        fun addBind(host: String, guest: String) {
            if (seenGuests.add(guest) && File(host).exists()) {
                inner += listOf("--bind", "$host:$guest")
            }
        }
        // 挂载宿主直通 Socket 目录（仅当宿主桥已就绪时）
        if (hostBridgeDir != null) {
            addBind(hostBridgeDir.canonicalPath, HostExecBridge.GUEST_MOUNT_DIR)
        }
        // Root 模式下允许访问 /sdcard 以便像 Termux 一样直接读写手机文件
        addBind("/storage/emulated/0", "/sdcard")
        addBind("/storage", "/storage")
        for (spec in extraBinds) {
            val parts = spec.split(':')
            val host = parts[0]
            val guest = parts.getOrElse(1) { host }
            if (host.startsWith("/") && guest.startsWith("/")) addBind(host, guest)
        }

        val mergedEnv = linkedMapOf(
            "HOME" to "/root",
            "TERM" to "xterm-256color",
            "LANG" to "C.UTF-8",
            "LC_ALL" to "C.UTF-8",
            "TMPDIR" to "/tmp",
            "PATH" to "/usr/local/bin:/opt/node/bin:/opt/agentbox/shims:/usr/sbin:/usr/bin:/sbin:/bin",
            "SSL_CERT_FILE" to "/etc/ssl/certs/ca-certificates.crt",
            "NODE_EXTRA_CA_CERTS" to "/etc/ssl/certs/ca-certificates.crt",
            "AGENTBOX_HOST_SOCKET" to HostExecBridge.GUEST_SOCKET_PATH,
            "AGENTBOX_PTY_HELPER" to "/opt/agentbox/bin/pty-helper",
            "AGENTBOX_ROOT_MODE" to "1",
            "npm_config_registry" to "https://registry.npmmirror.com",
            "npm_config_prefix" to "/usr/local",
            "npm_config_dangerously_allow_all_scripts" to "true",
            "DSH_GO_RUNTIME_ROOT" to rootPath,
        )
        for ((k, v) in guestEnv) {
            // 不透传 PRoot 专属 DNS preload（Root 原生 chroot 下 glibc DNS 直接工作）
            if (k == "NODE_OPTIONS" && v.contains("proot-dns.mjs")) continue
            mergedEnv[k] = v
        }
        for ((k, v) in mergedEnv) {
            inner += listOf("--env", "$k=$v")
        }

        inner += listOf("--", "/bin/sh", "/opt/agent-host/boot.sh", port.toString())

        val cmdLine = "exec " + inner.joinToString(" ") { shellQuote(it) }
        val redactedInner = inner.mapIndexed { i, arg ->
            if (i > 0 && inner[i - 1] == "--env") {
                val eq = arg.indexOf('=')
                if (eq > 0 && SECRET_KEY.containsMatchIn(arg.substring(0, eq))) "${arg.substring(0, eq)}=***" else arg
            } else arg
        }
        val redactedCmdLine = "exec " + redactedInner.joinToString(" ") { shellQuote(it) }
        // su -mm 确保在全局 mount namespace 中启动，再由 librootlaunch.so 自己 unshare(CLONE_NEWNS)
        val suArgv = listOf(su, "-mm", "-c", cmdLine)
        return Plan(
            argv = suArgv,
            environment = mapOf(
                "PATH" to "/system/bin:/system/xbin:/sbin:/data/adb/ksu/bin",
                "ANDROID_ROOT" to (System.getenv("ANDROID_ROOT") ?: "/system"),
                "ANDROID_DATA" to (System.getenv("ANDROID_DATA") ?: "/data"),
            ),
            cwd = context.filesDir,
            redactedArgv = listOf(su, "-mm", "-c", redactedCmdLine),
        )
    }

    private val SECRET_KEY = Regex("(?i)(key|token|secret|password)")
    private val QUOTED_ENV_VALUE = Regex("""'--env'\s+'([^=']+)=((?:[^']|'\\'')*)'""")

    internal fun redactShellCommand(cmd: String): String =
        QUOTED_ENV_VALUE.replace(cmd) { match ->
            val key = match.groupValues[1]
            if (SECRET_KEY.containsMatchIn(key)) "'--env' '$key=***'" else match.value
        }

    internal fun shellQuote(s: String): String = "'" + s.replace("'", "'\\''") + "'"
}
