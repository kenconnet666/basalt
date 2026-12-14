// 语言、文件类型（.bsl）、图标和平铺的 PSI：语法树只有"文件 + 一串记号"，结构、类型、跳转都来自 basalt lsp。
// 有 PSI 才有注释切换、拼写检查、TODO 这些按语言挂的编辑器功能。
package basalt.intellij

import com.intellij.extapi.psi.ASTWrapperPsiElement
import com.intellij.extapi.psi.PsiFileBase
import com.intellij.lang.ASTNode
import com.intellij.lang.Language
import com.intellij.lang.ParserDefinition
import com.intellij.lang.PsiParser
import com.intellij.lexer.Lexer
import com.intellij.openapi.fileTypes.FileType
import com.intellij.openapi.fileTypes.LanguageFileType
import com.intellij.openapi.fileEditor.impl.EditorTabTitleProvider
import com.intellij.openapi.project.Project
import com.intellij.openapi.vfs.VirtualFile
import com.intellij.openapi.roots.impl.DirectoryIndexExcludePolicy
import com.intellij.openapi.vfs.VfsUtilCore
import java.nio.file.Files
import java.nio.file.Path
import com.intellij.openapi.util.IconLoader
import com.intellij.psi.FileViewProvider
import com.intellij.psi.PsiElement
import com.intellij.psi.PsiFile
import com.intellij.psi.tree.IFileElementType
import com.intellij.psi.tree.TokenSet
import javax.swing.Icon

object BasaltLanguage : Language("basalt") {
    private fun readResolve(): Any = BasaltLanguage
    override fun getDisplayName(): String = "basalt"
}

object BasaltIcons {
    @JvmField val FILE: Icon = IconLoader.getIcon("/icons/basalt.svg", BasaltIcons::class.java)
}

object BasaltFileType : LanguageFileType(BasaltLanguage) {
    override fun getName(): String = "basalt"
    override fun getDescription(): String = "basalt source file"
    override fun getDefaultExtension(): String = "bsl"
    override fun getIcon(): Icon = BasaltIcons.FILE
}

class BasaltFile(viewProvider: FileViewProvider) : PsiFileBase(viewProvider, BasaltLanguage) {
    override fun getFileType(): FileType = BasaltFileType
    override fun toString(): String = "basalt file"
}

class BasaltParserDefinition : ParserDefinition {
    override fun createLexer(project: Project?): Lexer = BasaltLexer()

    // 平铺：整个文件一个节点，下面直接是记号
    override fun createParser(project: Project?): PsiParser = PsiParser { root, builder ->
        val file = builder.mark()
        while (!builder.eof()) builder.advanceLexer()
        file.done(root)
        builder.treeBuilt
    }

    override fun getFileNodeType(): IFileElementType = FILE
    override fun getCommentTokens(): TokenSet = BasaltTokens.COMMENTS
    override fun getStringLiteralElements(): TokenSet = BasaltTokens.STRINGS
    override fun createElement(node: ASTNode): PsiElement = ASTWrapperPsiElement(node)
    override fun createFile(viewProvider: FileViewProvider): PsiFile = BasaltFile(viewProvider)

    companion object {
        @JvmField val FILE = IFileElementType(BasaltLanguage)
    }
}

/**
 * 构建输出不进索引：项目里各处的 basalt-out（编译器、std 的各个包、用例的输出目录）。里面链接时的临时文件一会儿有一会儿没，
 * IDE 索引它们时报 AccessDenied / NoSuchFile、每次构建都重新索引一遍（2026-12-14 在 CLion 的日志里看到的）
 */
class BasaltExcludePolicy(private val project: Project) : DirectoryIndexExcludePolicy {
    override fun getExcludeUrlsForProject(): Array<String> {
        val base = project.basePath?.let { Path.of(it) } ?: return emptyArray()
        val out = mutableListOf<String>()
        fun walk(dir: Path, depth: Int) {
            val kids = runCatching { Files.newDirectoryStream(dir).use { it.toList() } }.getOrDefault(emptyList())
            for (k in kids) {
                if (!Files.isDirectory(k)) continue
                val name = k.fileName.toString()
                when {
                    name == "basalt-out" -> out += VfsUtilCore.pathToUrl(k.toString())
                    depth > 0 && !name.startsWith(".") && name != "node_modules" && name != "build" -> walk(k, depth - 1)
                }
            }
        }
        walk(base, 3) // 根、selfhost/、std/<包>/、tests/cases/<类>/<用例>/ 下面的
        return out.toTypedArray()
    }
}

/**
 * 页签上 index.bsl、package.jsonc 带上所在的文件夹（io/index.bsl、core/index.bsl）：每个包、每个文件夹都有一个，只写文件名分不出
 * （同 intellij-rust 给 mod.rs、lib.rs 的做法）
 */
class BasaltTabTitleProvider : EditorTabTitleProvider {
    override fun getEditorTabTitle(project: Project, file: VirtualFile): String? {
        if (file.name != "index.bsl" && file.name != "package.jsonc") return null
        val dir = file.parent?.name ?: return null
        return "$dir/${file.name}"
    }
}
