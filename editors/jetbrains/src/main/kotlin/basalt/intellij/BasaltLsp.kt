// 接 basalt lsp（平台自己的 LSP 客户端，2025.3 起所有 IDE 都有）：打开 .bsl 时按项目起一个服务进程，
// 诊断、悬停、补全、找引用、高亮、改名、文档符号（结构视图）都由平台按服务声明的能力接上。做法照 JetBrains 的 Prisma 插件。
// 悬停自己做（BasaltDocumentation.kt：签名里的名字能点）。自己补的三样：
// - 跳到定义：平台的那条路只在动作 ID 恰好是 GotoDeclaration 时才问服务（CLion 2026.3 实测跳不过去），
//   这里注册 gotoDeclarationHandler 直接发 textDocument/definition，不管动作从哪儿来；
// - 语义着色：要主动请求（平台默认只给纯文本、TextMate 的文件要），种类和修饰映射到 basalt 自己的配色键
//   （BasaltColors，挂在平台默认配色上，Rider 系主题另有颜色）；
// - basalt 重编了（可执行文件的修改时间变了）：切到 / 打开 .bsl 的编辑器页、IDE 窗口重新拿到焦点时重启服务，不一直用旧进程
//   （平台只在还没有服务管这个文件时才调 fileOpened，服务开着时靠 BasaltRebuildWatcher）；正在重编时等编完（过几秒再看），
//   重启以后让开着的编辑器重新着色（不然语义着色要等改了文件才回来）。
package basalt.intellij

import com.intellij.codeInsight.daemon.DaemonCodeAnalyzer
import com.intellij.codeInsight.navigation.actions.GotoDeclarationHandler
import com.intellij.openapi.application.ApplicationManager
import com.intellij.util.concurrency.AppExecutorUtil
import java.util.concurrent.TimeUnit
import com.intellij.execution.ExecutionException
import com.intellij.execution.configurations.GeneralCommandLine
import com.intellij.openapi.application.ApplicationActivationListener
import com.intellij.openapi.editor.Editor
import com.intellij.openapi.editor.colors.TextAttributesKey
import com.intellij.openapi.fileEditor.FileDocumentManager
import com.intellij.openapi.fileEditor.FileEditorManager
import com.intellij.openapi.fileEditor.FileEditorManagerEvent
import com.intellij.openapi.fileEditor.FileEditorManagerListener
import com.intellij.openapi.project.Project
import com.intellij.openapi.project.ProjectManager
import com.intellij.openapi.util.Key
import com.intellij.openapi.vfs.VfsUtil
import com.intellij.openapi.vfs.VirtualFile
import com.intellij.openapi.wm.IdeFrame
import com.intellij.platform.lsp.api.LspClient
import com.intellij.platform.lsp.api.LspClientManager
import com.intellij.platform.lsp.api.LspIntegrationProvider
import com.intellij.platform.lsp.api.ProjectWideLspClientDescriptor
import com.intellij.platform.lsp.api.customization.LspCustomization
import com.intellij.platform.lsp.api.customization.LspHoverCustomizer
import com.intellij.platform.lsp.api.customization.LspHoverDisabled
import com.intellij.platform.lsp.api.customization.LspSemanticTokensCustomizer
import com.intellij.platform.lsp.api.customization.LspSemanticTokensSupport
import com.intellij.platform.lsp.api.lsWidget.LspClientWidgetItem
import com.intellij.psi.PsiElement
import com.intellij.psi.PsiFile
import com.intellij.psi.PsiManager
import com.intellij.ui.EditorNotifications
import org.eclipse.lsp4j.DefinitionParams
import org.eclipse.lsp4j.Position
import org.eclipse.lsp4j.Range
import java.net.URI
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path

class BasaltLspIntegrationProvider : LspIntegrationProvider {
    override fun fileOpened(project: Project, file: VirtualFile, clientStarter: LspIntegrationProvider.LspClientStarter) {
        if (file.fileType != BasaltFileType) return
        restartIfRebuilt(project)
        clientStarter.ensureClientStarted(BasaltLspClientDescriptor(project))
    }

    // 状态栏的语言服务小部件：显示服务状态，点开有重启和设置
    override fun createWidgetItem(lspClient: LspClient, currentFile: VirtualFile?): LspClientWidgetItem =
        LspClientWidgetItem(lspClient, currentFile, BasaltIcons.FILE, BasaltConfigurable::class.java)

    companion object {
        /** 起服务时用的 basalt（路径和修改时间）：再打开 .bsl 时变了（重编过、换了路径）就重启 */
        private val STARTED_WITH = Key.create<String>("basalt.lsp.executable")

        private fun stamp(project: Project): String? =
            BasaltSettings.getInstance().resolveExecutable(project)?.let { "$it@${runCatching { Files.getLastModifiedTime(it).toMillis() }.getOrDefault(0)}" }

        fun restartIfRebuilt(project: Project) {
            if (BasaltSettings.getInstance().rebuilding(project)) { // 正在链：过一会儿再看
                AppExecutorUtil.getAppScheduledExecutorService().schedule({ if (!project.isDisposed) restartIfRebuilt(project) }, 5, TimeUnit.SECONDS)
                return
            }
            val now = stamp(project) ?: return
            val before = project.getUserData(STARTED_WITH)
            project.putUserData(STARTED_WITH, now)
            if (before != null && before != now) {
                restart(project)
                EditorNotifications.getInstance(project).updateAllNotifications() // 重编时弹过的“找不到 basalt”收起来
            }
        }

        /** 换了 basalt 的路径后重启所有项目里的服务 */
        fun restartAll() {
            for (project in ProjectManager.getInstance().openProjects) {
                if (project.isDisposed) continue
                project.putUserData(STARTED_WITH, stamp(project))
                restart(project)
            }
        }

        // 重启服务；新的服务起来以后开着的编辑器重新着色（语义着色、诊断是高亮那一遍问服务要的，文件没改时不会再要）
        private fun restart(project: Project) {
            LspClientManager.getInstance(project).stopAndRestartClientsIfNeeded(BasaltLspIntegrationProvider::class.java)
            refreshHighlighting(project, longArrayOf(2, 6))
        }

        /**
         * 过几秒让开着的编辑器重新高亮一遍：服务刚起来（IDE 启动、同时开着几个项目、新开的库项目）时第一遍高亮常常早于服务就绪，
         * 语义着色（变量、方法、字段的颜色）没要到，文件不改就不会再要（2026-12-20 用户的截图：basalt-postgres 里只有类型和关键字有色）
         */
        fun refreshHighlighting(project: Project, delaysSeconds: LongArray = longArrayOf(1, 4, 10)) {
            for (seconds in delaysSeconds) {
                AppExecutorUtil.getAppScheduledExecutorService().schedule({
                    ApplicationManager.getApplication().invokeLater({ if (!project.isDisposed) DaemonCodeAnalyzer.getInstance(project).restart() }, project.disposed)
                }, seconds, TimeUnit.SECONDS)
            }
        }

        /** 这个项目里正在跑的 basalt lsp */
        fun client(project: Project): LspClient? = LspClientManager.getInstance(project).getClients(BasaltLspIntegrationProvider::class.java).firstOrNull()
    }
}

class BasaltLspClientDescriptor(project: Project) : ProjectWideLspClientDescriptor(project, "basalt") {
    override fun isSupportedFile(file: VirtualFile): Boolean = file.fileType == BasaltFileType

    override fun getLanguageId(file: VirtualFile): String = "basalt"

    override fun createCommandLine(): GeneralCommandLine {
        val settings = BasaltSettings.getInstance()
        // 正在重编（服务进程没了、平台马上重起的时候常撞上）：等编完再起，不然 resolveExecutable 只能退到别的预设或 PATH 里的旧版本。
        // 在界面线程上不等：先失败，编完以后 restartIfRebuilt（切编辑器、窗口拿到焦点时）再起
        if (settings.rebuilding(project)) {
            if (ApplicationManager.getApplication().isDispatchThread) throw ExecutionException("basalt is being rebuilt; the language server starts when the build is done")
            val until = System.currentTimeMillis() + REBUILD_WAIT_MS
            while (settings.rebuilding(project) && System.currentTimeMillis() < until) Thread.sleep(500)
        }
        val basalt = settings.resolveExecutable(project)
            ?: throw ExecutionException("basalt executable not found: set it in Settings | Languages & Frameworks | basalt, or put basalt on PATH")
        return GeneralCommandLine(basalt.toString(), "lsp")
            .withCharset(StandardCharsets.UTF_8)
            .withWorkingDirectory(project.basePath?.let { Path.of(it) })
    }

    private companion object {
        /** 重编 basalt（第二级编自己约一分钟）时起服务最多等多久 */
        const val REBUILD_WAIT_MS = 180_000L
    }

    override val lspCustomization: LspCustomization = object : LspCustomization() {
        override val semanticTokensCustomizer: LspSemanticTokensCustomizer = BasaltSemanticTokens
        // 悬停由 BasaltDocumentation.kt 自己做（签名里的名字能点）：平台的关掉，不然弹两份
        override val hoverCustomizer: LspHoverCustomizer = LspHoverDisabled
    }
}

/**
 * basalt lsp 的语义着色（图例见 compiler/daemon/queries.cpp 的 semantic_legend）→ basalt 的配色键。
 * 平台默认只给纯文本和 TextMate 的文件要语义着色（shouldAskServerForSemanticTokens 只认 TEXT / textmate，CLion 2026.3 实测），
 * basalt 有自己的语言，要自己说要
 */
object BasaltSemanticTokens : LspSemanticTokensSupport() {
    override fun shouldAskServerForSemanticTokens(psiFile: PsiFile): Boolean = psiFile.fileType == BasaltFileType

    override fun getTextAttributesKey(tokenType: String, modifiers: List<String>): TextAttributesKey? {
        val declaration = "declaration" in modifiers
        return when (tokenType) {
            "namespace" -> BasaltColors.NAMESPACE
            "type" -> BasaltColors.TYPE_NAME
            "struct" -> BasaltColors.STRUCT
            "enum" -> BasaltColors.ENUM
            "function" -> if (declaration) BasaltColors.FUNCTION_DECLARATION else BasaltColors.FUNCTION_CALL
            "method" -> if (declaration) BasaltColors.FUNCTION_DECLARATION else BasaltColors.METHOD
            "parameter" -> BasaltColors.PARAMETER
            "typeParameter" -> BasaltColors.TYPE_PARAMETER
            // 模块里的 const 是常量的颜色；const 的局部变量和别的局部变量一个颜色（同 C++ / C# 在 Rider 系配色里的样子）
            "variable" -> if ("constant" in modifiers) BasaltColors.CONSTANT else BasaltColors.VARIABLE
            "property" -> BasaltColors.FIELD
            "enumMember" -> BasaltColors.ENUM_LITERAL // .red、Color.red、enum { red } 里的 red：和词法层猜的 .名字 一个颜色
            "label" -> BasaltColors.LABEL // outer: while、break :outer
            "keyword" -> BasaltColors.KEYWORD // 当关键字用的上下文关键字：from … select、where、test、scope、take
            else -> super.getTextAttributesKey(tokenType, modifiers)
        }
    }
}

/** basalt 重编了就重启服务：切到 / 打开 .bsl 的编辑器页时（项目级）、IDE 窗口重新拿到焦点时（在终端里重编完切回来） */
class BasaltRebuildWatcher(private val project: Project) : FileEditorManagerListener {
    override fun fileOpened(source: FileEditorManager, file: VirtualFile) {
        check(file)
        if (file.fileType == BasaltFileType && !project.isDisposed) BasaltLspIntegrationProvider.refreshHighlighting(project)
    }

    override fun selectionChanged(event: FileEditorManagerEvent) {
        event.newFile?.let(::check)
    }

    private fun check(file: VirtualFile) {
        if (file.fileType == BasaltFileType && !project.isDisposed) BasaltLspIntegrationProvider.restartIfRebuilt(project)
    }
}

class BasaltActivationWatcher : ApplicationActivationListener {
    override fun applicationActivated(ideFrame: IdeFrame) {
        val project = ideFrame.project ?: return
        if (project.isDisposed) return
        val current = FileEditorManager.getInstance(project).selectedFiles.firstOrNull() ?: return
        if (current.fileType == BasaltFileType) BasaltLspIntegrationProvider.restartIfRebuilt(project)
    }
}

/** 跳到定义（Ctrl+B / Ctrl+单击）：问 basalt lsp 的 textDocument/definition，定义处所在的文件不在编辑器里也行 */
class BasaltGotoDeclarationHandler : GotoDeclarationHandler {
    override fun getGotoDeclarationTargets(source: PsiElement?, offset: Int, editor: Editor): Array<PsiElement>? {
        val file = source?.containingFile ?: return null
        val vf = file.virtualFile ?: return null
        if (vf.fileType != BasaltFileType) return null
        val client = BasaltLspIntegrationProvider.client(file.project) ?: return null
        val doc = editor.document
        val line = doc.getLineNumber(offset)
        val params = DefinitionParams(client.getDocumentIdentifier(vf), Position(line, offset - doc.getLineStartOffset(line))) // 列按 UTF-16，同 Java 的字符串
        val result = runCatching { client.sendRequestSync(DEFINITION_TIMEOUT_MS) { it.textDocumentService.definition(params) } }.getOrNull() ?: return null
        val places: List<Pair<String, Range>> =
            if (result.isLeft) result.left.map { it.uri to it.range } else result.right.map { it.targetUri to it.targetSelectionRange }
        val psi = PsiManager.getInstance(file.project)
        return places.mapNotNull { (uri, range) -> elementAt(psi, uri, range) }.toTypedArray().takeIf { it.isNotEmpty() }
    }

    private fun elementAt(psi: PsiManager, uri: String, range: Range): PsiElement? {
        val target = runCatching { VfsUtil.findFile(Path.of(URI(uri)), true) }.getOrNull() ?: return null
        val doc = FileDocumentManager.getInstance().getDocument(target) ?: return null
        val line = range.start.line.coerceIn(0, maxOf(0, doc.lineCount - 1))
        val offset = (doc.getLineStartOffset(line) + range.start.character).coerceAtMost(doc.getLineEndOffset(line))
        val targetFile = psi.findFile(target) ?: return null
        return targetFile.findElementAt(offset) ?: targetFile
    }

    private companion object {
        const val DEFINITION_TIMEOUT_MS = 3000
    }
}
