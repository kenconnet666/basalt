// package.jsonc / basalt.workspace.jsonc：平台的 JSON 插件当成标准 JSON 报"不允许注释和尾随逗号"、也没有 schema（登记在 META-INF/basalt-json.xml，
// 平台的 JSON 插件在才装）。照 VS Code 的做法：.jsonc 一律放行注释和尾随逗号；两个配置文件挂上 schemas/ 下的 schema（补全、悬停说明、校验）
package basalt.intellij

import com.intellij.json.codeinsight.JsonStandardComplianceProvider
import com.intellij.json.psi.JsonElement
import com.intellij.openapi.project.Project
import com.intellij.openapi.vfs.VirtualFile
import com.intellij.psi.PsiComment
import com.jetbrains.jsonSchema.extension.JsonSchemaFileProvider
import com.jetbrains.jsonSchema.extension.JsonSchemaProviderFactory
import com.jetbrains.jsonSchema.extension.SchemaType

class BasaltJsoncCompliance : JsonStandardComplianceProvider() {
    override fun isCommentAllowed(comment: PsiComment): Boolean = isJsonc(comment.containingFile?.name)
    override fun isTrailingCommaAllowed(element: JsonElement): Boolean = isJsonc(element.containingFile?.name)
    private fun isJsonc(name: String?) = name != null && name.endsWith(".jsonc")
}

class BasaltSchemaProviderFactory : JsonSchemaProviderFactory {
    override fun getProviders(project: Project): List<JsonSchemaFileProvider> = listOf(
        provider("basalt package", "package.jsonc", "/package.schema.json"),
        provider("basalt workspace", "basalt.workspace.jsonc", "/workspace.schema.json"),
    )

    private fun provider(title: String, fileName: String, resource: String) = object : JsonSchemaFileProvider {
        override fun isAvailable(file: VirtualFile) = file.name == fileName
        override fun getName() = title
        override fun getSchemaFile(): VirtualFile? = JsonSchemaProviderFactory.getResourceFile(BasaltSchemaProviderFactory::class.java, resource)
        override fun getSchemaType() = SchemaType.embeddedSchema
    }
}
