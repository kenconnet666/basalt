// basalt 的 JetBrains 插件（CLion、IntelliJ IDEA 等 2025.3 起的 IDE）。构建脚本照 JetBrains 的 intellij-platform-plugin-template。
import org.jetbrains.intellij.platform.gradle.extensions.intellijPlatform

rootProject.name = "basalt-intellij"

pluginManagement {
    plugins {
        id("org.jetbrains.kotlin.jvm") version "2.4.21"
    }
}

plugins {
    id("org.gradle.toolchains.foojay-resolver-convention") version "1.0.0"
    id("org.jetbrains.intellij.platform.settings") version "2.20.1"
}

@Suppress("UnstableApiUsage")
dependencyResolutionManagement {
    repositories {
        mavenCentral()
        intellijPlatform {
            defaultRepositories()
        }
    }
}
