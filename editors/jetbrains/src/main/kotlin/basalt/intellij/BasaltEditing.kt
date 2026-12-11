// 编辑器小件：注释切换（Ctrl+/）、括号配对和自动补右括号、引号自动配对。
// .{ 在词法里是 . 和 { 两个记号，所以 .{ … } 的配对和普通花括号一样。
package basalt.intellij

import com.intellij.codeInsight.editorActions.SimpleTokenSetQuoteHandler
import com.intellij.lang.BracePair
import com.intellij.lang.Commenter
import com.intellij.lang.PairedBraceMatcher
import com.intellij.psi.PsiFile
import com.intellij.psi.tree.IElementType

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
