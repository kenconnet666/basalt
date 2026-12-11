// basalt 工具窗口（像 Maven / Gradle 的那样）：上面一排按钮（构建、运行、热重载、测试、基准、release 档、转储、重启语言服务、设置），
// 下面列出项目里的程序（有 pub fn main 的文件）和测试（文件和里面的 test 块）：双击运行，右键选命令。
// 命令都经运行配置执行（临时配置，出现在运行小部件里，输出在 Run 窗口、位置能点开）。
package basalt.intellij

import com.intellij.execution.ProgramRunnerUtil
import com.intellij.execution.RunManager
import com.intellij.execution.configurations.ConfigurationTypeUtil
import com.intellij.execution.executors.DefaultRunExecutor
import com.intellij.icons.AllIcons
import com.intellij.ide.util.PropertiesComponent
import com.intellij.openapi.actionSystem.ActionManager
import com.intellij.openapi.actionSystem.ActionPlaces
import com.intellij.openapi.actionSystem.ActionUpdateThread
import com.intellij.openapi.actionSystem.AnAction
import com.intellij.openapi.actionSystem.AnActionEvent
import com.intellij.openapi.actionSystem.DefaultActionGroup
import com.intellij.openapi.actionSystem.Separator
import com.intellij.openapi.actionSystem.ToggleAction
import com.intellij.openapi.application.ModalityState
import com.intellij.openapi.application.ReadAction
import com.intellij.openapi.fileEditor.FileDocumentManager
import com.intellij.openapi.fileEditor.FileEditorManager
import com.intellij.openapi.options.ShowSettingsUtil
import com.intellij.openapi.project.DumbAware
import com.intellij.openapi.project.Project
import com.intellij.openapi.project.guessProjectDir
import com.intellij.openapi.ui.SimpleToolWindowPanel
import com.intellij.openapi.vfs.VfsUtilCore
import com.intellij.openapi.vfs.VirtualFile
import com.intellij.openapi.wm.ToolWindow
import com.intellij.openapi.wm.ToolWindowFactory
import com.intellij.platform.lsp.api.LspClientManager
import com.intellij.psi.search.FilenameIndex
import com.intellij.psi.search.GlobalSearchScope
import com.intellij.ui.ColoredTreeCellRenderer
import com.intellij.ui.PopupHandler
import com.intellij.ui.ScrollPaneFactory
import com.intellij.ui.SimpleTextAttributes
import com.intellij.ui.content.ContentFactory
import com.intellij.ui.treeStructure.Tree
import com.intellij.util.concurrency.AppExecutorUtil
import java.awt.event.MouseAdapter
import java.awt.event.MouseEvent
import javax.swing.JTree
import javax.swing.tree.DefaultMutableTreeNode
import javax.swing.tree.DefaultTreeModel

/** 用运行配置执行一个 basalt 命令（临时配置：在运行小部件里能重跑） */
object BasaltRunner {
    fun run(project: Project, command: BasaltCommand, file: String, filter: String = "") {
        val factory = ConfigurationTypeUtil.findConfigurationType(BasaltConfigurationType::class.java).factory
        val runManager = RunManager.getInstance(project)
        val settings = runManager.createConfiguration("basalt", factory)
        val c = settings.configuration as BasaltRunConfiguration
        c.command = command
        c.file = file
        c.testFilter = filter
        c.release = releaseMode(project)
        settings.name = c.suggestedName()
        runManager.setTemporaryConfiguration(settings)
        ProgramRunnerUtil.executeConfiguration(settings, DefaultRunExecutor.getRunExecutorInstance())
    }

    // 工具窗口的 release 开关，按项目记住
    private const val RELEASE_KEY = "basalt.toolwindow.release"
    fun releaseMode(project: Project): Boolean = PropertiesComponent.getInstance(project).getBoolean(RELEASE_KEY, false)
    fun setReleaseMode(project: Project, on: Boolean) = PropertiesComponent.getInstance(project).setValue(RELEASE_KEY, on, false)
}

class BasaltToolWindowFactory : ToolWindowFactory, DumbAware {
    override fun createToolWindowContent(project: Project, toolWindow: ToolWindow) {
        val panel = BasaltToolWindowPanel(project)
        toolWindow.contentManager.addContent(ContentFactory.getInstance().createContent(panel, "", false))
        panel.refresh()
    }
}

// 树上的节点
private sealed interface Item {
    data class Group(val title: String) : Item
    data class Program(val file: VirtualFile, val label: String) : Item
    data class TestFile(val file: VirtualFile, val label: String) : Item
    data class Test(val file: VirtualFile, val name: String) : Item
}

private class BasaltToolWindowPanel(private val project: Project) : SimpleToolWindowPanel(true, true) {
    private val root = DefaultMutableTreeNode()
    private val model = DefaultTreeModel(root)
    private val tree = Tree(model)

    init {
        tree.isRootVisible = false
        tree.cellRenderer = Renderer()
        tree.emptyText.text = "No basalt programs or tests in this project"
        tree.addMouseListener(object : MouseAdapter() {
            override fun mouseClicked(e: MouseEvent) {
                if (e.clickCount == 2 && e.button == MouseEvent.BUTTON1) selected()?.let { runDefault(it) }
            }
        })
        PopupHandler.installPopupMenu(tree, contextGroup(), ActionPlaces.TOOLWINDOW_POPUP)
        val toolbar = ActionManager.getInstance().createActionToolbar(ActionPlaces.TOOLWINDOW_TOOLBAR_BAR, toolbarGroup(), true)
        toolbar.targetComponent = this
        setToolbar(toolbar.component)
        setContent(ScrollPaneFactory.createScrollPane(tree))
    }

    // ------------------------------------------------ 列出程序和测试（后台读、智能模式下用文件名索引）

    fun refresh() {
        ReadAction.nonBlocking<List<Item>> { scan() }
            .inSmartMode(project)
            .expireWith(project)
            .finishOnUiThread(ModalityState.any()) { show(it) }
            .submit(AppExecutorUtil.getAppExecutorService())
    }

    private fun scan(): List<Item> {
        val base = project.guessProjectDir()
        val skipped = setOf("node_modules", ".vscode-test", "build", "basalt-out", "out")
        val files = FilenameIndex.getAllFilesByExt(project, "bsl", GlobalSearchScope.projectScope(project))
            .filter { f -> generateSequence(f.parent) { it.parent }.none { it.name in skipped } }
            .sortedBy { it.path }
        val programs = ArrayList<Item>()
        val tests = ArrayList<Item>()
        for (f in files) {
            val text = FileDocumentManager.getInstance().getCachedDocument(f)?.charsSequence ?: VfsUtilCore.loadText(f)
            val label = base?.let { VfsUtilCore.getRelativePath(f, it) } ?: f.name
            if (BasaltEntries.hasMain(text)) programs.add(Item.Program(f, label))
            val ts = BasaltEntries.tests(text)
            if (ts.isNotEmpty()) {
                tests.add(Item.TestFile(f, label))
                ts.forEach { tests.add(Item.Test(f, it.name)) }
            }
        }
        return listOf<Item>(Item.Group("Programs")) + programs + Item.Group("Tests") + tests
    }

    private fun show(items: List<Item>) {
        root.removeAllChildren()
        var group: DefaultMutableTreeNode? = null
        var testFile: DefaultMutableTreeNode? = null
        for (item in items) {
            when (item) {
                is Item.Group -> group = DefaultMutableTreeNode(item).also { root.add(it) }
                is Item.Program -> group?.add(DefaultMutableTreeNode(item))
                is Item.TestFile -> testFile = DefaultMutableTreeNode(item).also { group?.add(it) }
                is Item.Test -> testFile?.add(DefaultMutableTreeNode(item))
            }
        }
        model.reload()
        for (i in 0 until tree.rowCount) tree.expandRow(i)
    }

    // ------------------------------------------------ 命令

    private fun selected(): Item? = (tree.selectionPath?.lastPathComponent as? DefaultMutableTreeNode)?.userObject as? Item

    /** 命令作用的文件：树上选中的，否则当前编辑器里的 .bsl */
    private fun targetFile(): VirtualFile? = when (val s = selected()) {
        is Item.Program -> s.file
        is Item.TestFile -> s.file
        is Item.Test -> s.file
        else -> FileEditorManager.getInstance(project).selectedFiles.firstOrNull { it.fileType == BasaltFileType }
    }

    private fun runDefault(item: Item) = when (item) {
        is Item.Program -> BasaltRunner.run(project, BasaltCommand.RUN, item.file.path)
        is Item.TestFile -> BasaltRunner.run(project, BasaltCommand.TEST, item.file.path)
        is Item.Test -> BasaltRunner.run(project, BasaltCommand.TEST, item.file.path, item.name)
        is Item.Group -> {}
    }

    private inner class CommandAction(private val command: BasaltCommand, icon: javax.swing.Icon) :
        AnAction(command.title, "basalt ${command.args.joinToString(" ")} on the selected or current file", icon), DumbAware {
        override fun getActionUpdateThread() = ActionUpdateThread.EDT
        override fun update(e: AnActionEvent) {
            e.presentation.isEnabled = targetFile() != null
        }

        override fun actionPerformed(e: AnActionEvent) {
            val f = targetFile() ?: return
            val filter = (selected() as? Item.Test)?.name.takeIf { command == BasaltCommand.TEST }.orEmpty()
            BasaltRunner.run(project, command, f.path, filter)
        }
    }

    private fun toolbarGroup() = DefaultActionGroup().apply {
        add(object : AnAction("Refresh", "Find programs and tests again", AllIcons.Actions.Refresh), DumbAware {
            override fun actionPerformed(e: AnActionEvent) = refresh()
        })
        add(Separator.getInstance())
        add(CommandAction(BasaltCommand.BUILD, AllIcons.Actions.Compile))
        add(CommandAction(BasaltCommand.RUN, AllIcons.Actions.Execute))
        add(CommandAction(BasaltCommand.RUN_HOT, AllIcons.Actions.Refresh))
        add(CommandAction(BasaltCommand.TEST, AllIcons.RunConfigurations.TestState.Run))
        add(CommandAction(BasaltCommand.BENCH, AllIcons.Actions.Profile))
        add(object : ToggleAction("Release", "Build, run and test optimized", AllIcons.Actions.Lightning), DumbAware {
            override fun getActionUpdateThread() = ActionUpdateThread.BGT
            override fun isSelected(e: AnActionEvent) = BasaltRunner.releaseMode(project)
            override fun setSelected(e: AnActionEvent, state: Boolean) = BasaltRunner.setReleaseMode(project, state)
        })
        add(Separator.getInstance())
        add(DefaultActionGroup("Dump", true).apply {
            templatePresentation.icon = AllIcons.Actions.ShowCode
            add(CommandAction(BasaltCommand.DUMP_TOKENS, AllIcons.Actions.ShowCode))
            add(CommandAction(BasaltCommand.DUMP_LLVM, AllIcons.Actions.ShowCode))
            add(CommandAction(BasaltCommand.DUMP_C_IMPORT, AllIcons.Actions.ShowCode))
        })
        add(Separator.getInstance())
        add(object : AnAction("Restart Language Server", "Restart basalt lsp", AllIcons.Actions.Restart), DumbAware {
            override fun actionPerformed(e: AnActionEvent) =
                LspClientManager.getInstance(project).stopAndRestartClientsIfNeeded(BasaltLspIntegrationProvider::class.java)
        })
        add(object : AnAction("Settings", "basalt settings", AllIcons.General.Settings), DumbAware {
            override fun actionPerformed(e: AnActionEvent) = ShowSettingsUtil.getInstance().showSettingsDialog(project, BasaltConfigurable::class.java)
        })
    }

    private fun contextGroup() = DefaultActionGroup().apply {
        add(CommandAction(BasaltCommand.RUN, AllIcons.Actions.Execute))
        add(CommandAction(BasaltCommand.RUN_HOT, AllIcons.Actions.Refresh))
        add(CommandAction(BasaltCommand.TEST, AllIcons.RunConfigurations.TestState.Run))
        add(CommandAction(BasaltCommand.BUILD, AllIcons.Actions.Compile))
    }

    private class Renderer : ColoredTreeCellRenderer() {
        override fun customizeCellRenderer(tree: JTree, value: Any?, selected: Boolean, expanded: Boolean, leaf: Boolean, row: Int, hasFocus: Boolean) {
            when (val item = (value as? DefaultMutableTreeNode)?.userObject as? Item) {
                is Item.Group -> {
                    icon = if (item.title == "Programs") AllIcons.Nodes.Module else AllIcons.Nodes.TestSourceFolder
                    append(item.title, SimpleTextAttributes.REGULAR_BOLD_ATTRIBUTES)
                }
                is Item.Program -> {
                    icon = BasaltIcons.FILE
                    append(item.label)
                }
                is Item.TestFile -> {
                    icon = BasaltIcons.FILE
                    append(item.label)
                }
                is Item.Test -> {
                    icon = AllIcons.RunConfigurations.TestState.Run
                    append(item.name)
                }
                null -> {}
            }
        }
    }

}
