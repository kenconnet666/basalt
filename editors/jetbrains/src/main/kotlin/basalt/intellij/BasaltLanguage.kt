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
import com.intellij.openapi.project.Project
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
