package basalt.intellij

import basalt.intellij.debug.BasaltAdapterId
import basalt.intellij.debug.BasaltAdapterProvider
import basalt.intellij.debug.launchArguments
import com.intellij.execution.configurations.GeneralCommandLine
import org.junit.Assert.assertEquals
import org.junit.Test
import java.nio.file.Path

class BasaltDebugTest {
    @Test
    fun `自研适配器交给调试目标的路径、参数、环境和工作目录`() {
        assertEquals(BasaltAdapterId, BasaltAdapterProvider().adapterId)
        val dir = Path.of("debug working dir").toAbsolutePath()
        val program = dir.resolve("test app").toString()
        val args = listOf("", "a b", "带空格 的测试名", "x\"y")
        val command = GeneralCommandLine(program).withParameters(args).withWorkingDirectory(dir).withEnvironment("MODE", "debug")
        val launch = launchArguments(command)
        assertEquals(program, launch["program"])
        assertEquals(args, launch["args"])
        assertEquals(dir.toString(), launch["cwd"])
        assertEquals("debug", (launch["env"] as Map<*, *>)["MODE"])
    }
}
