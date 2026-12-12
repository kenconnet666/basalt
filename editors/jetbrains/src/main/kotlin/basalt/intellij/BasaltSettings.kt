// 设置：basalt 可执行文件在哪。不填时按顺序找：项目里编译器仓库的构建输出（build/<预设>/，release 和 debug 里新的那个）→ PATH。
// 语言服务器用哪个：编译器自己的 basalt lsp（C++，默认），或者 basalt 写的 basalt-selfhost lsp（放在 basalt 旁边；功能和 C++ 版对照过一样）。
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
        var languageServer by string() // "selfhost"：basalt 写的那个；空的是编译器自己的
    }

    var useSelfhost: Boolean
        get() = state.languageServer == "selfhost"
        set(value) {
            state.languageServer = if (value) "selfhost" else null
        }

    /** 语言服务器的可执行文件：basalt 自己，或者它旁边的 basalt-selfhost（选了 selfhost 时；没有那个文件是 null） */
    fun resolveServer(project: Project): Path? {
        val basalt = resolveExecutable(project) ?: return null
        if (!useSelfhost) return basalt
        val selfhost = basalt.resolveSibling(if (SystemInfo.isWindows) "basalt-selfhost.exe" else "basalt-selfhost")
        return selfhost.takeIf { Files.isRegularFile(it) }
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
                .comment("Runs <code>basalt-selfhost lsp</code> next to the basalt executable instead of <code>basalt lsp</code> (the compiler's own, in C++); both have the same features.")
        }
    }

    override fun apply() {
        super.apply()
        BasaltLspIntegrationProvider.restartAll()
    }
}
