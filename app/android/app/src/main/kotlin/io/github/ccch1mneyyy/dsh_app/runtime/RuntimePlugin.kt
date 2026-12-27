package io.github.ccch1mneyyy.dsh_app.runtime

import android.Manifest
import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import io.github.ccch1mneyyy.dsh_app.files.saf.RootMaintenanceActiveException
import io.github.ccch1mneyyy.dsh_app.files.saf.SafDocumentsUi
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.os.Handler
import android.os.Looper
import io.github.ccch1mneyyy.dsh_app.phone.DiagnosticsTool
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import android.provider.Settings
import io.github.ccch1mneyyy.dsh_app.MainActivity
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/** Flutter bridge for the local runtime: MethodChannel `dsh/runtime`, EventChannel `dsh/runtime/events`. */
class RuntimePlugin :
    FlutterPlugin,
    ActivityAware,
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler,
    PluginRegistry.RequestPermissionsResultListener {

    private lateinit var methods: MethodChannel
    private lateinit var events: EventChannel
    private var boundController: RuntimeController? = null
    private lateinit var appContext: android.content.Context
    private val main = Handler(Looper.getMainLooper())
    private var sink: RuntimeController.EventSink? = null
    private var listenGen = 0L
    private var activity: ActivityPluginBinding? = null
    private var pendingStorageResult: MethodChannel.Result? = null
    private var pendingLocationResult: (() -> Unit)? = null
    private var remoteCoarseRequested = false
    private val protection get() = AndroidBackgroundProtection.get(appContext)
    private var managedSkillOwner: ManagedSkillOwner? = null
    @Volatile private var engineAttached = false
    @Volatile private var diagnosticsAttached = false
    private val diagnosticsRefresh: () -> Boolean = { refreshDiagnostics() }

    private fun bindController(ctrl: RuntimeController): RuntimeController {
        boundController?.let { return it }
        boundController = ctrl
        managedSkillOwner = ctrl.attachManagedSkillOwner()
        ctrl.attachDiagnosticsRefresh(diagnosticsRefresh)
        return ctrl
    }

    private fun ensureController(): RuntimeController =
        boundController ?: bindController(RuntimeController.get(appContext))

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        engineAttached = true
        methods = MethodChannel(binding.binaryMessenger, "dsh/runtime").also { it.setMethodCallHandler(this) }
        events = EventChannel(binding.binaryMessenger, "dsh/runtime/events").also { it.setStreamHandler(this) }
        diagnosticsAttached = true
        RuntimeController.withReady(appContext) { ctrl ->
            main.post { if (engineAttached) bindController(ctrl) }
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        engineAttached = false
        diagnosticsAttached = false
        listenGen++
        val ctrl = boundController
        boundController = null
        if (ctrl != null) {
            ctrl.detachDiagnosticsRefresh(diagnosticsRefresh)
            managedSkillOwner?.let { ctrl.detachManagedSkillOwner(it) }
            sink?.let { ctrl.removeSink(it) }
        }
        managedSkillOwner = null
        AndroidBackgroundProtection.peek()?.apply {
            setTurnRunning(false)
            setLocalWorkRunning(false)
        }
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        sink = null
    }

    /** Called only by a bridge worker; Flutter remains free to collect and publish on main. */
    private fun refreshDiagnostics(): Boolean {
        if (!diagnosticsAttached || Looper.myLooper() == Looper.getMainLooper()) return false
        val done = CountDownLatch(1)
        val success = AtomicBoolean(false)
        Handler(Looper.getMainLooper()).post {
            if (!diagnosticsAttached) done.countDown()
            else try {
                methods.invokeMethod("refreshDiagnostics", null, object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        success.set(diagnosticsAttached && result == true)
                        done.countDown()
                    }
                    override fun error(code: String, message: String?, details: Any?) { done.countDown() }
                    override fun notImplemented() { done.countDown() }
                })
            } catch (_: RuntimeException) { done.countDown() }
        }
        if (!done.await(15, TimeUnit.SECONDS)) throw DiagnosticsTool.Failure("diagnostics_timeout")
        return success.get()
    }

    // ActivityAware

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding
        binding.addRequestPermissionsResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)

    override fun onDetachedFromActivity() {
        activity?.removeRequestPermissionsResultListener(this)
        activity = null
        finishLocationRequest()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getStatus" -> {
                val ready = boundController?.takeIf { it.isInitialProbeReady }
                if (ready != null) {
                    result.success(ready.status())
                } else {
                    RuntimeController.withReady(appContext) { ctrl ->
                        val snapshot = ctrl.status()
                        main.post {
                            if (engineAttached) bindController(ctrl)
                            result.success(snapshot)
                        }
                    }
                }
            }
            "publishDiagnostics" -> {
                val controller = ensureController()
                val markdown = call.argument<String>("markdown")
                val manual = call.argument<Any?>("manual") == true
                result.success(if (markdown == null || markdown.length > 256 * 1024) null else controller.publishDiagnostics(markdown, manual = manual,
                    collectedAt = call.argument<Any?>("collectedAt"), sections = call.argument<Any?>("sections")))
            }
            "installManagedSkill" -> {
                val controller = ensureController()
                val owner = managedSkillOwner
                if (owner == null) result.success(mapOf("result" to null, "current" to false, "reason" to "stale"))
                else controller.installManagedSkill(owner, call.arguments, result::success)
            }
            "cancelManagedSkill" -> {
                val requestId = (call.arguments as? Map<*, *>)?.get("requestId") as? String
                if (requestId != null && requestId.length in 1..200) {
                    val controller = boundController
                    if (controller != null) managedSkillOwner?.let { controller.cancelManagedSkill(it, requestId) }
                }
                result.success(null)
            }
            "install" -> {
                val controller = ensureController()
                // Wait for the initial disk probe outside the monitor so worker completion cannot deadlock.
                controller.awaitInitialProbe()
                synchronized(controller) {
                    // Reserve the same monitor as maintenance before starting its foreground service.
                    if (controller.rootMaintenanceBlocksRuntime()) return result.error("root_maintenance_active", null, null)
                    // A second call must not end the running unpack's foreground service.
                    if (controller.phase == RuntimeController.Phase.INSTALLING) return result.error("install_busy", null, null)
                    val intent = Intent(appContext, DshService::class.java).setAction(DshService.ACTION_INSTALL)
                        .putExtra("upgrade", controller.statusSnapshot()["installedVersion"] != null)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) appContext.startForegroundService(intent)
                    else appContext.startService(intent)
                    controller.install(dropKept = call.argument<Boolean>("dropKept") == true) { error ->
                        appContext.startService(
                            Intent(appContext, DshService::class.java).setAction(DshService.ACTION_INSTALL_DONE)
                                .putExtra(DshService.EXTRA_INSTALL_OK, error == null),
                        )
                        if (error == null) result.success(null) else result.error(runtimeErrorCode(error, "install_failed"), error.message, null)
                    }
                }
            }
            "start" -> {
                val controller = ensureController()
                val env = (call.argument<Map<String, Any?>>("env") ?: emptyMap())
                    .mapNotNull { (k, v) -> v?.toString()?.let { k to it } }.toMap()
                try {
                    controller.start(
                        env,
                        phoneStorage = call.argument<Boolean>("phoneStorage") == true,
                        mode = call.argument<String>("mode"),
                        visualReplies = call.argument<Boolean>("visualReplies") != false,
                    )
                    result.success(null)
                } catch (error: RootMaintenanceActiveException) {
                    result.error("root_maintenance_active", error.message, null)
                }
            }
            "stop" -> {
                ensureController().stop()
                result.success(null)
            }
            "getLogs" -> result.success(ensureController().recentLogs(call.argument<Int>("lines") ?: 500))
            "getLogSnapshot" -> result.success(ensureController().logSnapshot((call.argument<Int>("lines") ?: 300).coerceIn(0, 2000)))
            "reset" -> ensureController().reset(ResetKeep.fromWire(call.argument<List<String>>("keep").orEmpty())) { error ->
                if (error == null) result.success(null) else result.error(runtimeErrorCode(error, "reset_failed"), error.message, null)
            }
            "lastKnownGood" -> ensureController().lastKnownGoodStatus { result.success(it) }
            "restoreLastKnownGood" -> ensureController().restoreLastKnownGood { plan, error ->
                if (error == null) result.success(plan) else result.error(runtimeErrorCode(error, "restore_failed"), error.message, null)
            }
            "thirdPartyPlugins" -> ensureController().thirdPartyPlugins { result.success(it) }
            "disableThirdPartyPlugins" -> ensureController().disableThirdPartyPlugins { disabled, error ->
                if (error == null) result.success(disabled) else result.error(runtimeErrorCode(error, "disable_plugins_failed"), error.message, null)
            }
            "safePreflight" -> ensureController().safePreflight { result.success(it) }
            "moveAside" -> ensureController().moveAside(call.argument<List<String>>("paths") ?: emptyList()) { moved, error ->
                if (error == null) result.success(moved) else result.error(runtimeErrorCode(error, "move_failed"), error.message, null)
            }
            "clearFailure" -> {
                ensureController().clearFailure()
                result.success(null)
            }
            "setAutoSafe" -> {
                ensureController().setAutoSafe(call.argument<Boolean>("enabled") != false)
                result.success(null)
            }
            "setWorkspaceRecovery" -> {
                val enabled = (call.arguments as? Map<*, *>)?.get("enabled") as? Boolean
                if (enabled == null) result.error("workspace_recovery_invalid", "enabled must be a boolean", null)
                else ensureController().setWorkspaceRecovery(enabled) { error ->
                    if (error == null) result.success(null)
                    else result.error(
                        if (error is RuntimeNotStoppedException) "runtime_not_stopped" else "workspace_recovery_save_failed",
                        error.message,
                        null,
                    )
                }
            }
            "setWorkspaceShare", "setRootMaintenance" -> {
                val enabled = (call.arguments as? Map<*, *>)?.get("enabled") as? Boolean
                if (enabled == null) result.error("saf_share_invalid", "enabled must be a boolean", null)
                else {
                    val controller = ensureController()
                    val done: (Throwable?) -> Unit = { error ->
                        if (error == null) result.success(null)
                        else result.error(runtimeErrorCode(error, "saf_share_save_failed"), error.message, null)
                    }
                    if (call.method == "setWorkspaceShare") controller.setWorkspaceShare(enabled, done)
                    else controller.setRootMaintenance(enabled, done)
                }
            }
            "openDocumentsUi" -> {
                val raw = (call.arguments as? Map<*, *>)?.get("scope")
                val scope = raw ?: "workspace"
                if (scope != "workspace" && scope != "rootfs") {
                    result.error("saf_share_invalid", "unknown document scope", null)
                } else result.success(SafDocumentsUi.open(appContext, activity?.activity, scope as String))
            }
            "setDirectEngine" -> {
                try {
                    ensureController().setDirectEngine(call.argument<Boolean>("enabled") == true)
                    result.success(null)
                } catch (error: IllegalStateException) {
                    result.error("launch_method_unavailable", error.message, null)
                }
            }
            "setTawcEngine" -> {
                try {
                    ensureController().setTawcEngine(call.argument<Boolean>("enabled") == true)
                    result.success(null)
                } catch (error: IllegalStateException) {
                    result.error("launch_method_unavailable", error.message, null)
                }
            }
            "probeRoot" -> ensureController().probeRoot { result.success(it) }
            "privilegedGrantStatus" -> {
                Thread({
                    runCatching { PrivilegedGrantManager.status(appContext) }
                        .onSuccess { data -> main.post { result.success(data) } }
                        .onFailure { e -> main.post { result.error("privileged_status_failed", e.message, null) } }
                }, "agentbox-priv-status").apply { isDaemon = true; start() }
            }
            "requestShizukuPermission" -> {
                Thread({
                    runCatching { PrivilegedGrantManager.requestShizukuPermission(appContext) }
                        .onSuccess { data -> main.post { result.success(data) } }
                        .onFailure { e -> main.post { result.error("shizuku_permission_failed", e.message, null) } }
                }, "agentbox-shizuku-perm").apply { isDaemon = true; start() }
            }
            "grantAllPermissions" -> {
                val channel = call.argument<String>("channel") ?: "auto"
                val includeA11y = call.argument<Boolean>("includeAccessibility") != false
                Thread({
                    runCatching { PrivilegedGrantManager.grantAll(appContext, channel, includeA11y) }
                        .onSuccess { data -> main.post { result.success(data) } }
                        .onFailure { e -> main.post { result.error("privileged_grant_failed", e.message, null) } }
                }, "agentbox-priv-grant").apply { isDaemon = true; start() }
            }
            "setRootMode" -> {
                try {
                    ensureController().setRootMode(call.argument<Boolean>("enabled") == true)
                    result.success(null)
                } catch (error: IllegalStateException) {
                    result.error(runtimeErrorCode(error, "root_mode_unavailable"), error.message, null)
                }
            }
            "setHostBridge" -> {
                try {
                    ensureController().setHostBridge(call.argument<Boolean>("enabled") == true)
                    result.success(null)
                } catch (error: IllegalStateException) {
                    result.error("runtime_not_stopped", error.message, null)
                }
            }
            "setHostExecUid" -> {
                try {
                    ensureController().setHostExecUid(call.argument<Int>("uid") ?: 0)
                    result.success(null)
                } catch (error: IllegalStateException) {
                    result.error("runtime_not_stopped", error.message, null)
                }
            }
            "exportContainer" -> ensureController().exportContainer(
                call.argument<String>("destPath"),
                sanitize = call.argument<Boolean>("sanitize") == true,
            ) { info, error ->
                if (error == null) result.success(info)
                else result.error(runtimeErrorCode(error, "export_failed"), error.message, null)
            }
            "getHostSecurityState" -> {
                val limit = (call.argument<Int>("limit") ?: 120).coerceIn(10, 300)
                Thread({
                    runCatching { HostExecBridge.readSecurityState(appContext, limit) }
                        .onSuccess { data -> main.post { result.success(data) } }
                        .onFailure { e -> main.post { result.error("host_security_state_failed", e.message, null) } }
                }, "agentbox-host-audit").apply { isDaemon = true; start() }
            }
            "setHostGuard" -> {
                val enabled = call.argument<Boolean>("enabled") != false
                val rules = (call.argument<List<*>>("customDenyRules") ?: emptyList<Any>()).mapNotNull { it?.toString() }
                Thread({
                    runCatching {
                        HostExecBridge.writeGuardConfig(appContext, enabled, rules)
                        HostExecBridge.readSecurityState(appContext)
                    }
                        .onSuccess { data -> main.post { result.success(data) } }
                        .onFailure { e -> main.post { result.error("guard_write_failed", e.message, null) } }
                }, "agentbox-host-guard").apply { isDaemon = true; start() }
            }
            "clearHostAudit" -> {
                Thread({
                    runCatching {
                        HostExecBridge.clearAudit(appContext)
                        HostExecBridge.readSecurityState(appContext)
                    }
                        .onSuccess { data -> main.post { result.success(data) } }
                        .onFailure { e -> main.post { result.error("audit_clear_failed", e.message, null) } }
                }, "agentbox-host-audit-clear").apply { isDaemon = true; start() }
            }
            "importRootfs" -> {
                val source = call.argument<String>("source") ?: call.argument<String>("srcPath")
                if (source.isNullOrBlank()) result.error("invalid_source", "source path or URI required", null)
                else ensureController().importRootfs(source) { info, error ->
                    if (error == null) result.success(info)
                    else result.error(runtimeErrorCode(error, "import_failed"), error.message, null)
                }
            }
            "failureLog" -> result.success(ensureController().failureLog())
            "batteryExempt" -> {
                val pm = appContext.getSystemService(Context.POWER_SERVICE) as PowerManager
                result.success(pm.isIgnoringBatteryOptimizations(appContext.packageName))
            }
            "requestBatteryExempt" -> result.success(requestBatteryExempt())
            "backgroundProtection" -> result.success(protection.status())
            "setBackgroundProtection" -> setBackgroundProtection(call, result)
            "openBackgroundProtectionSettings" -> result.success(openBackgroundProtectionSettings())
            "turnRunning" -> {
                protection.setTurnRunning(call.argument<Boolean>("running") == true)
                result.success(null)
            }
            "localWorkRunning" -> {
                protection.setLocalWorkRunning(call.argument<Boolean>("running") == true)
                result.success(null)
            }
            "backgroundSettings" -> result.success(
                mapOf(
                    "vendor" to VendorSettings.vendorOf(Build.MANUFACTURER, Build.BRAND),
                    "label" to appContext.applicationInfo.loadLabel(appContext.packageManager).toString(),
                ),
            )
            "openBackgroundSettings" -> result.success(openVendorSettings(VendorSettings.Switch.BACKGROUND))
            "openVendorSettings" -> result.success(
                openVendorSettings(VendorSettings.Switch.parse(call.argument<String>("switch")) ?: VendorSettings.Switch.BACKGROUND),
            )
            "networkMetered" -> result.success(networkMetered())
            "voiceModelLine" -> {
                DshService.setVoiceLine(appContext, call.argument<String>("text"), call.argument<Int>("progress"))
                result.success(null)
            }
            "storageStatus" -> result.success(PhoneStorage.status(appContext))
            "requestStorage" -> requestStorage(result)
            "openAllFilesAccess" -> {
                val intent = PhoneStorage.allFilesAccessIntent(appContext)
                result.success(intent != null && runCatching { appContext.startActivity(intent) }.isSuccess)
            }
            "openExternalBrowser" -> {
                val url = call.argument<String>("url")?.trim()
                if (url.isNullOrEmpty() || (!url.startsWith("https://") && !url.startsWith("http://"))) {
                    result.success(false)
                } else {
                    result.success(openInDefaultExternalBrowser(url))
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun runtimeErrorCode(error: Throwable, fallback: String): String = when (error) {
        is RootMaintenanceActiveException -> "root_maintenance_active"
        is RuntimeNotStoppedException -> "runtime_not_stopped"
        else -> fallback
    }

    /** 强制使用用户系统的外部默认浏览器打开 OAuth 登录页（保留浏览器已有登录态，绝不走隔离的 Custom Tab / WebView）。 */
    private fun openInDefaultExternalBrowser(url: String): Boolean {
        val uri = runCatching { Uri.parse(url) }.getOrNull() ?: return false
        val host = activity?.activity
        fun fire(intent: Intent): Boolean = runCatching {
            if (host != null) {
                host.startActivity(intent)
            } else {
                appContext.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            }
        }.isSuccess

        // 先探测系统默认浏览器包名，直接定向拉起，避免被 Custom Tabs 或第三方 App Link 劫持。
        val probe = Intent(Intent.ACTION_VIEW, Uri.parse("https://example.com"))
            .addCategory(Intent.CATEGORY_BROWSABLE)
        val defaultBrowserPkg = runCatching {
            appContext.packageManager
                .resolveActivity(probe, PackageManager.MATCH_DEFAULT_ONLY)
                ?.activityInfo
                ?.packageName
                ?.takeIf { pkg -> pkg != "android" && pkg != appContext.packageName }
        }.getOrNull()

        if (defaultBrowserPkg != null) {
            val targeted = Intent(Intent.ACTION_VIEW, uri)
                .addCategory(Intent.CATEGORY_BROWSABLE)
                .setPackage(defaultBrowserPkg)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            if (fire(targeted)) return true
        }
        val generic = Intent(Intent.ACTION_VIEW, uri)
            .addCategory(Intent.CATEGORY_BROWSABLE)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return fire(generic)
    }

    /** The system's "ignore battery optimizations" dialog, else the closest settings page that opens. */
    private fun requestBatteryExempt(): Boolean {
        val packageUri = Uri.parse("package:${appContext.packageName}")
        val host = activity?.activity
        for (intent in listOf(
            Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, packageUri),
            Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS),
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri),
        )) {
            val started = runCatching {
                if (host != null) host.startActivity(intent)
                else appContext.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            }.isSuccess
            if (started) return true
        }
        return false
    }

    /**
     * The vendor's own page for [switch] when one resolves, else this app's system details page:
     * `vendor`, `details`, or null when neither opened.
     */
    private fun openVendorSettings(switch: VendorSettings.Switch): String? {
        val pm = appContext.packageManager
        val packageName = appContext.packageName
        val host = activity?.activity
        fun launch(intent: Intent): Boolean = runCatching {
            if (host != null) host.startActivity(intent)
            else appContext.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        }.isSuccess
        val vendor = VendorSettings.vendorOf(Build.MANUFACTURER, Build.BRAND)
        for (page in VendorSettings.pages(vendor, switch)) {
            val cls = page.cls
            val intent = if (cls != null) {
                Intent().setComponent(ComponentName(page.pkg, cls))
            } else {
                Intent(page.action ?: continue).setPackage(page.pkg)
            }
            page.packageExtra?.let { intent.putExtra(it, packageName) }
            page.labelExtra?.let { intent.putExtra(it, appContext.applicationInfo.loadLabel(pm).toString()) }
            val info = runCatching { intent.resolveActivityInfo(pm, 0) }.getOrNull()
            if (info?.exported != true) continue
            if (cls == null) intent.setClassName(info.packageName, info.name)
            if (launch(intent)) return "vendor"
        }
        val details = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))
        return if (launch(details)) "details" else null
    }

    /** Whether the active network is metered (mobile data, a metered hotspot); null when unknown. */
    private fun networkMetered(): Boolean? = runCatching {
        val cm = appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as android.net.ConnectivityManager
        if (cm.activeNetwork == null) null else cm.isActiveNetworkMetered
    }.getOrNull()

    /** Asks for READ/WRITE_EXTERNAL_STORAGE; answers with the resulting status map. */
    private fun requestStorage(result: MethodChannel.Result) {
        if (PhoneStorage.isGranted(appContext)) return result.success(PhoneStorage.status(appContext))
        val host: Activity = activity?.activity ?: return result.error("no_activity", "no foreground activity", null)
        pendingStorageResult?.success(PhoneStorage.status(appContext))
        pendingStorageResult = result
        host.requestPermissions(
            arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE, Manifest.permission.WRITE_EXTERNAL_STORAGE),
            STORAGE_REQUEST,
        )
    }

    private fun setBackgroundProtection(call: MethodCall, result: MethodChannel.Result) {
        val locationEnabled = call.argument<Boolean>("locationEnabled")
        protection.setEnabled(call.argument<Boolean>("audioEnabled"), locationEnabled)
        val host = activity?.activity
        if (locationEnabled != true || protection.hasCoarseLocation() || host == null) {
            result.success(protection.status())
            return
        }
        requestCoarseLocation(host, { result.success(protection.status()) }, { result.error(it, null, null) })
    }

    /** Called by a foreground settings action, never by a preference update or the service. */
    internal fun requestRemoteLocation(result: MethodChannel.Result) {
        val host = activity?.activity ?: return result.success(false)
        if (!MainActivity.inForeground || pendingLocationResult != null) return result.success(false)

        fun isReady() = protection.hasBackgroundLocation() && protection.locationEnabledInSystem
        val hasCoarse = protection.hasCoarseLocation()
        val hasBackground = protection.hasBackgroundLocation()
        if (isReady()) return result.success(true)
        if (hasCoarse || remoteCoarseRequested && !host.shouldShowRequestPermissionRationale(Manifest.permission.ACCESS_COARSE_LOCATION)) {
            // Launching settings does not mean permission has already been granted.
            openLocationSettings(host, locationDisabled = hasBackground)
            return result.success(false)
        }
        requestCoarseLocation(host, {
            remoteCoarseRequested = true
            result.success(isReady())
        }, { result.success(false) })
    }

    private fun requestCoarseLocation(host: Activity, onFinished: () -> Unit, onError: (String) -> Unit) {
        // With target 28, the system may offer background access as part of the coarse request.
        // Otherwise the user can grant it separately in the app's system settings.
        if (pendingLocationResult != null) return onError("location_request_pending")
        pendingLocationResult = onFinished
        try {
            host.requestPermissions(arrayOf(Manifest.permission.ACCESS_COARSE_LOCATION), LOCATION_REQUEST)
        } catch (_: RuntimeException) {
            pendingLocationResult = null
            onError("location_request_failed")
        }
    }

    private fun finishLocationRequest() {
        val pending = pendingLocationResult ?: return
        pendingLocationResult = null
        protection.refresh()
        pending()
    }

    private fun openBackgroundProtectionSettings(): Boolean {
        val host = activity?.activity ?: return false
        return openLocationSettings(host, protection.status()["error"] == AndroidBackgroundProtection.LOCATION_DISABLED)
    }

    private fun openLocationSettings(host: Activity, locationDisabled: Boolean): Boolean {
        val intent = if (locationDisabled) {
            Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS)
        } else Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${appContext.packageName}"))
        return runCatching { host.startActivity(intent) }.isSuccess
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray): Boolean {
        if (requestCode == LOCATION_REQUEST) {
            finishLocationRequest()
            return true
        }
        if (requestCode != STORAGE_REQUEST) return false
        pendingStorageResult?.success(PhoneStorage.status(appContext))
        pendingStorageResult = null
        return true
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        val gen = ++listenGen
        val ready = boundController?.takeIf { it.isInitialProbeReady }
        if (ready != null) {
            attachSink(ready, events)
        } else {
            RuntimeController.withReady(appContext) { ctrl ->
                main.post {
                    if (engineAttached && gen == listenGen) {
                        bindController(ctrl)
                        attachSink(ctrl, events)
                    }
                }
            }
        }
    }

    private fun attachSink(ctrl: RuntimeController, events: EventChannel.EventSink) {
        sink?.let { ctrl.removeSink(it) }
        val s = RuntimeController.EventSink { events.success(it) }
        sink = s
        ctrl.addSink(s)
        events.success(mapOf("type" to "status", "status" to ctrl.statusSnapshot()))
    }

    override fun onCancel(arguments: Any?) {
        listenGen++
        sink?.let { boundController?.removeSink(it) }
        sink = null
    }

    companion object {
        private const val STORAGE_REQUEST = 0x5d5
        private const val LOCATION_REQUEST = 0x5d9
    }
}
