// 模板：实时模板（fn、test、for……，resources/liveTemplates/basalt.xml）在 .bsl 里能用的地方，新建 basalt 文件（空的、程序、测试）。
// 2026-12-14 照 intellij-rust 的 RsContextType、RsCreateFileAction 补的
package basalt.intellij

import com.intellij.codeInsight.template.TemplateActionContext
import com.intellij.codeInsight.template.TemplateContextType
import com.intellij.ide.actions.CreateFileFromTemplateAction
import com.intellij.ide.actions.CreateFileFromTemplateDialog
import com.intellij.openapi.project.DumbAware
import com.intellij.openapi.project.Project
import com.intellij.psi.PsiDirectory

/** 实时模板在 .bsl 里能展开的地方：注释、字符串里不展开 */
class BasaltTemplateContext : TemplateContextType("basalt") {
    override fun isInContext(context: TemplateActionContext): Boolean {
        val file = context.file
        if (file.fileType != BasaltFileType) return false
        val at = file.findElementAt(maxOf(context.startOffset - 1, 0)) ?: return true
        return when (at.node.elementType) {
            BasaltTokens.LINE_COMMENT, BasaltTokens.BLOCK_COMMENT, BasaltTokens.STRING, BasaltTokens.MULTILINE_STRING,
            BasaltTokens.ISTRING, BasaltTokens.ISTRING_LINE, BasaltTokens.CHAR -> false
            else -> true
        }
    }
}

/** File | New | basalt File：空的、带 main 的程序、测试（模板在 resources/fileTemplates/internal） */
class BasaltCreateFileAction : CreateFileFromTemplateAction("basalt File", "Create a basalt file", BasaltIcons.FILE), DumbAware {
    override fun getActionName(directory: PsiDirectory?, newName: String, templateName: String?): String = "basalt File"

    override fun buildDialog(project: Project, directory: PsiDirectory, builder: CreateFileFromTemplateDialog.Builder) {
        builder.setTitle("New basalt File")
            .addKind("Empty file", BasaltIcons.FILE, "basalt File")
            .addKind("Program (pub fn main)", BasaltIcons.FILE, "basalt Program")
            .addKind("Tests", BasaltIcons.FILE, "basalt Test")
    }
}
