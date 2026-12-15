package basalt.intellij

import basalt.intellij.debug.BasaltDapDriver
import com.intellij.execution.configurations.GeneralCommandLine
import com.intellij.openapi.project.Project
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test
import java.lang.reflect.Proxy
import java.nio.file.Path

class BasaltDebugTest {
    @Test
    fun `自研适配器交给调试目标的路径、参数、环境和工作目录`() {
        // 驱动配置只保存项目引用，不应依赖已打开的窗口或项目服务。
        val project = Proxy.newProxyInstance(Project::class.java.classLoader, arrayOf(Project::class.java)) { _, method, _ ->
            error("unexpected Project call: " + method.name)
        } as Project
        val driver = BasaltDapDriver(project, "basalt-core")
        val dir = Path.of("debug working dir").toAbsolutePath()
        val program = dir.resolve("test app").toString()
        val args = listOf("", "a b", "带空格 的测试名", "x\"y")
        val command = GeneralCommandLine(program).withParameters(args).withWorkingDirectory(dir).withEnvironment("MODE", "debug")
        val launch = driver.getDapLaunchOptions(command)
        assertEquals(program, launch["program"])
        assertEquals(args, launch["args"])
        assertEquals(dir.toString(), launch["cwd"])
        assertEquals("debug", (launch["env"] as Map<*, *>)["MODE"])
        assertFalse(driver.isAttachSupported)
    }
}
