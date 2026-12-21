// 设置：basalt 可执行文件在哪、彩虹括号开不开。不填时按顺序找：项目里编译器仓库的构建输出（build/<预设>/，release 和 debug 里新的那个）→ PATH → 上一次在别的项目里找到的。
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
import com.intellij.openapi.fileEditor.FileEditor
import com.intellij.openapi.options.ShowSettingsUtil
import com.intellij.openapi.project.DumbAware
import com.intellij.openapi.project.Project
import com.intellij.openapi.project.ProjectManager
import com.intellij.codeInsight.daemon.DaemonCodeAnalyzer
import com.intellij.openapi.vfs.VirtualFile
import com.intellij.ui.EditorNotificationPanel
import com.intellij.ui.EditorNotificationProvider
import com.intellij.ui.EditorNotifications
import java.util.function.Function
import javax.swing.JComponent
import com.intellij.openapi.util.Key
import com.intellij.openapi.util.SystemInfo
import com.intellij.util.concurrency.AppExecutorUtil
import java.util.concurrent.TimeUnit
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
        var lastFound by string() // 最近一次在某个项目的构建输出里找到的 basalt：别的项目（比如用 basalt 写的库，自己没有编译器仓库）退到它
        var rainbowBrackets by property(true)
    }

    var rainbowBrackets: Boolean
        get() = state.rainbowBrackets
        set(value) {
            state.rainbowBrackets = value
        }

    var executablePath: String
        get() = state.executablePath.orEmpty()
        set(value) {
            state.executablePath = value.trim().ifEmpty { null }
        }

    fun resolveExecutable(project: Project): Path? {
        val name = exe("basalt")
        if (executablePath.isNotEmpty()) return Path.of(executablePath).takeIf { Files.isRegularFile(it) }
        // 编译器仓库的构建输出：release 和 debug 都有时用新的那个（另一个可能很久没编、缺新命令），新旧按编译器本体 basalt-core 算。
        // 只认 basalt 和 basalt-core 都在的：只有 basalt 的是自举以前的布局（12-12 以前），不认得现在的 std；
        // 正在重编的那个一时缺文件，也不退到另一个（调的人先看 rebuilding，等它编完）。2026-12-14 撞上过：debug 正在链时服务被重启，
        // 退到了 12-11 的 build/win-release/basalt.exe，整个文件报了几十个错
        buildDirs(project).filter { complete(it) }.maxByOrNull { stamp(it) }?.let {
            val found = it.resolve(name)
            state.lastFound = found.toString()
            return found
        }
        val path = System.getenv("PATH").orEmpty()
        path.split(File.pathSeparatorChar).filter { it.isNotBlank() }.map { Path.of(it, name) }.firstOrNull { Files.isRegularFile(it) }?.let { return it }
        // 都没有：用上一次在别的项目里找到的（同时开着几个 CLion 项目、库项目里没有编译器仓库时就是这种情况；2026-12-20 用户的截图）
        return state.lastFound?.let { Path.of(it) }?.takeIf { Files.isRegularFile(it) }
    }

    /**
     * 项目里的 basalt 正在重编：build/<预设>/ 里的 basalt / basalt-core 刚被 tools/toolchain/unlock_exe.cmake 改名、还没链好（只剩 basalt.dll），
     * 或者刚写完不到 3 秒、旁边还有刚改名的旧文件。这时不起、不重启服务——不然会退到另一个预设里很久没编的 basalt（2026-12-14 撞上过：
     * debug 正在链，起了三天前的 release，它不认得拆包以后的 std，整个文件没了语义着色）
     */
    fun rebuilding(project: Project): Boolean {
        if (executablePath.isNotEmpty()) return false
        val now = System.currentTimeMillis()
        return buildDirs(project).any { dir ->
            val names = listOf(exe("basalt"), exe("basalt-core"))
            val half = Files.isRegularFile(dir.resolve(if (SystemInfo.isWindows) "basalt.dll" else "libbasalt.so")) && names.any { !Files.isRegularFile(dir.resolve(it)) }
            val fresh = names.any { n -> modified(dir.resolve(n))?.let { now - it < 3_000 } ?: false }
            val renamed = runCatching {
                Files.newDirectoryStream(dir, "basalt*.old-*").use { s -> s.any { now - (modified(it) ?: 0) < 60_000 } }
            }.getOrDefault(false)
            half || fresh || renamed
        }
    }

    private fun exe(base: String) = if (SystemInfo.isWindows) "$base.exe" else base

    private fun buildDirs(project: Project): List<Path> {
        val base = project.basePath ?: return emptyList()
        val os = if (SystemInfo.isWindows) "win" else "linux"
        return listOf("release", "debug").map { Path.of(base, "build", "$os-$it") }.filter { Files.isDirectory(it) }
    }

    // 一个预设的客户端和编译器本体都在
    private fun complete(dir: Path): Boolean = Files.isRegularFile(dir.resolve(exe("basalt"))) && Files.isRegularFile(dir.resolve(exe("basalt-core")))

    // 一个预设新不新：编译器本体 basalt-core 的修改时间
    private fun stamp(dir: Path): Long = modified(dir.resolve(exe("basalt-core"))) ?: 0

    private fun modified(p: Path): Long? = runCatching { Files.getLastModifiedTime(p).toMillis() }.getOrNull()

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
                .comment("Runs <code>basalt lsp</code>. Empty: the project's build/&lt;preset&gt;/ output (release or debug, the newer), then PATH, then the one last found in another project.")
        }
        row {
            checkBox("Rainbow brackets")
                .bindSelected(settings::rainbowBrackets)
                .comment("Colors <code>( [ {</code> by nesting depth; the colors are under Editor | Color Scheme | basalt | Rainbow brackets.")
        }
    }

    override fun apply() {
        val path = settings.executablePath
        super.apply()
        if (settings.executablePath != path) BasaltLspIntegrationProvider.restartAll()
        ProjectManager.getInstance().openProjects.forEach { DaemonCodeAnalyzer.getInstance(it).restart() } // 彩虹括号开关了：重新上色
    }
}

/**
 * 找不到 basalt（没设路径、项目里没有构建输出、PATH 上也没有）：.bsl 的编辑器上方说一声、点了去设置（同 intellij-rust 缺工具链时的提示）。
 * 重编的时候 build/<预设>/ 里的 basalt、basalt-core 有几十秒是改了名、还没链好的：这时不说；连续 15 秒以上都找不到才说，
 * 之间每 5 秒再看一次（2026-12-21 用户的截图：重编时弹了，编完也没消）
 */
class BasaltMissingCompilerNotification : EditorNotificationProvider, DumbAware {
    override fun collectNotificationData(project: Project, file: VirtualFile): Function<in FileEditor, out JComponent?>? {
        if (file.fileType != BasaltFileType) return null
        val settings = BasaltSettings.getInstance()
        if (settings.resolveExecutable(project) != null) {
            project.putUserData(MISSING_SINCE, null)
            return null
        }
        val now = System.currentTimeMillis()
        val since = project.getUserData(MISSING_SINCE) ?: now.also { project.putUserData(MISSING_SINCE, it) }
        if (settings.rebuilding(project) || now - since < GRACE_MS) {
            if (settings.rebuilding(project)) project.putUserData(MISSING_SINCE, now) // 正在重编：从编完那一刻重新算
            recheckLater(project)
            return null
        }
        return Function { editor ->
            EditorNotificationPanel(editor, EditorNotificationPanel.Status.Warning).apply {
                text = "basalt not found: no highlighting from the compiler, navigation, completion or diagnostics"
                createActionLabel("Set the basalt executable…") {
                    ShowSettingsUtil.getInstance().showSettingsDialog(project, BasaltConfigurable::class.java)
                    EditorNotifications.getInstance(project).updateAllNotifications()
                }
            }
        }
    }

    companion object {
        /** 这个项目从什么时候起找不到 basalt（找到了是 null） */
        private val MISSING_SINCE = Key.create<Long>("basalt.missing.since")
        private const val GRACE_MS = 15_000L

        private fun recheckLater(project: Project) {
            AppExecutorUtil.getAppScheduledExecutorService().schedule({
                if (!project.isDisposed) EditorNotifications.getInstance(project).updateAllNotifications()
            }, 5, TimeUnit.SECONDS)
        }
    }
}
