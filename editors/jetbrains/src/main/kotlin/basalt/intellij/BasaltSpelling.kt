// 拼写检查（照 intellij-rust 的 RsSpellcheckingStrategy、RsBundledDictionaryProvider）。拼写检查在平台里是单独的模块
// （com.intellij.modules.spellchecker）：plugin.xml 可选地依赖它，登记在 META-INF/basalt-spellchecker.xml，没有它的 IDE 里不装
package basalt.intellij

import com.intellij.psi.PsiElement
import com.intellij.spellchecker.BundledDictionaryProvider
import com.intellij.spellchecker.tokenizer.SpellcheckingStrategy
import com.intellij.spellchecker.tokenizer.Tokenizer

/**
 * 拼写检查：注释（平台默认就查）之外再查字符串的字；名字不查（扁平的 PSI 分不出哪个是声明，每个用处都报太吵）。
 * 关键字、基本类型和常见的缩写在自带的词典里（spellchecker/basalt.dic）
 */
class BasaltSpellcheckingStrategy : SpellcheckingStrategy() {
    override fun getTokenizer(element: PsiElement): Tokenizer<*> = when (element.node?.elementType) {
        BasaltTokens.STRING, BasaltTokens.MULTILINE_STRING, BasaltTokens.ISTRING, BasaltTokens.ISTRING_LINE -> TEXT_TOKENIZER
        BasaltTokens.LINE_COMMENT, BasaltTokens.BLOCK_COMMENT -> super.getTokenizer(element)
        else -> EMPTY_TOKENIZER
    }
}

class BasaltDictionaryProvider : BundledDictionaryProvider {
    override fun getBundledDictionaries(): Array<String> = arrayOf("/spellchecker/basalt.dic")
}
