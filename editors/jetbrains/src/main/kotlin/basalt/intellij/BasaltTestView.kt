// 测试结果视图：basalt test 的运行配置用平台的测试控制台（SMTRunner：左边测试树、右边各自的输出，失败的标红、点开跳到 test 块）。
// basalt test --format=json 时测试程序每个测试前后各打一行 JSON 事件（std.diag.runner 的 bs_test_main，照 Rust 的 libtest --format json），
// 测试自己的输出、#expect 和 panic 的说明照旧是文字、夹在中间，平台把它们算在正在跑的那个测试上；编译器的诊断也是 JSON（build.md 第 4.5 节），
// 这里换回 文件:行:列: error[编号]: 说明 的文字（输出里能点开）。做法照 Rust 插件的 CargoTestConsoleProperties / CargoTestEventsConverter。
package basalt.intellij

import com.google.gson.JsonObject
import com.google.gson.JsonParser
import com.intellij.execution.Executor
import com.intellij.execution.Location
import com.intellij.execution.PsiLocation
import com.intellij.execution.configurations.RunConfiguration
import com.intellij.execution.process.ProcessOutputTypes
import com.intellij.execution.testframework.TestConsoleProperties
import com.intellij.execution.testframework.sm.SMCustomMessagesParsing
import com.intellij.execution.testframework.sm.runner.OutputToGeneralTestEventsConverter
import com.intellij.execution.testframework.sm.runner.SMTRunnerConsoleProperties
import com.intellij.execution.testframework.sm.runner.SMTestLocator
import com.intellij.openapi.project.Project
import com.intellij.openapi.util.Key
import com.intellij.openapi.vfs.LocalFileSystem
import com.intellij.psi.PsiDocumentManager
import com.intellij.psi.PsiManager
import com.intellij.psi.search.GlobalSearchScope
import jetbrains.buildServer.messages.serviceMessages.ServiceMessageVisitor
import jetbrains.buildServer.messages.serviceMessages.TestFailed
import jetbrains.buildServer.messages.serviceMessages.TestFinished
import jetbrains.buildServer.messages.serviceMessages.TestIgnored
import jetbrains.buildServer.messages.serviceMessages.TestStarted

class BasaltTestConsoleProperties(config: RunConfiguration, executor: Executor) :
    SMTRunnerConsoleProperties(config, FRAMEWORK, executor), SMCustomMessagesParsing {

    init {
        isIdBasedTestTree = false // 按名字：表测试的 名字[第几组]、模糊测试块的 名字[文件名] 各是一个
    }

    override fun getTestLocator(): SMTestLocator = BasaltTestLocator

    override fun createTestEventsConverter(testFrameworkName: String, consoleProperties: TestConsoleProperties): OutputToGeneralTestEventsConverter =
        BasaltTestEventsConverter(testFrameworkName, consoleProperties)

    companion object {
        const val FRAMEWORK = "basalt test"
    }
}

/** 测试树上的位置：basalt://文件:行（test 块的那一行） */
object BasaltTestLocator : SMTestLocator {
    const val PROTOCOL = "basalt"

    fun hint(file: String, line: Int): String = "$PROTOCOL://$file:$line"

    override fun getLocation(protocol: String, path: String, project: Project, scope: GlobalSearchScope): List<Location<*>> {
        if (protocol != PROTOCOL) return emptyList()
        val file = path.substringBeforeLast(':')
        val line = path.substringAfterLast(':').toIntOrNull() ?: return emptyList()
        val vf = LocalFileSystem.getInstance().findFileByPath(file.replace('\\', '/')) ?: return emptyList()
        val psi = PsiManager.getInstance(project).findFile(vf) ?: return emptyList()
        val doc = PsiDocumentManager.getInstance(project).getDocument(psi) ?: return emptyList()
        if (line < 1 || line > doc.lineCount) return emptyList()
        val element = psi.findElementAt(doc.getLineStartOffset(line - 1)) ?: psi
        return listOf(PsiLocation(project, element))
    }
}

class BasaltTestEventsConverter(frameworkName: String, properties: TestConsoleProperties) :
    OutputToGeneralTestEventsConverter(frameworkName, properties) {

    override fun processServiceMessages(text: String, outputType: Key<*>, visitor: ServiceMessageVisitor): Boolean {
        val line = text.trim()
        if (!line.startsWith("{") || !line.endsWith("}")) return false
        val obj = try {
            JsonParser.parseString(line).asJsonObject
        } catch (_: Exception) {
            return false // 程序自己打的、长得像 JSON 的文字
        }
        when {
            obj.str("type") == "test" -> test(obj, visitor)
            obj.str("type") == "suite" -> {} // 结束的统计：测试树自己数
            obj.has("severity") -> fireOnUncapturedOutput(diagnostic(obj), ProcessOutputTypes.STDERR)
            else -> return false
        }
        return true
    }

    private fun test(obj: JsonObject, visitor: ServiceMessageVisitor) {
        val name = obj.str("name") ?: return
        val ms = obj.get("ms")?.takeIf { it.isJsonPrimitive }?.asDouble?.toInt() ?: 0
        when (obj.str("event")) {
            "started" -> {
                val file = obj.str("file")
                val line = obj.get("line")?.takeIf { it.isJsonPrimitive }?.asInt ?: 0
                visitor.visitTestStarted(TestStarted(name, false, if (file != null && line > 0) BasaltTestLocator.hint(file, line) else null))
            }
            "ok" -> visitor.visitTestFinished(TestFinished(name, ms))
            "ignored" -> { // 测试自己说跳过的：return error.skip
                visitor.visitTestIgnored(TestIgnored(name, "skipped"))
                visitor.visitTestFinished(TestFinished(name, ms))
            }
            "failed" -> {
                // 说明（#expect、panic、返回的错误）已经作为这个测试的输出打过了
                val at = obj.str("file")?.let { f -> "$f:${obj.get("line")?.asInt ?: 0}" }
                visitor.visitTestFailed(TestFailed(name, if (at != null) "failed ($at)" else "failed"))
                visitor.visitTestFinished(TestFinished(name, ms))
            }
        }
    }

    /** 编译器的一条 JSON 诊断换回文字（和不带 --format=json 时一样的开头，BasaltLocationFilter 能点开） */
    private fun diagnostic(obj: JsonObject): String {
        val b = StringBuilder()
        obj.str("file")?.let { b.append(it).append(':').append(obj.get("line")?.asInt).append(':').append(obj.get("col")?.asInt).append(": ") }
        b.append(obj.str("severity"))
        obj.str("code")?.let { b.append('[').append(it).append(']') }
        b.append(": ").append(obj.str("message")).append('\n')
        obj.getAsJsonArray("notes")?.forEach { n ->
            val note = n.asJsonObject
            b.append("  ")
            note.str("file")?.let { b.append(it).append(':').append(note.get("line")?.asInt).append(':').append(note.get("col")?.asInt).append(": ") }
            b.append("note: ").append(note.str("message")).append('\n')
        }
        return b.toString()
    }

    private fun JsonObject.str(key: String): String? = get(key)?.takeIf { it.isJsonPrimitive }?.asString
}
