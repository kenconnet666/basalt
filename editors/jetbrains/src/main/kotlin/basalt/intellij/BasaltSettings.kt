// 设置：basalt 可执行文件在哪。不填时按顺序找：项目里编译器仓库的构建输出（build/<预设>/，release 和 debug 里新的那个）→ PATH。
// 语言服务器用哪个：basalt 写的 basalt-selfhost lsp（默认，放在 basalt 旁边；没有那个文件时退回 C++ 版），或者 C++ 版编译器自己的 basalt lsp。
// Settings | Languages & Frameworks | basalt；改了立刻重启语言服务。
package basalt.intellij

import com.intellij.openapi.components.BaseState
import com.intellij.openapi.components.Service
import com.intellij.openapi.components.SimplePersistentStateComponent
import com.intellij.openapi.components.State
import com.intellij.openapi.components.Storage
import com.intellij.openapi.components.service
import com.intellij.openapi.fileChooser.FileChooserDescriptorFactory
import com.intellij.openapi.options.BoundConfigurable
import com.intellij.openapi.project.Project
import com.intellij.openapi.util.SystemInfo
import com.intellij.openapi.ui.DialogPanel
import com.intellij.ui.dsl.builder.AlignX
import com.intellij.ui.dsl.builder.bindSelected
import com.intellij.ui.dsl.builder.bindText
import com.intellij.ui.dsl.builder.panel
import java.io.File
import java.nio.file.Files
import java.nio.file.Path

@Service(Service.Level.APP)
@State(name = "BasaltSettings", storages = [Storage("basalt.xml")])
class BasaltSettings : SimplePersistentStateComponent<BasaltSettings.Data>(Data()) {
    class Data : BaseState() {
        var executablePath by string()
        var languageServer by string() // "builtin"：C++ 版编译器自己的；空的是 basalt 写的那个
    }

    var useSelfhost: Boolean
        get() = state.languageServer != "builtin"
        set(value) {
            state.languageServer = if (value) null else "builtin"
        }

    /** 语言服务器的可执行文件：basalt 旁边的 basalt-selfhost（选了它、文件在的时候），不然是 basalt 自己 */
    fun resolveServer(project: Project): Path? {
        val basalt = resolveExecutable(project) ?: return null
        if (!useSelfhost) return basalt
        val selfhost = basalt.resolveSibling(if (SystemInfo.isWindows) "basalt-selfhost.exe" else "basalt-selfhost")
        return if (Files.isRegularFile(selfhost)) selfhost else basalt
    }

    var executablePath: String
        get() = state.executablePath.orEmpty()
        set(value) {
            state.executablePath = value.trim().ifEmpty { null }
        }

    fun resolveExecutable(project: Project): Path? {
        val name = if (SystemInfo.isWindows) "basalt.exe" else "basalt"
        if (executablePath.isNotEmpty()) return Path.of(executablePath).takeIf { Files.isRegularFile(it) }
        // 编译器仓库的构建输出：release 和 debug 都有时用新的那个（另一个可能很久没编、缺新命令）
        project.basePath?.let { base ->
            val os = if (SystemInfo.isWindows) "win" else "linux"
            listOf("release", "debug").map { Path.of(base, "build", "$os-$it", name) }.filter { Files.isRegularFile(it) }
                .maxByOrNull { Files.getLastModifiedTime(it) }?.let { return it }
        }
        val path = System.getenv("PATH") ?: return null
        return path.split(File.pathSeparatorChar).filter { it.isNotBlank() }.map { Path.of(it, name) }.firstOrNull { Files.isRegularFile(it) }
    }

    companion object {
        fun getInstance(): BasaltSettings = service()
    }
}

class BasaltConfigurable : BoundConfigurable("basalt") {
    private val settings = BasaltSettings.getInstance()

    override fun createPanel(): DialogPanel = panel {
        row("basalt executable:") {
            textFieldWithBrowseButton(FileChooserDescriptorFactory.singleFile().withTitle("Select basalt Executable"))
                .bindText(settings::executablePath)
                .align(AlignX.FILL)
                .comment("Runs <code>basalt lsp</code>. Empty: the project's build/&lt;preset&gt;/ output (release or debug, the newer), then PATH.")
        }
        row {
            checkBox("Use the language server written in basalt")
                .bindSelected(settings::useSelfhost)
                .comment("Runs <code>basalt-selfhost lsp</code> next to the basalt executable (the default; when it isn't there, <code>basalt lsp</code>, the C++ compiler's own, runs instead).")
        }
    }

    override fun apply() {
        super.apply()
        BasaltLspIntegrationProvider.restartAll()
    }
}
