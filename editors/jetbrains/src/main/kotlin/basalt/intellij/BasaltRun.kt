// 运行：basalt 的运行配置（build / run / run --hot / test / bench / dump，选文件和档位）、从光标处生成配置（右键 Run、Ctrl+Shift+F10）、
// 行号旁的 ▶（pub fn main 上是运行，test / fuzz "…" 上是只跑这一个测试）、输出里 文件:行[:列] 能点开。做法照 Rust / Go 插件。
// test 的输出进测试结果视图（BasaltTestView.kt）；调试在 CLion 的原生调试器里（debug/BasaltDebug.kt，装了 Native Debugging Support 时）。
package basalt.intellij

import com.intellij.execution.ExecutionException
import com.intellij.execution.Executor
import com.intellij.execution.actions.ConfigurationContext
import com.intellij.execution.actions.LazyRunConfigurationProducer
import com.intellij.execution.configurations.CommandLineState
import com.intellij.execution.configurations.ConfigurationFactory
import com.intellij.execution.configurations.ConfigurationTypeBase
import com.intellij.execution.configurations.ConfigurationTypeUtil
import com.intellij.execution.configurations.GeneralCommandLine
import com.intellij.execution.configurations.RunConfiguration
import com.intellij.execution.configurations.RunConfigurationBase
import com.intellij.execution.configurations.RunConfigurationOptions
import com.intellij.execution.configurations.RunProfileState
import com.intellij.execution.configurations.RuntimeConfigurationError
import com.intellij.execution.filters.Filter
import com.intellij.execution.filters.OpenFileHyperlinkInfo
import com.intellij.execution.lineMarker.RunLineMarkerContributor
import com.intellij.execution.process.KillableColoredProcessHandler
import com.intellij.execution.process.ProcessHandler
import com.intellij.execution.process.ProcessTerminatedListener
import com.intellij.execution.runners.ExecutionEnvironment
import com.intellij.execution.testframework.sm.SMTestRunnerConnectionUtil
import com.intellij.execution.ui.ConsoleView
import com.intellij.icons.AllIcons
import com.intellij.openapi.fileChooser.FileChooserDescriptorFactory
import com.intellij.openapi.options.SettingsEditor
import com.intellij.openapi.project.Project
import com.intellij.openapi.ui.ComboBox
import com.intellij.openapi.ui.TextFieldWithBrowseButton
import com.intellij.openapi.util.Ref
import com.intellij.openapi.vfs.LocalFileSystem
import com.intellij.psi.PsiElement
import com.intellij.psi.TokenType
import com.intellij.psi.tree.IElementType
import com.intellij.ui.components.JBCheckBox
import com.intellij.ui.components.JBTextField
import com.intellij.ui.dsl.builder.AlignX
import com.intellij.ui.dsl.builder.panel
import com.intellij.util.execution.ParametersListUtil
import java.nio.charset.StandardCharsets
import java.nio.file.Path
import javax.swing.JComponent

// ---------------------------------------------------------------- 文件里的入口：pub fn main 和 test / fuzz 块

/** 一个 test / fuzz "名字" … { … } 块：名字、关键字的位置、块的范围 */
data class BasaltTest(val name: String, val keywordOffset: Int, val start: Int, val end: Int)

object BasaltEntries {
    private data class Tok(val type: IElementType, val start: Int, val end: Int)

    private fun CharSequence.at(t: Tok): String = subSequence(t.start, t.end).toString()

    private fun tokens(text: CharSequence): List<Tok> {
        val out = ArrayList<Tok>()
        val lexer = BasaltLexer()
        lexer.start(text)
        while (lexer.tokenType != null) {
            val t = lexer.tokenType!!
            if (t != TokenType.WHITE_SPACE && t !in BasaltTokens.COMMENTS) out.add(Tok(t, lexer.tokenStart, lexer.tokenEnd))
            lexer.advance()
        }
        return out
    }

    /** 根文件里有没有 pub fn main（顶层的） */
    fun hasMain(text: CharSequence): Boolean = mainOffset(text) >= 0

    /** pub fn main 里 main 的位置，没有是 -1 */
    fun mainOffset(text: CharSequence): Int {
        val ts = tokens(text)
        var depth = 0
        for (i in ts.indices) {
            val t = ts[i]
            if (t.type == BasaltTokens.LBRACE) depth++ else if (t.type == BasaltTokens.RBRACE) depth--
            if (depth == 0 && i >= 2 && t.type == BasaltTokens.FUNCTION_DECLARATION && text.at(t) == "main" && text.at(ts[i - 1]) == "fn" && text.at(ts[i - 2]) == "pub")
                return t.start
        }
        return -1
    }

    /** 顶层的 test "名字" { … }、表测试 test "名字" for (…) |c| { … }、模糊测试块 fuzz "名字" |data| { … }（basalt test 跑它的语料） */
    fun tests(text: CharSequence): List<BasaltTest> {
        val ts = tokens(text)
        val out = ArrayList<BasaltTest>()
        var depth = 0
        var i = 0
        while (i < ts.size) {
            val t = ts[i]
            if (depth == 0 && t.type == BasaltTokens.KEYWORD && (text.at(t) == "test" || text.at(t) == "fuzz") && i + 1 < ts.size &&
                ts[i + 1].type == BasaltTokens.STRING
            ) {
                // 名字后面到块的 {：表测试的 for (…) |c|、模糊测试的 |data| 里没有 {
                var open = i + 2
                while (open < ts.size && ts[open].type != BasaltTokens.LBRACE && ts[open].type != BasaltTokens.RBRACE) open++
                if (open >= ts.size || ts[open].type != BasaltTokens.LBRACE) {
                    i++
                    continue
                }
                var d = 0
                var j = open
                while (j < ts.size) {
                    if (ts[j].type == BasaltTokens.LBRACE) d++ else if (ts[j].type == BasaltTokens.RBRACE && --d == 0) break
                    j++
                }
                val end = if (j < ts.size) ts[j].end else text.length
                out.add(BasaltTest(unquote(text.at(ts[i + 1])), t.start, t.start, end))
                i = j + 1
                continue
            }
            if (t.type == BasaltTokens.LBRACE) depth++ else if (t.type == BasaltTokens.RBRACE) depth--
            i++
        }
        return out
    }

    /** "…" 的内容（测试名里常见的转义：\" 和 \\） */
    fun unquote(s: String): String {
        val body = s.removePrefix("\"").removeSuffix("\"")
        val b = StringBuilder()
        var k = 0
        while (k < body.length) {
            if (body[k] == '\\' && k + 1 < body.length) {
                b.append(
                    when (body[k + 1]) { 'n' -> '\n'; 't' -> '\t'; else -> body[k + 1] }
                )
                k += 2
            } else {
                b.append(body[k++])
            }
        }
        return b.toString()
    }
}

// ---------------------------------------------------------------- 运行配置

/** basalt 的子命令：id 存进配置，args 是文件前面的参数 */
enum class BasaltCommand(val id: String, val title: String, val args: List<String>, val optimizable: Boolean) {
    RUN("run", "Run", listOf("run"), true),
    RUN_HOT("run-hot", "Run with hot reload", listOf("run", "--hot"), true),
    TEST("test", "Test", listOf("test"), true),
    BENCH("bench", "Benchmark", listOf("bench"), false), // 本来就是 -O2
    BUILD("build", "Build", listOf("build"), true),
    DUMP_TOKENS("dump-tokens", "Dump tokens", listOf("dump", "tokens"), false),
    DUMP_LLVM("dump-llvm", "Dump LLVM IR", listOf("dump", "llvm"), true),
    DUMP_C_IMPORT("dump-c-import", "Dump C import", listOf("dump", "c-import"), false);

    override fun toString(): String = title

    companion object {
        fun of(id: String?): BasaltCommand = entries.firstOrNull { it.id == id } ?: RUN
    }
}

class BasaltConfigurationType : ConfigurationTypeBase(ID, "basalt", "Build, run or test a basalt program", BasaltIcons.FILE) {
    init {
        addFactory(BasaltConfigurationFactory(this))
    }

    val factory: ConfigurationFactory get() = configurationFactories[0]

    companion object {
        const val ID = "BasaltRunConfiguration"
    }
}

class BasaltConfigurationFactory(type: BasaltConfigurationType) : ConfigurationFactory(type) {
    override fun getId(): String = BasaltConfigurationType.ID
    override fun createTemplateConfiguration(project: Project): RunConfiguration = BasaltRunConfiguration(project, this, "basalt")
    override fun getOptionsClass(): Class<out BasaltRunOptions> = BasaltRunOptions::class.java
}

class BasaltRunOptions : RunConfigurationOptions() {
    var command by string(BasaltCommand.RUN.id)
    var file by string("")
    var release by property(false)
    var testFilter by string("")   // test：只跑名字里含它的
    var programArgs by string("")  // run：传给程序的参数
}

class BasaltRunConfiguration(project: Project, factory: ConfigurationFactory, name: String) :
    RunConfigurationBase<BasaltRunOptions>(project, factory, name) {

    public override fun getOptions(): BasaltRunOptions = super.getOptions() as BasaltRunOptions

    var command: BasaltCommand
        get() = BasaltCommand.of(options.command)
        set(v) { options.command = v.id }
    var file: String
        get() = options.file.orEmpty()
        set(v) { options.file = v }
    var release: Boolean
        get() = options.release
        set(v) { options.release = v }
    var testFilter: String
        get() = options.testFilter.orEmpty()
        set(v) { options.testFilter = v }
    var programArgs: String
        get() = options.programArgs.orEmpty()
        set(v) { options.programArgs = v }

    override fun getConfigurationEditor(): SettingsEditor<out RunConfiguration> = BasaltRunSettingsEditor()

    override fun checkConfiguration() {
        if (file.isBlank()) throw RuntimeConfigurationError("Choose a .bsl file")
        if (BasaltSettings.getInstance().resolveExecutable(project) == null) throw RuntimeConfigurationError("basalt executable not found (Settings | Languages & Frameworks | basalt)")
    }

    /** basalt 的命令行：命令 文件 [--release] [-- 测试筛选 / 程序参数] */
    fun commandLine(): GeneralCommandLine {
        val exe = BasaltSettings.getInstance().resolveExecutable(project)
            ?: throw ExecutionException("basalt executable not found: set it in Settings | Languages & Frameworks | basalt")
        val cl = GeneralCommandLine(exe.toString()).withParameters(command.args + file).withCharset(StandardCharsets.UTF_8)
        project.basePath?.let { cl.withWorkingDirectory(Path.of(it)) }
        if (release && command.optimizable) cl.addParameter("--release")
        // 测试结果视图读一行一个的 JSON 事件；标准错误和标准输出进同一个管道，失败的说明和事件才不乱
        if (command == BasaltCommand.TEST) cl.withParameters("--format=json").withRedirectErrorStream(true)
        when (command) {
            BasaltCommand.TEST, BasaltCommand.BENCH -> if (testFilter.isNotEmpty()) cl.addParameters("--", testFilter)
            BasaltCommand.RUN, BasaltCommand.RUN_HOT -> if (programArgs.isNotBlank()) {
                cl.addParameter("--")
                cl.addParameters(ParametersListUtil.parse(programArgs))
            }
            else -> {}
        }
        return cl
    }

    override fun getState(executor: Executor, environment: ExecutionEnvironment): RunProfileState = object : CommandLineState(environment) {
        init {
            addConsoleFilters(BasaltLocationFilter(project))
        }

        override fun startProcess(): ProcessHandler {
            val handler = KillableColoredProcessHandler(commandLine())
            ProcessTerminatedListener.attach(handler)
            return handler
        }

        override fun createConsole(executor: Executor): ConsoleView? {
            if (command != BasaltCommand.TEST) return super.createConsole(executor)
            val properties = BasaltTestConsoleProperties(this@BasaltRunConfiguration, executor)
            return SMTestRunnerConnectionUtil.createConsole(BasaltTestConsoleProperties.FRAMEWORK, properties).apply {
                addMessageFilter(BasaltLocationFilter(project))
            }
        }
    }

    fun suggestedName(): String {
        val stem = Path.of(file).fileName?.toString()?.removeSuffix(".bsl") ?: "basalt"
        return when {
            command == BasaltCommand.TEST && testFilter.isNotEmpty() -> "test $stem: $testFilter"
            else -> "${command.args.joinToString(" ")} $stem" + if (release && command.optimizable) " (release)" else ""
        }
    }
}

class BasaltRunSettingsEditor : SettingsEditor<BasaltRunConfiguration>() {
    private val command = ComboBox(BasaltCommand.entries.toTypedArray())
    private val file = TextFieldWithBrowseButton().apply {
        addBrowseFolderListener(null, FileChooserDescriptorFactory.singleFile().withExtensionFilter("bsl").withTitle("Select a basalt File"))
    }
    private val release = JBCheckBox("Release (optimized)")
    private val filter = JBTextField()
    private val args = JBTextField()

    override fun createEditor(): JComponent = panel {
        row("Command:") { cell(command) }
        row("File:") { cell(file).align(AlignX.FILL) }
        row { cell(release) }
        row("Test filter:") { cell(filter).align(AlignX.FILL).comment("Only tests whose name contains this (test)") }
        row("Program arguments:") { cell(args).align(AlignX.FILL).comment("Passed to the program (run)") }
    }

    override fun resetEditorFrom(c: BasaltRunConfiguration) {
        command.selectedItem = c.command
        file.text = c.file
        release.isSelected = c.release
        filter.text = c.testFilter
        args.text = c.programArgs
    }

    override fun applyEditorTo(c: BasaltRunConfiguration) {
        c.command = command.selectedItem as? BasaltCommand ?: BasaltCommand.RUN
        c.file = file.text.trim()
        c.release = release.isSelected
        c.testFilter = filter.text
        c.programArgs = args.text
    }
}

// ---------------------------------------------------------------- 从光标处生成：在 test 块里就是这个测试，否则有 main 就运行，否则跑整个文件的测试

class BasaltRunConfigurationProducer : LazyRunConfigurationProducer<BasaltRunConfiguration>() {
    override fun getConfigurationFactory(): ConfigurationFactory =
        ConfigurationTypeUtil.findConfigurationType(BasaltConfigurationType::class.java).factory

    private data class Target(val command: BasaltCommand, val file: String, val filter: String)

    private fun target(context: ConfigurationContext): Target? {
        val element = context.psiLocation ?: return null
        val psiFile = element.containingFile ?: return null
        if (psiFile.fileType != BasaltFileType) return null
        val vf = psiFile.virtualFile ?: return null
        val text = psiFile.viewProvider.contents
        val offset = element.textRange.startOffset
        BasaltEntries.tests(text).firstOrNull { offset in it.start until it.end }?.let { return Target(BasaltCommand.TEST, vf.path, it.name) }
        if (BasaltEntries.hasMain(text)) return Target(BasaltCommand.RUN, vf.path, "")
        if (BasaltEntries.tests(text).isNotEmpty()) return Target(BasaltCommand.TEST, vf.path, "")
        return null
    }

    override fun setupConfigurationFromContext(configuration: BasaltRunConfiguration, context: ConfigurationContext, sourceElement: Ref<PsiElement>): Boolean {
        val t = target(context) ?: return false
        configuration.command = t.command
        configuration.file = t.file
        configuration.testFilter = t.filter
        configuration.name = configuration.suggestedName()
        return true
    }

    override fun isConfigurationFromContext(configuration: BasaltRunConfiguration, context: ConfigurationContext): Boolean {
        val t = target(context) ?: return false
        return configuration.command == t.command && configuration.file == t.file && configuration.testFilter == t.filter
    }
}

// ---------------------------------------------------------------- 行号旁的 ▶

class BasaltRunLineMarkerContributor : RunLineMarkerContributor() {
    override fun getInfo(element: PsiElement): Info? {
        val type = element.node?.elementType ?: return null
        val text = element.text
        val isMain = type == BasaltTokens.FUNCTION_DECLARATION && text == "main" && BasaltEntries.mainOffset(element.containingFile.viewProvider.contents) == element.textRange.startOffset
        val isTest = type == BasaltTokens.KEYWORD && (text == "test" || text == "fuzz") &&
            BasaltEntries.tests(element.containingFile.viewProvider.contents).any { it.keywordOffset == element.textRange.startOffset }
        return when {
            isMain -> withExecutorActions(AllIcons.RunConfigurations.TestState.Run)
            isTest -> withExecutorActions(AllIcons.RunConfigurations.TestState.Run)
            else -> null
        }
    }
}

// ---------------------------------------------------------------- 输出里的位置：path:line:col: error[CODE]: …

class BasaltLocationFilter(private val project: Project) : Filter {
    override fun applyFilter(line: String, entireLength: Int): Filter.Result? {
        val m = PATTERN.find(line) ?: return null
        val path = m.groupValues[1]
        val file = LocalFileSystem.getInstance().findFileByPath(path.replace('\\', '/')) ?: return null
        val lineNo = m.groupValues[2].toInt() - 1
        val col = m.groupValues[3].toIntOrNull()?.minus(1) ?: 0
        val start = entireLength - line.length + m.range.first
        val end = start + m.value.length
        return Filter.Result(start, end, OpenFileHyperlinkInfo(project, file, lineNo, col))
    }

    companion object {
        // 编译器的诊断 C:/a/b.bsl:3:7: error[S003]: …、测试的 tests.bsl:6: #expect(…) failed 和 FAIL 名字  (tests.bsl:5)（Windows 的盘符里也有冒号）
        val PATTERN = Regex("""((?:[A-Za-z]:)?[^:\s(][^:\n(]*\.bsl):(\d+)(?::(\d+))?""")
    }
}
