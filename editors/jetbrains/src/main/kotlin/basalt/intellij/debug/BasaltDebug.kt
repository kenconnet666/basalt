// 调试：run / test 共用 CIDR 的原生调试面板、行断点和启动配置。
// 先后台编译并查询 basalt env，有自研适配器就走 DAP，否则沿用 CLion 的 LLDB 和格式化器。
// 只有装了 Native Debugging Support 的 IDE 才加载这个内容模块（resources/basalt.debug.xml）。
package basalt.intellij.debug

import basalt.intellij.BasaltCommand
import basalt.intellij.BasaltFileType
import basalt.intellij.BasaltLocationFilter
import basalt.intellij.BasaltRunConfiguration
import basalt.intellij.BasaltSettings
import com.google.gson.JsonParser
import com.intellij.execution.DefaultExecutionResult
import com.intellij.execution.ExecutionException
import com.intellij.execution.configurations.GeneralCommandLine
import com.intellij.execution.configurations.RunProfile
import com.intellij.execution.configurations.RunProfileState
import com.intellij.execution.configurations.RunnerSettings
import com.intellij.execution.executors.DefaultDebugExecutor
import com.intellij.execution.filters.Filter
import com.intellij.execution.filters.TextConsoleBuilder
import com.intellij.execution.filters.TextConsoleBuilderFactory
import com.intellij.execution.process.CapturingProcessHandler
import com.intellij.execution.process.NopProcessHandler
import com.intellij.execution.process.ProcessTerminatedListener
import com.intellij.execution.runners.AsyncProgramRunner
import com.intellij.execution.runners.ExecutionEnvironment
import com.intellij.execution.runners.RunContentBuilder
import com.intellij.execution.ui.ConsoleViewContentType
import com.intellij.execution.ui.RunContentDescriptor
import com.intellij.openapi.application.ApplicationManager
import com.intellij.openapi.application.ModalityState
import com.intellij.openapi.fileTypes.FileType
import com.intellij.openapi.progress.ProgressIndicator
import com.intellij.openapi.progress.ProgressManager
import com.intellij.openapi.progress.Task
import com.intellij.openapi.project.Project
import com.intellij.openapi.util.text.StringUtil
import com.intellij.util.execution.ParametersListUtil
import com.intellij.xdebugger.XDebugProcess
import com.intellij.xdebugger.XDebugProcessStarter
import com.intellij.xdebugger.XDebugSession
import com.intellij.xdebugger.XDebuggerManager
import com.jetbrains.cidr.ArchitectureType
import com.jetbrains.cidr.execution.debugger.backend.DebuggerDriver
import com.jetbrains.cidr.execution.debugger.backend.dap.DapDriverConfiguration
import com.jetbrains.cidr.execution.debugger.backend.dap.DapRequestType
import com.jetbrains.cidr.execution.Installer
import com.jetbrains.cidr.execution.RunParameters
import com.jetbrains.cidr.execution.TrivialInstaller
import com.jetbrains.cidr.execution.debugger.CidrDebugProcess
import com.jetbrains.cidr.execution.debugger.CidrDebugProcessConfigurator
import com.jetbrains.cidr.execution.debugger.CidrLocalDebugProcess
import com.jetbrains.cidr.execution.debugger.backend.DebuggerDriverConfiguration
import com.jetbrains.cidr.execution.debugger.backend.lldb.LLDBDriver
import com.jetbrains.cidr.execution.debugger.backend.lldb.LLDBDriverConfiguration
import com.jetbrains.cidr.execution.debugger.breakpoints.CidrLineBreakpointFileTypesProvider
import org.jetbrains.concurrency.AsyncPromise
import org.jetbrains.concurrency.Promise
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path

// ---------------------------------------------------------------- 调试运行器：先编、再调

class BasaltDebugRunner : AsyncProgramRunner<RunnerSettings>() {
    override fun getRunnerId(): String = "BasaltDebugRunner"

    // 能调的是编出程序的命令：run（热重载的 run 也按普通的调）和 test
    override fun canRun(executorId: String, profile: RunProfile): Boolean =
        executorId == DefaultDebugExecutor.EXECUTOR_ID && profile is BasaltRunConfiguration &&
            profile.command in setOf(BasaltCommand.RUN, BasaltCommand.RUN_HOT, BasaltCommand.TEST)

    override fun execute(environment: ExecutionEnvironment, state: RunProfileState): Promise<RunContentDescriptor?> {
        val config = environment.runProfile as BasaltRunConfiguration
        val project = environment.project
        val result = AsyncPromise<RunContentDescriptor?>()
        val basalt = BasaltSettings.getInstance().resolveExecutable(project)
            ?: throw ExecutionException("basalt executable not found: set it in Settings | Languages & Frameworks | basalt")
        // 编译在后台（几秒到几十秒），编完回到界面线程起调试会话
        ProgressManager.getInstance().run(object : Task.Backgroundable(project, "Building ${Path.of(config.file).fileName} for debugging", true) {
            override fun run(indicator: ProgressIndicator) {
                val build = build(basalt, config, project)
                val tools = if (build.exe != null) tools(basalt, project) else null
                ApplicationManager.getApplication().invokeLater({
                    try {
                        result.setResult(
                            if (build.exe == null) showBuildFailure(environment, build.output)
                            else startSession(environment, config, build.exe, tools)
                        )
                    } catch (e: Throwable) {
                        result.setError(e)
                    }
                }, ModalityState.any())
            }

            override fun onThrowable(error: Throwable) {
                result.setError(error)
            }
        })
        return result
    }

    private class Build(val exe: Path?, val output: String)

    /** basalt build 文件 [--tests] [--release]：成功时标准输出的最后一行是程序的路径（相对它的工作目录，就是项目的文件夹） */
    private fun build(basalt: Path, config: BasaltRunConfiguration, project: Project): Build {
        val cl = GeneralCommandLine(basalt.toString(), "build", config.file).withCharset(StandardCharsets.UTF_8)
        val dir = project.basePath?.let { Path.of(it) }
        dir?.let { cl.withWorkingDirectory(it) }
        if (config.command == BasaltCommand.TEST) cl.addParameter("--tests")
        if (config.release) cl.addParameter("--release") // release 档也带调试信息，只是优化过
        val out = CapturingProcessHandler(cl).runProcess()
        val exe = out.stdoutLines.lastOrNull()?.trim()?.takeIf { out.exitCode == 0 && it.isNotEmpty() }
            ?.let { dir?.resolve(it) ?: Path.of(it) }
        return Build(exe?.takeIf { Files.isRegularFile(it) }, out.stderr + out.stdout)
    }

    private class Tools(val adapter: String?, val formatters: String?)

    private fun tools(basalt: Path, project: Project): Tools? = try {
        val cl = GeneralCommandLine(basalt.toString(), "env").withCharset(StandardCharsets.UTF_8)
        project.basePath?.let { cl.withWorkingDirectory(Path.of(it)) }
        val out = CapturingProcessHandler(cl).runProcess(10_000)
        val env = JsonParser.parseString(out.stdout).asJsonObject
        fun file(key: String) = env.get(key)?.asString?.takeIf { Files.isRegularFile(Path.of(it)) }
        Tools(file("dap"), file("lldb_formatters"))
    } catch (_: Exception) {
        null
    }

    /** 编不过：编译器的输出放进一个控制台（位置能点开），不起调试器 */
    private fun showBuildFailure(environment: ExecutionEnvironment, output: String): RunContentDescriptor? {
        val console = TextConsoleBuilderFactory.getInstance().createBuilder(environment.project).apply {
            addFilter(BasaltLocationFilter(environment.project))
        }.console
        console.print(output.ifBlank { "basalt build failed\n" }, ConsoleViewContentType.ERROR_OUTPUT)
        val handler = NopProcessHandler()
        console.attachToProcess(handler)
        handler.startNotify()
        handler.destroyProcess()
        return RunContentBuilder(DefaultExecutionResult(console, handler), environment).showRunContent(environment.contentToReuse)
    }

    private fun startSession(environment: ExecutionEnvironment, config: BasaltRunConfiguration, exe: Path, tools: Tools?): RunContentDescriptor? {
        val project = environment.project
        val cl = GeneralCommandLine(exe.toString()).withCharset(StandardCharsets.UTF_8)
        project.basePath?.let { cl.withWorkingDirectory(Path.of(it)) }
        when (config.command) {
            BasaltCommand.TEST -> if (config.testFilter.isNotEmpty()) cl.addParameter(config.testFilter) // 测试程序的参数是名字片段
            else -> if (config.programArgs.isNotBlank()) cl.addParameters(ParametersListUtil.parse(config.programArgs))
        }
        val driver = tools?.adapter?.let { BasaltDapDriver(project, it) } ?: BasaltLLDBDriverConfiguration()
        val parameters = BasaltDebugRunParameters(cl, driver, tools?.formatters?.takeIf { driver is BasaltLLDBDriverConfiguration })
        val consoleBuilder = TextConsoleBuilderFactory.getInstance().createBuilder(project).apply { addFilter(BasaltLocationFilter(project)) }
        val starter = object : XDebugProcessStarter() {
            override fun start(session: XDebugSession): XDebugProcess =
                BasaltLocalDebugProcess(parameters, session, consoleBuilder).apply {
                    ProcessTerminatedListener.attach(processHandler, project)
                    start()
                }
        }
        return XDebuggerManager.getInstance(project).newSessionBuilder(starter).environment(environment).startSession().runContentDescriptor
    }
}

// ---------------------------------------------------------------- CIDR 的调试进程

/** 适配器命令和被调程序分开。参数保持数组形式，空参数和路径里的空白不会丢。 */
class BasaltDapDriver(project: Project, private val adapter: String) :
    DapDriverConfiguration(project, "basalt", false, false, DapRequestType.LAUNCH, false, false) {
    override fun getDriverName() = "basalt"
    override fun createDriverCommandLine(driver: DebuggerDriver, architecture: ArchitectureType) =
        GeneralCommandLine(adapter, "dap").withCharset(StandardCharsets.UTF_8)

    override fun getDapLaunchOptions(inferiorCmd: GeneralCommandLine): Map<String, Any> = buildMap {
        put("program", inferiorCmd.exePath)
        put("args", inferiorCmd.parametersList.list)
        inferiorCmd.workDirectory?.let { put("cwd", it.absolutePath) }
        if (inferiorCmd.environment.isNotEmpty()) put("env", inferiorCmd.environment)
    }

    override fun isAttachSupported() = false
    override fun getDapAttachOptions(pid: Int): Map<String, Any> = throw ExecutionException("basalt does not support attach")
    override fun getDapAttachOptions(inferiorCmd: GeneralCommandLine): Map<String, Any> = throw ExecutionException("basalt does not support attach")
}

class BasaltDebugRunParameters(private val command: GeneralCommandLine, private val driver: DebuggerDriverConfiguration, val formatters: String?) : RunParameters() {
    override fun getInstaller(): Installer = TrivialInstaller(command)
    override fun getDebuggerDriverConfiguration(): DebuggerDriverConfiguration = driver
    override fun getArchitectureId(): String? = null
}

class BasaltLLDBDriverConfiguration : LLDBDriverConfiguration() {
    override fun getDriverName(): String = "basalt LLDB"
    override fun isElevated(): Boolean = false
    override fun emulateTerminal(): Boolean = false
}

class BasaltLocalDebugProcess(val parameters: BasaltDebugRunParameters, session: XDebugSession, consoleBuilder: TextConsoleBuilder) :
    CidrLocalDebugProcess(parameters, session, consoleBuilder, { Filter.EMPTY_ARRAY }, false)

/** 调试开始时装格式化器（只管我们起的调试进程） */
class BasaltDebugProcessConfigurator : CidrDebugProcessConfigurator {
    override fun configure(process: CidrDebugProcess) {
        if (process !is BasaltLocalDebugProcess) return
        val path = process.parameters.formatters ?: return
        val threadId = process.currentThreadId
        val frameIndex = process.currentFrameIndex
        process.postCommand { driver ->
            if (driver is LLDBDriver)
                driver.executeInterpreterCommand(threadId, frameIndex, "command script import \"${StringUtil.escapeStringCharacters(path)}\"")
        }
    }
}

/** .bsl 里能下行断点 */
class BasaltLineBreakpointFileTypesProvider : CidrLineBreakpointFileTypesProvider {
    override fun getFileTypes(): Set<FileType> = setOf(BasaltFileType)
}
