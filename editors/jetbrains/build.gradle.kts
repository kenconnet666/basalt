import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("org.jetbrains.kotlin.jvm")
    id("org.jetbrains.intellij.platform")
}

// 编译、测试、runIde 用本机装的 IDE（不另外下载一份）；默认是 CLion，别的用 -PideDir=… 换
val ideDir: String = providers.gradleProperty("ideDir").getOrElse("${System.getenv("LOCALAPPDATA")}/Programs/CLion")

// 用本机的 JDK 25 编，字节码按 21 出（2025.3 的 IDE 跑在 JBR 21 上）
kotlin {
    jvmToolchain(25)
    compilerOptions {
        jvmTarget = JvmTarget.JVM_21
    }
}

java {
    targetCompatibility = JavaVersion.VERSION_21
}

dependencies {
    testImplementation("junit:junit:4.13.2")
    intellijPlatform {
        local(ideDir)
        // 平台的 LSP 客户端（2025.3 起所有 IDE 都有，2026.2 起开源）和它用的 lsp4j
        bundledModule("intellij.platform.lsp")
        bundledModule("intellij.libraries.eclipse.lsp4j")
        bundledModule("intellij.libraries.eclipse.lsp4j.jsonrpc")
        // 拼写检查（BasaltSpelling.kt；plugin.xml 里可选地依赖它）
        bundledModule("intellij.spellchecker")
        // package.jsonc 的 JSONC 容忍和 schema（BasaltJson.kt）
        bundledPlugin("com.intellij.modules.json")
        // 原生调试器（CLion 自带的 Native Debugging Support）：调试的内容模块 basalt.debug 用（debug/BasaltDebug.kt）
        bundledModule("intellij.platform.debugger")
        bundledModule("intellij.platform.dap")
        bundledPlugin("com.intellij.nativeDebug")
        // 测试结果视图（BasaltTestView.kt）：平台的测试控制台是单独的插件，事件用 TeamCity 的 service message 类
        bundledPlugin("com.intellij.platform.testRunner")
        bundledModule("intellij.libraries.teamcity.service.messages")
        // 插件校验器（verifyPlugin：兼容性、能不能不重启装卸——动态插件）
        pluginVerifier()
        // 不加 testFramework(Platform)：它要按本机 IDE 的构建号找发布的测试框架，CLion 的构建号没有发布、会一直在仓库里列版本；
        // 词法测试是普通的 JUnit，平台的类本来就在类路径上
    }
}

// 包配置的 schema 放在仓库根的 schemas/（VS Code 插件同一份），打进插件的根
sourceSets.main { resources.srcDir("../../schemas") }

intellijPlatform {
    pluginConfiguration {
        ideaVersion {
            sinceBuild = "253"
        }
    }
    buildSearchableOptions = false
    // verifyPlugin 对本机装的那个 IDE 校验（不另外下载）
    pluginVerification {
        ides {
            local(file(ideDir))
        }
        // 插件 ID basalt.intellij 带着 intellij（Marketplace 2024 起不许）：改 ID 的话装着的旧版会当成另一个插件、更新不上，本地用先不改
        freeArgs = listOf("-mute", "TemplateWordInPluginId")
    }
}

// 本地插件仓库：buildPlugin 之后在 build/distributions 写 updatePlugins.xml。IDE 的 Settings | Plugins | ⚙ | Manage Plugin Repositories
// 加上它的 file:/// 地址以后，重编出新版本时 IDE 自己提示更新（不用每次从磁盘装，也不再报"无法确定安装来源"）
// 版本和目录先取成任务里的局部量：doLast 引用脚本级的 val 会把脚本对象带进配置缓存（存不下）
val updatePluginsXml = tasks.register("updatePluginsXml") {
    val pluginVersion = project.version.toString()
    val distributions = layout.buildDirectory.dir("distributions")
    inputs.property("version", pluginVersion)
    outputs.file(distributions.map { it.file("updatePlugins.xml") })
    doLast {
        val dir = distributions.get().asFile
        val zip = dir.resolve("basalt-intellij-$pluginVersion.zip").absolutePath.replace('\\', '/')
        dir.resolve("updatePlugins.xml").writeText(
            """
            |<?xml version="1.0" encoding="UTF-8"?>
            |<plugins>
            |  <plugin id="basalt.intellij" url="file:///$zip" version="$pluginVersion">
            |    <idea-version since-build="253"/>
            |  </plugin>
            |</plugins>
            |""".trimMargin()
        )
    }
}
tasks.named("buildPlugin") { finalizedBy(updatePluginsXml) }

// runIde 直接打开一个项目：gradlew runIde -PrunIdeProject=<文件夹>（在界面上打开项目要打字；自动点界面验证插件时用）
tasks.named<org.jetbrains.intellij.platform.gradle.tasks.RunIdeTask>("runIde") {
    args(providers.gradleProperty("runIdeProject").map { listOf(it) }.getOrElse(emptyList()))
}
