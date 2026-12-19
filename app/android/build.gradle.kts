allprojects {
    repositories {
        if (System.getenv("DSH_MAVEN_MIRRORS") != "0") {
            maven { url = uri("https://maven.aliyun.com/repository/google") }
            maven { url = uri("https://maven.aliyun.com/repository/central") }
        }
        google()
        mavenCentral()
        // libadb-android (不打扰模式 self-ADB path) is published on JitPack only.
        maven { url = uri("https://jitpack.io") }
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
    // 统一所有子模块（含 jni 等 Flutter 插件）复用本机已安装的 NDK，避免触发重复下载旧版 NDK
    val pinnedNdk = System.getenv("AGENTBOX_NDK_VERSION") ?: "29.0.14206865"
    afterEvaluate {
        extensions.findByName("android")?.let { ext ->
            try {
                ext.javaClass.getMethod("setNdkVersion", String::class.java).invoke(ext, pinnedNdk)
            } catch (_: Exception) {
                // 忽略非 Android 模块
            }
        }
    }
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
