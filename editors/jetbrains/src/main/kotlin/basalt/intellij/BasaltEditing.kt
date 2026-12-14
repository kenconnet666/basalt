// 编辑器小件：注释切换（Ctrl+/）、括号配对和自动补右括号、引号自动配对、行注释里回车接着写 //、改名时的名字校验（拼写检查在 BasaltSpelling.kt）。
// .{ 在词法里是 . 和 { 两个记号，所以 .{ … } 的配对和普通花括号一样。
// 后两样 2026-12-14 照 intellij-rust 补的（RsEnterInLineCommentHandler、RsNamesValidator）
package basalt.intellij

import com.intellij.codeInsight.editorActions.SimpleTokenSetQuoteHandler
import com.intellij.codeInsight.editorActions.enter.EnterHandlerDelegate
import com.intellij.codeInsight.editorActions.enter.EnterHandlerDelegateAdapter
import com.intellij.lang.BracePair
import com.intellij.lang.Commenter
import com.intellij.lang.PairedBraceMatcher
import com.intellij.lang.refactoring.NamesValidator
import com.intellij.openapi.actionSystem.DataContext
import com.intellij.openapi.editor.Editor
import com.intellij.openapi.editor.actionSystem.EditorActionHandler
import com.intellij.openapi.project.Project
import com.intellij.openapi.util.Ref
import com.intellij.psi.PsiDocumentManager
import com.intellij.psi.PsiFile
import com.intellij.psi.tree.IElementType
import com.intellij.util.text.CharArrayUtil

class BasaltCommenter : Commenter {
    override fun getLineCommentPrefix(): String = "// "
    // 块注释的 //* 和 *// 要各自单独一行（syntax.md 第 1 节），平台的“块注释”动作是插在选区两头的：不给，注释几行用行注释
    override fun getBlockCommentPrefix(): String? = null
    override fun getBlockCommentSuffix(): String? = null
    override fun getCommentedBlockCommentPrefix(): String? = null
    override fun getCommentedBlockCommentSuffix(): String? = null
}

class BasaltBraceMatcher : PairedBraceMatcher {
    override fun getPairs(): Array<BracePair> = PAIRS
    override fun isPairedBracesAllowedBeforeType(lbraceType: IElementType, contextType: IElementType?): Boolean = true
    override fun getCodeConstructStart(file: PsiFile, openingBraceOffset: Int): Int = openingBraceOffset

    private companion object {
        val PAIRS = arrayOf(
            BracePair(BasaltTokens.LBRACE, BasaltTokens.RBRACE, true),
            BracePair(BasaltTokens.LPAREN, BasaltTokens.RPAREN, false),
            BracePair(BasaltTokens.LBRACKET, BasaltTokens.RBRACKET, false),
        )
    }
}

class BasaltQuoteHandler : SimpleTokenSetQuoteHandler(BasaltTokens.STRING, BasaltTokens.CHAR, BasaltTokens.ISTRING)

/**
 * 行注释里回车接着写 //（同 intellij-rust）：把一行注释从中间断开时下一行也是注释；在行尾回车时，下一行也是 // 注释的（一段注释、
 * 贴在声明上面的文档，syntax.md 第 1.2 节）接着写，单独一行的注释不接
 */
class BasaltEnterInCommentHandler : EnterHandlerDelegateAdapter() {
    override fun preprocessEnter(file: PsiFile, editor: Editor, caretOffsetRef: Ref<Int>, caretAdvanceRef: Ref<Int>,
                                 dataContext: DataContext, originalHandler: EditorActionHandler?): EnterHandlerDelegate.Result {
        if (file.fileType != BasaltFileType) return EnterHandlerDelegate.Result.Continue
        val document = editor.document
        PsiDocumentManager.getInstance(file.project).commitDocument(document)
        val caret = caretOffsetRef.get()
        val text = document.charsSequence
        val offset = CharArrayUtil.shiftForward(text, caret, " \t")
        val eol = offset >= text.length || text[offset] == '\n'
        val at = if (eol && offset > 0) offset - 1 else offset
        val comment = file.findElementAt(at)?.takeIf { it.node.elementType == BasaltTokens.LINE_COMMENT } ?: return EnterHandlerDelegate.Result.Continue
        if (caret < comment.textOffset + 2) return EnterHandlerDelegate.Result.Continue // 光标在 // 前面或者中间
        if (eol && !nextLineIsComment(document.charsSequence, offset)) return EnterHandlerDelegate.Result.Continue
        val prefix = if (caret < text.length && text[caret] == ' ') "//" else "// "
        document.insertString(caret, prefix)
        caretAdvanceRef.set(prefix.length)
        return EnterHandlerDelegate.Result.Default
    }

    private fun nextLineIsComment(text: CharSequence, eol: Int): Boolean {
        if (eol >= text.length) return false
        val next = CharArrayUtil.shiftForward(text, eol + 1, " \t")
        return next + 1 < text.length && text[next] == '/' && text[next + 1] == '/'
    }
}

/** 改名时新名字能不能用：名字的写法（字母、数字、_，不以数字开头），不能是关键字 */
class BasaltNamesValidator : NamesValidator {
    override fun isKeyword(name: String, project: Project?): Boolean = name in BasaltTokens.KEYWORDS

    override fun isIdentifier(name: String, project: Project?): Boolean =
        name.isNotEmpty() && !name[0].isDigit() && name.all { it == '_' || it.isLetterOrDigit() } && !isKeyword(name, project)
}
