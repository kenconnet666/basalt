// 拼写检查（照 intellij-rust 的 RsSpellcheckingStrategy、RsBundledDictionaryProvider）。拼写检查在平台里是单独的模块
// （com.intellij.modules.spellchecker）：plugin.xml 可选地依赖它，登记在 META-INF/basalt-spellchecker.xml，没有它的 IDE 里不装
package basalt.intellij

import com.intellij.openapi.util.TextRange
import com.intellij.psi.PsiElement
import com.intellij.spellchecker.BundledDictionaryProvider
import com.intellij.spellchecker.inspections.PlainTextSplitter
import com.intellij.spellchecker.tokenizer.SpellcheckingStrategy
import com.intellij.spellchecker.tokenizer.TokenConsumer
import com.intellij.spellchecker.tokenizer.Tokenizer

/**
 * 拼写检查：注释（平台默认就查）之外再查字符串的字；名字不查（扁平的 PSI 分不出哪个是声明，每个用处都报太吵）。
 * 插值字符串只查文字的部分：洞里是代码（$"…{tname(b, t)}…" 的 tname 被当成拼错的字，2026-12-14 用户的截图）。
 * 关键字、基本类型和常见的缩写在自带的词典里（spellchecker/basalt.dic）
 */
class BasaltSpellcheckingStrategy : SpellcheckingStrategy() {
    override fun getTokenizer(element: PsiElement): Tokenizer<*> = when (element.node?.elementType) {
        BasaltTokens.STRING, BasaltTokens.MULTILINE_STRING -> TEXT_TOKENIZER
        BasaltTokens.ISTRING, BasaltTokens.ISTRING_LINE -> InterpolatedTextTokenizer
        BasaltTokens.LINE_COMMENT, BasaltTokens.BLOCK_COMMENT -> super.getTokenizer(element)
        else -> EMPTY_TOKENIZER
    }
}

// 插值字符串按高亮的拆法（BasaltStringLexer）拆开，只把文字的段交给拼写检查；洞、转义、格式不查
private object InterpolatedTextTokenizer : Tokenizer<PsiElement>() {
    override fun tokenize(element: PsiElement, consumer: TokenConsumer) {
        val text = element.text
        val lexer = BasaltStringLexer()
        lexer.start(text, 0, text.length, 0)
        while (lexer.tokenType != null) {
            if (lexer.tokenType == BasaltTokens.STRING) {
                consumer.consumeToken(element, text, false, 0, TextRange(lexer.tokenStart, lexer.tokenEnd), PlainTextSplitter.getInstance())
            }
            lexer.advance()
        }
    }
}

class BasaltDictionaryProvider : BundledDictionaryProvider {
    override fun getBundledDictionaries(): Array<String> = arrayOf("/spellchecker/basalt.dic")
}
