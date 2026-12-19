package io.github.ccch1mneyyy.dsh_app.runtime

import android.Manifest
import android.content.ComponentName
import android.content.Context
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import io.github.ccch1mneyyy.dsh_app.phone.a11y.PhoneA11yService
import io.github.ccch1mneyyy.dsh_app.phone.background.shizukuUnbind
import io.github.ccch1mneyyy.dsh_app.phone.shell.AndroidShellService
import io.github.ccch1mneyyy.dsh_app.phone.shell.IAndroidShell
import io.github.ccch1mneyyy.dsh_app.phone.shell.ShellLink
import rikka.shizuku.Shizuku
import rikka.sui.Sui
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * 一键特权授权管理器：
 * 支持通过 Root (`su`) 或 Shizuku (Binder + AndroidShellService) 一次性为 AgentBox 授予
 * 文件访问、通知、电池优化白名单、后台运行、悬浮窗、受限制设置、麦克风、相机、使用情况、
 * 定位/日历/安全设置、小米后台弹出与自启动，以及可选的无障碍服务（安全追加，不覆盖已有服务）。
 */
object PrivilegedGrantManager {
    private const val SHIZUKU_PERMISSION_CODE = 4688
    private const val SHIZUKU_GRANT_TAG = "agentbox.priv-grant"
    private val main = Handler(Looper.getMainLooper())
    private val suiInitialized = AtomicBoolean(false)

    private fun ensureSui(context: Context) {
        if (suiInitialized.compareAndSet(false, true)) {
            runCatching { Sui.init(context.packageName) }
        }
    }

    private fun isShizukuInstalled(context: Context): Boolean {
        ensureSui(context)
        if (runCatching { Sui.isSui() }.getOrDefault(false)) return true
        return runCatching {
            context.packageManager.getApplicationInfo("moe.shizuku.privileged.api", 0)
            true
        }.getOrDefault(false)
    }

    private fun isShizukuRunning(): Boolean =
        runCatching { Shizuku.getBinder()?.isBinderAlive == true }.getOrDefault(false)

    private fun isShizukuGranted(): Boolean =
        runCatching {
            isShizukuRunning() && Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED
        }.getOrDefault(false)

    private fun shizukuUid(): Int? =
        if (!isShizukuRunning()) null else runCatching { Shizuku.getUid() }.getOrNull()

    /** 查询 Root 与 Shizuku 通道当前可用性（须在后台线程调用）。 */
    fun status(context: Context): Map<String, Any?> {
        val app = context.applicationContext
        ensureSui(app)
        val suPath = RootChrootLaunch.findSu()
        val rootAvailable = suPath != null && RootChrootLaunch.probeRoot()
        val shizukuInstalled = isShizukuInstalled(app)
        val shizukuRunning = isShizukuRunning()
        val shizukuGranted = isShizukuGranted()
        val vendor = VendorSettings.vendorOf(Build.MANUFACTURER, Build.BRAND)
        return mapOf(
            "rootAvailable" to rootAvailable,
            "rootSuPath" to suPath,
            "shizukuInstalled" to shizukuInstalled,
            "shizukuRunning" to shizukuRunning,
            "shizukuGranted" to shizukuGranted,
            "shizukuUid" to shizukuUid(),
            "vendor" to vendor,
            "sdkInt" to Build.VERSION.SDK_INT,
        )
    }

    /** 触发 Shizuku 运行时授权弹窗并等待用户响应（须在后台线程调用）。 */
    fun requestShizukuPermission(context: Context): Map<String, Any?> {
        val app = context.applicationContext
        ensureSui(app)
        if (!isShizukuRunning()) {
            return mapOf(
                "ok" to false,
                "granted" to false,
                "reason" to if (isShizukuInstalled(app)) "shizukuStopped" else "shizukuMissing",
            )
        }
        if (isShizukuGranted()) {
            return mapOf("ok" to true, "granted" to true, "reason" to null)
        }
        val latch = CountDownLatch(1)
        var grantedResult = false
        val listener = Shizuku.OnRequestPermissionResultListener { code, grantResult ->
            if (code == SHIZUKU_PERMISSION_CODE) {
                grantedResult = grantResult == PackageManager.PERMISSION_GRANTED
                latch.countDown()
            }
        }
        return try {
            Shizuku.addRequestPermissionResultListener(listener)
            main.post {
                runCatching { Shizuku.requestPermission(SHIZUKU_PERMISSION_CODE) }
                    .onFailure { latch.countDown() }
            }
            val answered = latch.await(25, TimeUnit.SECONDS)
            val nowGranted = grantedResult || isShizukuGranted()
            mapOf(
                "ok" to true,
                "granted" to nowGranted,
                "reason" to when {
                    nowGranted -> null
                    !answered -> "timeout"
                    else -> "denied"
                },
            )
        } catch (e: Exception) {
            mapOf("ok" to false, "granted" to false, "reason" to (e.message ?: "shizukuError"))
        } finally {
            runCatching { Shizuku.removeRequestPermissionResultListener(listener) }
        }
    }

    private data class GrantStep(
        val id: String,
        val title: String,
        val command: String,
        val verify: ((Context) -> Boolean?)? = null,
    )

    private fun buildSteps(context: Context, includeAccessibility: Boolean): List<GrantStep> {
        val pkg = context.packageName
        val qPkg = RootChrootLaunch.shellQuote(pkg)
        val vendor = VendorSettings.vendorOf(Build.MANUFACTURER, Build.BRAND)
        val a11yComp = ComponentName(context, PhoneA11yService::class.java).flattenToString()
        val qA11y = RootChrootLaunch.shellQuote(a11yComp)

        val steps = mutableListOf<GrantStep>()
        steps += GrantStep(
            id = "storage",
            title = "读写手机文件（所有文件访问）",
            command = "cmd appops set $qPkg MANAGE_EXTERNAL_STORAGE allow 2>/dev/null; " +
                "pm grant $qPkg android.permission.READ_EXTERNAL_STORAGE 2>/dev/null; " +
                "pm grant $qPkg android.permission.WRITE_EXTERNAL_STORAGE 2>/dev/null; true",
            verify = { ctx -> PhoneStorage.isGranted(ctx) },
        )
        steps += GrantStep(
            id = "notifications",
            title = "通知权限",
            command = "pm grant $qPkg android.permission.POST_NOTIFICATIONS 2>/dev/null; " +
                "cmd appops set $qPkg POST_NOTIFICATION allow 2>/dev/null; " +
                "cmd notification set_notifications_enabled_for_package $qPkg true 2>/dev/null; true",
            verify = { ctx ->
                val runtimeOk = Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
                    ContextCompat.checkSelfPermission(ctx, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
                runtimeOk && NotificationManagerCompat.from(ctx).areNotificationsEnabled()
            },
        )
        steps += GrantStep(
            id = "battery",
            title = "忽略电池优化（后台保活白名单）",
            command = "dumpsys deviceidle whitelist +$qPkg",
            verify = { ctx ->
                val pm = ctx.getSystemService(Context.POWER_SERVICE) as PowerManager
                pm.isIgnoringBatteryOptimizations(ctx.packageName)
            },
        )
        steps += GrantStep(
            id = "background",
            title = "后台持续运行策略",
            command = "cmd appops set $qPkg RUN_IN_BACKGROUND allow && cmd appops set $qPkg RUN_ANY_IN_BACKGROUND allow",
        )
        steps += GrantStep(
            id = "overlay",
            title = "悬浮窗权限（桌宠与全局提示）",
            command = "cmd appops set $qPkg SYSTEM_ALERT_WINDOW allow",
            verify = { ctx -> Settings.canDrawOverlays(ctx) },
        )
        steps += GrantStep(
            id = "restricted",
            title = "解除受限制的设置",
            command = "cmd appops set $qPkg ACCESS_RESTRICTED_SETTINGS allow",
        )
        steps += GrantStep(
            id = "mic",
            title = "麦克风（语音输入）",
            command = "pm grant $qPkg android.permission.RECORD_AUDIO",
            verify = { ctx ->
                ContextCompat.checkSelfPermission(ctx, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
            },
        )
        steps += GrantStep(
            id = "camera",
            title = "相机（扫码配对）",
            command = "pm grant $qPkg android.permission.CAMERA",
            verify = { ctx ->
                ContextCompat.checkSelfPermission(ctx, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
            },
        )
        steps += GrantStep(
            id = "usage",
            title = "使用情况访问",
            command = "cmd appops set $qPkg GET_USAGE_STATS allow",
        )
        steps += GrantStep(
            id = "extra",
            title = "定位、日历与安全设置",
            command = "pm grant $qPkg android.permission.WRITE_SECURE_SETTINGS 2>/dev/null; " +
                "pm grant $qPkg android.permission.ACCESS_COARSE_LOCATION 2>/dev/null; " +
                "pm grant $qPkg android.permission.ACCESS_BACKGROUND_LOCATION 2>/dev/null; " +
                "pm grant $qPkg android.permission.READ_CALENDAR 2>/dev/null; true",
            verify = { ctx ->
                ContextCompat.checkSelfPermission(ctx, Manifest.permission.WRITE_SECURE_SETTINGS) == PackageManager.PERMISSION_GRANTED ||
                    ContextCompat.checkSelfPermission(ctx, Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED
            },
        )
        if (vendor == "xiaomi") {
            steps += GrantStep(
                id = "xiaomi_ops",
                title = "小米后台弹出界面与自启动",
                command = "cmd appops set $qPkg 10021 allow && cmd appops set $qPkg 10008 allow",
            )
        }
        if (includeAccessibility) {
            // 安全追加当前无障碍服务，完整保留用户已开启的其他无障碍服务（如 GKD 等）。
            steps += GrantStep(
                id = "accessibility",
                title = "无障碍服务（手机操控）",
                command = "SVC=$qA11y; " +
                    "CUR=\$(settings get secure enabled_accessibility_services 2>/dev/null); " +
                    "case \":\$CUR:\" in *\":\$SVC:\"*) ;; *) " +
                    "if [ -z \"\$CUR\" ] || [ \"\$CUR\" = \"null\" ]; then " +
                    "settings put secure enabled_accessibility_services \"\$SVC\"; " +
                    "else settings put secure enabled_accessibility_services \"\$CUR:\$SVC\"; fi ;; esac; " +
                    "settings put secure accessibility_enabled 1",
                verify = { ctx ->
                    val enabled = runCatching {
                        Settings.Secure.getString(ctx.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES)
                    }.getOrNull().orEmpty()
                    val shortName = "${ctx.packageName}/${PhoneA11yService::class.java.name}"
                    val altName = "${ctx.packageName}/.phone.a11y.PhoneA11yService"
                    enabled.split(':').any { it == a11yComp || it == shortName || it == altName }
                },
            )
        }
        return steps
    }

    /**
     * 通过 Root 或 Shizuku 一键批量完成授权（须在后台线程调用）。
     * @param requestedChannel `"auto"` / `"root"` / `"shizuku"`
     */
    fun grantAll(
        context: Context,
        requestedChannel: String = "auto",
        includeAccessibility: Boolean = true,
    ): Map<String, Any?> {
        val app = context.applicationContext
        ensureSui(app)
        val rootReady = RootChrootLaunch.findSu() != null && RootChrootLaunch.probeRoot()
        val shizukuReady = isShizukuGranted()

        val chosen = when (requestedChannel.lowercase()) {
            "root" -> if (rootReady) "root" else return failureResult("root", "未检测到可用的 Root 权限，请在 KernelSU / Magisk 中授权")
            "shizuku" -> if (shizukuReady) "shizuku" else {
                val msg = when {
                    !isShizukuInstalled(app) -> "未安装 Shizuku（或未启用 Sui）"
                    !isShizukuRunning() -> "Shizuku 服务未启动，请先启动 Shizuku"
                    else -> "尚未授予 AgentBox 使用 Shizuku 的权限，请先点击申请授权"
                }
                return failureResult("shizuku", msg)
            }
            else -> when {
                rootReady -> "root"
                shizukuReady -> "shizuku"
                else -> return failureResult(
                    "none",
                    "当前未就绪 Root 或已授权的 Shizuku 通道；请先授予 Root 权限或启动并授权 Shizuku",
                )
            }
        }

        val steps = buildSteps(app, includeAccessibility)
        val rcMap: Map<String, Int> = try {
            if (chosen == "root") executeStepsViaRoot(steps) else executeStepsViaShizuku(app, steps)
        } catch (e: Exception) {
            return failureResult(chosen, "特权执行失败：${e.message ?: e.javaClass.simpleName}")
        }

        // 等待系统 settings / appops 异步广播落盘极短时间后再用系统 API 验真
        runCatching { Thread.sleep(120) }

        var grantedCount = 0
        val items = steps.map { step ->
            val rc = rcMap[step.id] ?: -1
            val verified = runCatching { step.verify?.invoke(app) }.getOrNull()
            val ok = verified ?: (rc == 0)
            if (ok) grantedCount++
            mapOf(
                "id" to step.id,
                "title" to step.title,
                "ok" to ok,
                "verified" to (verified != null),
                "exitCode" to rc,
            )
        }

        val vendor = VendorSettings.vendorOf(Build.MANUFACTURER, Build.BRAND)
        return mapOf(
            "ok" to (grantedCount > 0),
            "channel" to chosen,
            "grantedCount" to grantedCount,
            "totalCount" to steps.size,
            "vendor" to vendor,
            "xiaomiOpsGranted" to (items.firstOrNull { it["id"] == "xiaomi_ops" }?.get("ok") == true),
            "items" to items,
            "error" to null,
        )
    }

    private fun failureResult(channel: String, error: String): Map<String, Any?> = mapOf(
        "ok" to false,
        "channel" to channel,
        "grantedCount" to 0,
        "totalCount" to 0,
        "xiaomiOpsGranted" to false,
        "items" to emptyList<Map<String, Any?>>(),
        "error" to error,
    )

    /** 单次 su -c 顺序执行所有授权命令，避免重复弹出 Root 授权提示，并在 15s 内严格收敛。 */
    private fun executeStepsViaRoot(steps: List<GrantStep>): Map<String, Int> {
        val su = RootChrootLaunch.findSu() ?: throw IllegalStateException("su binary not found")
        val script = buildString {
            for (step in steps) {
                append("( ").append(step.command).append(" ); ")
                append("echo \"__AG_GRANT__").append(step.id).append("=\$?\"\n")
            }
        }
        val proc = ProcessBuilder(su, "-c", script).redirectErrorStream(true).start()
        val output = StringBuilder()
        val reader = Thread({
            runCatching {
                proc.inputStream.bufferedReader().useLines { lines ->
                    lines.forEach { output.append(it).append('\n') }
                }
            }
        }, "agentbox-root-grant").apply { isDaemon = true; start() }

        val finished = proc.waitFor(15, TimeUnit.SECONDS)
        if (!finished) {
            proc.destroyForcibly()
            throw IllegalStateException("Root 批量授权超时")
        }
        runCatching { reader.join(1000) }
        return parseMarkers(output.toString())
    }

    /** 通过独立 Tag 的 Shizuku UserService (AndroidShellService) 顺序执行各授权项，完成后立即解绑回收。 */
    private fun executeStepsViaShizuku(context: Context, steps: List<GrantStep>): Map<String, Int> {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            throw IllegalStateException("must not run on main thread")
        }
        @Suppress("DEPRECATION")
        val versionCode = runCatching {
            context.packageManager.getPackageInfo(context.packageName, 0).versionCode
        }.getOrDefault(1)

        val args = Shizuku.UserServiceArgs(ComponentName(context, AndroidShellService::class.java))
            .tag(SHIZUKU_GRANT_TAG)
            .processNameSuffix("priv_grant")
            .version(versionCode)
            .daemon(false)

        val latch = CountDownLatch(1)
        val boundBinder = AtomicReference<IBinder?>(null)
        val connection = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
                boundBinder.set(service)
                latch.countDown()
            }
            override fun onServiceDisconnected(name: ComponentName?) {
                latch.countDown()
            }
        }

        main.post {
            runCatching { Shizuku.bindUserService(args, connection) }
                .onFailure { latch.countDown() }
        }
        if (!latch.await(12, TimeUnit.SECONDS)) {
            unbindQuietly(args, connection)
            throw IllegalStateException("连接 Shizuku 服务超时")
        }
        val binder = boundBinder.get()
        if (binder == null || !binder.isBinderAlive) {
            unbindQuietly(args, connection)
            throw IllegalStateException("无法获取 Shizuku UserService Binder")
        }

        val remote = IAndroidShell.remote(binder)
        val link = ShellLink("shizuku", { remote.execute(it) }, { binder.isBinderAlive }, {})
        try {
            if (!link.probe()) throw IllegalStateException("Shizuku 通道握手校验失败")
            val results = LinkedHashMap<String, Int>()
            for (step in steps) {
                val jobId = UUID.randomUUID().toString()
                var resp = link.call(
                    mapOf(
                        "op" to "start",
                        "jobId" to jobId,
                        "command" to step.command,
                        "timeoutMs" to 8_000L,
                        "uid" to link.uid,
                    ),
                )
                val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(9)
                while (resp["jobId"] == jobId && resp["done"] != true) {
                    if (System.nanoTime() > deadline) {
                        runCatching { link.call(mapOf("op" to "cancel", "jobId" to jobId)) }
                        break
                    }
                    Thread.sleep(40)
                    resp = link.call(mapOf("op" to "poll", "jobId" to jobId))
                }
                val code = (resp["exitCode"] as? Number)?.toInt() ?: if (resp["ok"] == true) 0 else 1
                results[step.id] = code
            }
            return results
        } finally {
            runCatching { link.call(mapOf("op" to "destroy")) }
            runCatching { link.close() }
            unbindQuietly(args, connection)
        }
    }

    private fun unbindQuietly(args: Shizuku.UserServiceArgs, connection: ServiceConnection) {
        main.post {
            runCatching {
                shizukuUnbind(
                    detach = { Shizuku.unbindUserService(args, connection, false) },
                    remove = { Shizuku.unbindUserService(args, connection, true) },
                )
            }
        }
    }

    private fun parseMarkers(text: String): Map<String, Int> {
        val out = LinkedHashMap<String, Int>()
        val prefix = "__AG_GRANT__"
        for (line in text.lineSequence()) {
            val idx = line.indexOf(prefix)
            if (idx < 0) continue
            val rest = line.substring(idx + prefix.length).trim()
            val eq = rest.indexOf('=')
            if (eq <= 0) continue
            val id = rest.substring(0, eq)
            val rc = rest.substring(eq + 1).trim().toIntOrNull() ?: continue
            out[id] = rc
        }
        return out
    }
}
