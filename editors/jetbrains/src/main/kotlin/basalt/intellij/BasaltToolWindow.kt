// basalt 工具窗口（像 Maven / Gradle 的那样）：上面一排按钮（构建、运行、热重载、测试、基准、release 档、转储、重启语言服务、设置），
// 下面列出项目里的程序（有 pub fn main 的文件）和测试（文件和里面的 test 块），各自按文件夹分层（同 Gradle / Maven / Cargo 的工具窗口：
// 文件夹带个数、只有一个文件的文件夹并成一行、一路只有一个子文件夹的压成一层；默认只展开两个分组，刷新后照旧）：双击运行，右键选命令。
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
import com.intellij.ide.CommonActionsManager
import com.intellij.ide.DefaultTreeExpander
import com.intellij.ui.ColoredTreeCellRenderer
import com.intellij.ui.PopupHandler
import com.intellij.ui.TreeSpeedSearch
import com.intellij.util.ui.tree.TreeUtil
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
import javax.swing.tree.TreePath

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

// 树上的节点：key 是刷新前后认同一个节点用的（记住哪些展开着）
private sealed interface Item {
    val key: String
    val label: String

    data class Group(val title: String, val count: Int) : Item {
        override val key get() = "group:$title"
        override val label get() = title
    }

    data class Folder(val group: String, val path: String, override val label: String, val count: Int) : Item {
        override val key get() = "folder:$group:$path"
    }

    data class Program(val file: VirtualFile, override val label: String) : Item {
        override val key get() = "program:${file.path}"
    }

    data class TestFile(val file: VirtualFile, override val label: String, val count: Int) : Item {
        override val key get() = "tests:${file.path}"
    }

    data class Test(val file: VirtualFile, val name: String) : Item {
        override val key get() = "test:${file.path}:$name"
        override val label get() = name
    }
}

// 扫到的一个入口：相对项目的路径、文件、测试块的名字（程序是空的）
private data class Entry(val rel: String, val file: VirtualFile, val tests: List<String>)

// 按路径分层的文件夹（建树用）
private class Dir {
    val dirs = sortedMapOf<String, Dir>()
    val files = ArrayList<Entry>()
    fun count(): Int = files.size + dirs.values.sumOf { it.count() }
}

private class BasaltToolWindowPanel(private val project: Project) : SimpleToolWindowPanel(true, true) {
    private val root = DefaultMutableTreeNode()
    private val model = DefaultTreeModel(root)
    private val tree = Tree(model)

    init {
        tree.isRootVisible = false
        tree.cellRenderer = Renderer()
        TreeSpeedSearch.installOn(tree, true) { path -> ((path.lastPathComponent as DefaultMutableTreeNode).userObject as? Item)?.label ?: "" } // 打字找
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
        ReadAction.nonBlocking<Pair<List<Entry>, List<Entry>>> { scan() }
            .inSmartMode(project)
            .expireWith(project)
            .finishOnUiThread(ModalityState.any()) { show(it) }
            .submit(AppExecutorUtil.getAppExecutorService())
    }

    private fun scan(): Pair<List<Entry>, List<Entry>> {
        val base = project.guessProjectDir()
        val skipped = setOf("node_modules", ".vscode-test", "build", "basalt-out", "out")
        val files = FilenameIndex.getAllFilesByExt(project, "bsl", GlobalSearchScope.projectScope(project))
            .filter { f -> generateSequence(f.parent) { it.parent }.none { it.name in skipped } }
            .sortedBy { it.path }
        val programs = ArrayList<Entry>()
        val tests = ArrayList<Entry>()
        for (f in files) {
            val text = FileDocumentManager.getInstance().getCachedDocument(f)?.charsSequence ?: VfsUtilCore.loadText(f)
            val rel = base?.let { VfsUtilCore.getRelativePath(f, it) } ?: f.name
            if (BasaltEntries.hasMain(text)) programs.add(Entry(rel, f, emptyList()))
            val ts = BasaltEntries.tests(text)
            if (ts.isNotEmpty()) tests.add(Entry(rel, f, ts.map { it.name }))
        }
        return programs to tests
    }

    private fun show(found: Pair<List<Entry>, List<Entry>>) {
        // 刷新前展开着的（第一次是空的：只展开两个分组）
        val first = root.childCount == 0
        val expanded = HashSet<String>()
        tree.getExpandedDescendants(TreePath(root))?.toList()?.forEach { path ->
            ((path.lastPathComponent as DefaultMutableTreeNode).userObject as? Item)?.let { expanded.add(it.key) }
        }
        val selectedKey = selected()?.key
        root.removeAllChildren()
        root.add(group("Programs", found.first))
        root.add(group("Tests", found.second))
        model.reload()
        TreeUtil.treeNodeTraverser(root).forEach { node ->
            val item = (node as DefaultMutableTreeNode).userObject as? Item ?: return@forEach
            val path = TreePath(node.path)
            if ((first && item is Item.Group) || item.key in expanded) tree.expandPath(path)
            if (item.key == selectedKey) tree.selectionPath = path
        }
    }

    // 一个分组：按文件夹分层
    private fun group(title: String, entries: List<Entry>): DefaultMutableTreeNode {
        val top = Dir()
        for (e in entries) {
            var d = top
            val parts = e.rel.split('/')
            for (part in parts.dropLast(1)) d = d.dirs.getOrPut(part) { Dir() }
            d.files.add(e)
        }
        val node = DefaultMutableTreeNode(Item.Group(title, entries.size))
        addChildren(node, title, "", top)
        return node
    }

    // 文件夹在前（一路只有一个子文件夹、没有文件的压成 a/b；只有一个文件、没有子文件夹的并成 a/main.bsl），文件在后
    private fun addChildren(parent: DefaultMutableTreeNode, group: String, prefix: String, dir: Dir) {
        for ((name0, sub0) in dir.dirs) {
            var name = name0
            var sub = sub0
            while (sub.files.isEmpty() && sub.dirs.size == 1) {
                val (n, d) = sub.dirs.entries.first()
                name = "$name/$n"
                sub = d
            }
            if (sub.dirs.isEmpty() && sub.files.size == 1) {
                parent.add(entryNode(sub.files[0], "$name/${sub.files[0].file.name}"))
                continue
            }
            val path = if (prefix.isEmpty()) name else "$prefix/$name"
            val folder = DefaultMutableTreeNode(Item.Folder(group, path, name, sub.count()))
            addChildren(folder, group, path, sub)
            parent.add(folder)
        }
        for (e in dir.files) parent.add(entryNode(e, e.file.name))
    }

    private fun entryNode(e: Entry, label: String): DefaultMutableTreeNode {
        if (e.tests.isEmpty()) return DefaultMutableTreeNode(Item.Program(e.file, label))
        val node = DefaultMutableTreeNode(Item.TestFile(e.file, label, e.tests.size))
        e.tests.forEach { node.add(DefaultMutableTreeNode(Item.Test(e.file, it))) }
        return node
    }

    // 定位到当前编辑器里的文件（展开到它、选中）
    private fun locate() {
        val f = FileEditorManager.getInstance(project).selectedFiles.firstOrNull() ?: return
        val node = TreeUtil.treeNodeTraverser(root).firstOrNull { n ->
            when (val item = (n as DefaultMutableTreeNode).userObject) {
                is Item.Program -> item.file == f
                is Item.TestFile -> item.file == f
                else -> false
            }
        } as? DefaultMutableTreeNode ?: return
        TreeUtil.selectNode(tree, node)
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
        is Item.Group, is Item.Folder -> {}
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
        val expander = DefaultTreeExpander(tree)
        add(CommonActionsManager.getInstance().createExpandAllAction(expander, tree))
        add(CommonActionsManager.getInstance().createCollapseAllAction(expander, tree))
        add(object : AnAction("Select Opened File", "Show the file of the current editor in the tree", AllIcons.General.Locate), DumbAware {
            override fun getActionUpdateThread() = ActionUpdateThread.EDT
            override fun actionPerformed(e: AnActionEvent) = locate()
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
                    append("  ${item.count}", SimpleTextAttributes.GRAYED_ATTRIBUTES)
                }
                is Item.Folder -> {
                    icon = AllIcons.Nodes.Folder
                    append(item.label)
                    append("  ${item.count}", SimpleTextAttributes.GRAYED_ATTRIBUTES)
                }
                is Item.Program -> {
                    icon = BasaltIcons.FILE
                    append(item.label)
                }
                is Item.TestFile -> {
                    icon = BasaltIcons.FILE
                    append(item.label)
                    append("  ${item.count} test${if (item.count == 1) "" else "s"}", SimpleTextAttributes.GRAYED_ATTRIBUTES)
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
