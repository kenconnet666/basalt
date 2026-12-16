// 词法：编辑器高亮和平铺的 PSI 用（规则同 spec/lexical.md；类型、跳转、诊断来自 basalt lsp）。
// 什么都不跨行（字符串、插值的洞、注释都到行尾为止），所以状态只记"前一个记号是什么"：
// 决定 `.名字` 是枚举字面量还是字段、`fn` 后面的名字是函数声明。
// 插值字符串 $"…" 在这一层是一个记号；高亮时 BasaltStringLexer 再把它拆成文字、转义、洞（洞里按代码切）。
package basalt.intellij

import com.intellij.lexer.Lexer
import com.intellij.lexer.LexerBase
import com.intellij.psi.PsiFile
import com.intellij.psi.StringEscapesTokenTypes
import com.intellij.psi.TokenType
import com.intellij.psi.impl.cache.impl.BaseFilterLexer
import com.intellij.psi.impl.cache.impl.OccurrenceConsumer
import com.intellij.psi.impl.cache.impl.todo.LexerBasedTodoIndexer
import com.intellij.psi.impl.search.IndexPatternBuilder
import com.intellij.psi.search.UsageSearchContext
import com.intellij.psi.tree.IElementType
import com.intellij.psi.tree.TokenSet

class BasaltTokenType(debugName: String) : IElementType(debugName, BasaltLanguage)

object BasaltTokens {
    @JvmField val LINE_COMMENT = BasaltTokenType("LINE_COMMENT")
    @JvmField val BLOCK_COMMENT = BasaltTokenType("BLOCK_COMMENT")      // 单独一行的 //* 到单独一行的 *//（能嵌套）
    @JvmField val STRING = BasaltTokenType("STRING")                    // "…"
    @JvmField val MULTILINE_STRING = BasaltTokenType("MULTILINE_STRING") // \\ 到行尾
    @JvmField val ISTRING = BasaltTokenType("ISTRING")                  // $"…"
    @JvmField val ISTRING_LINE = BasaltTokenType("ISTRING_LINE")        // $\\ 到行尾
    @JvmField val CHAR = BasaltTokenType("CHAR")
    @JvmField val NUMBER = BasaltTokenType("NUMBER")
    @JvmField val KEYWORD = BasaltTokenType("KEYWORD")
    @JvmField val PRIMITIVE_TYPE = BasaltTokenType("PRIMITIVE_TYPE")    // i32、bool、type……（预先声明的名字，规格 L 4.3）
    @JvmField val IDENTIFIER = BasaltTokenType("IDENTIFIER")
    @JvmField val TYPE_NAME = BasaltTokenType("TYPE_NAME")              // 大驼峰的名字
    @JvmField val FUNCTION_DECLARATION = BasaltTokenType("FUNCTION_DECLARATION")
    @JvmField val FUNCTION_CALL = BasaltTokenType("FUNCTION_CALL")
    @JvmField val BUILTIN = BasaltTokenType("BUILTIN")                  // #名字
    @JvmField val ANNOTATION = BasaltTokenType("ANNOTATION")            // @名字
    @JvmField val INFER = BasaltTokenType("INFER")                      // $名字
    @JvmField val ENUM_LITERAL = BasaltTokenType("ENUM_LITERAL")        // .名字（按期望类型解析）
    @JvmField val FIELD_INIT = BasaltTokenType("FIELD_INIT")            // .名字 =（.{ … } / T{ … } 里的字段名）
    @JvmField val LPAREN = BasaltTokenType("(")
    @JvmField val RPAREN = BasaltTokenType(")")
    @JvmField val LBRACKET = BasaltTokenType("[")
    @JvmField val RBRACKET = BasaltTokenType("]")
    @JvmField val LBRACE = BasaltTokenType("{")
    @JvmField val RBRACE = BasaltTokenType("}")
    @JvmField val COMMA = BasaltTokenType(",")
    @JvmField val SEMICOLON = BasaltTokenType(";")
    @JvmField val DOT = BasaltTokenType(".")
    @JvmField val OPERATOR = BasaltTokenType("OPERATOR")
    // 只在高亮时出现（BasaltStringLexer 拆字符串得到的）
    @JvmField val INTERPOLATION = BasaltTokenType("INTERPOLATION")      // 洞的 { 和 }
    @JvmField val FORMAT_SPEC = BasaltTokenType("FORMAT_SPEC")          // 洞里 : 后面的格式
    // 只在高亮时出现（BasaltCommentLexer 拆注释得到的，syntax.md 第 1.2 节）
    @JvmField val DOC_TAG = BasaltTokenType("DOC_TAG")                  // @param、@return
    @JvmField val DOC_TAG_VALUE = BasaltTokenType("DOC_TAG_VALUE")      // @param 后面的参数名
    @JvmField val DOC_CODE = BasaltTokenType("DOC_CODE")                // `代码`

    @JvmField val COMMENTS = TokenSet.create(LINE_COMMENT, BLOCK_COMMENT)
    @JvmField val STRINGS = TokenSet.create(STRING, MULTILINE_STRING, ISTRING, ISTRING_LINE, CHAR)

    /** 保留关键字（和编译器的词法器 selfhost/syntax/lexer.bsl 的 keywords 表一致，测试对过） */
    val KEYWORDS: Set<String> = setOf(
        "and", "as", "async", "await", "break", "catch", "comptime", "const", "continue", "distinct", "else", "enum",
        "error", "export", "extern", "false", "fn", "for", "if", "import", "interface", "null", "opaque",
        "or", "orelse", "pub", "return", "Self", "struct", "switch", "threadlocal", "true", "undefined", "union",
        "unreachable", "var", "volatile", "while", "yield",
    )

    /** 只在修饰的位置出现的上下文关键字（noalias 参数、asm、switch 分支的守卫 where）：同名的普通名字很少，照关键字着色 */
    val MODIFIER_WORDS: Set<String> = setOf("noalias", "asm", "where")

    private val PRIMITIVES = setOf(
        "isize", "usize", "f16", "bf16", "f32", "f64", "f80", "f128", "d64", "d128", "d256", "d512", "bool", "void", "noreturn", "type",
        "comptime_int", "comptime_float", "anyerror", "anyopaque",
    )

    fun isPrimitiveType(name: String): Boolean =
        name in PRIMITIVES || (name.length > 1 && (name[0] == 'i' || name[0] == 'u') && name.substring(1).all { it.isDigit() })

    /** 大驼峰（至少一个小写字母）：类型、trait、组件、类型构造器 */
    fun isTypeName(name: String): Boolean =
        name[0].isUpperCase() && name.any { it.isLowerCase() } && name.none { it == '_' }
}

class BasaltLexer : LexerBase() {
    private var buffer: CharSequence = ""
    private var bufferEnd = 0
    private var tokenStart = 0
    private var tokenEnd = 0
    private var tokenType: IElementType? = null
    private var prev = PREV_OTHER // 前一个有意义的记号的种类（状态）
    private var stateAtToken = PREV_OTHER

    override fun start(buffer: CharSequence, startOffset: Int, endOffset: Int, initialState: Int) {
        this.buffer = buffer
        bufferEnd = endOffset
        tokenEnd = startOffset
        prev = initialState
        advance()
    }

    override fun getState(): Int = stateAtToken
    override fun getTokenType(): IElementType? = tokenType
    override fun getTokenStart(): Int = tokenStart
    override fun getTokenEnd(): Int = tokenEnd
    override fun getBufferSequence(): CharSequence = buffer
    override fun getBufferEnd(): Int = bufferEnd

    override fun advance() {
        tokenStart = tokenEnd
        stateAtToken = prev
        if (tokenStart >= bufferEnd) {
            tokenType = null
            return
        }
        val (type, end) = lex(tokenStart)
        tokenType = type
        tokenEnd = end
        prev = when (type) {
            TokenType.WHITE_SPACE, BasaltTokens.LINE_COMMENT, BasaltTokens.BLOCK_COMMENT -> prev
            BasaltTokens.KEYWORD -> when (text(tokenStart, end)) {
                "fn" -> PREV_FN
                "import" -> PREV_IMPORT
                "true", "false", "null", "undefined", "Self" -> PREV_VALUE
                else -> PREV_OTHER
            }
            BasaltTokens.IDENTIFIER, BasaltTokens.TYPE_NAME, BasaltTokens.FUNCTION_CALL, BasaltTokens.FUNCTION_DECLARATION,
            BasaltTokens.PRIMITIVE_TYPE, BasaltTokens.NUMBER, BasaltTokens.CHAR, BasaltTokens.ENUM_LITERAL, BasaltTokens.FIELD_INIT,
            BasaltTokens.RPAREN, BasaltTokens.RBRACKET, BasaltTokens.RBRACE, BasaltTokens.INFER -> PREV_VALUE
            else -> if (type in BasaltTokens.STRINGS) PREV_VALUE else PREV_OTHER
        }
    }

    private fun at(i: Int): Char = if (i < bufferEnd) buffer[i] else '\u0000'
    private fun text(start: Int, end: Int): String = buffer.subSequence(start, end).toString()
    // p 所在那一行去掉空白以后是 //*（1）还是 *//（-1），都不是 0（块注释的开头结尾各自单独一行）
    private fun blockMark(p: Int): Int {
        var s = p
        while (s > 0 && buffer[s - 1] != '\n') s--
        val t = text(s, lineEnd(p)).trim()
        return if (t == "//*") 1 else if (t == "*//") -1 else 0
    }

    // 从 //* 那一行起到配对的 *// 那一行的行尾（能嵌套）；没关上到缓冲区尾
    private fun blockEnd(i: Int): Int {
        var depth = 0
        var p = i
        while (p < bufferEnd) {
            val m = blockMark(p)
            val e = lineEnd(p)
            if (m == 1) depth++ else if (m == -1 && --depth == 0) return e
            if (e >= bufferEnd) break
            p = e + 1
        }
        return bufferEnd
    }

    private fun lineEnd(i: Int): Int {
        var p = i
        while (p < bufferEnd && buffer[p] != '\n') p++
        return p
    }

    private fun lex(i: Int): Pair<IElementType, Int> {
        val c = buffer[i]
        when {
            c == ' ' || c == '\t' || c == '\r' || c == '\n' -> {
                var p = i
                while (p < bufferEnd && at(p).let { it == ' ' || it == '\t' || it == '\r' || it == '\n' }) p++
                return TokenType.WHITE_SPACE to p
            }
            c == '/' && at(i + 1) == '/' -> {
                // 单独一行的 //* 开一个块注释，到配对的单独一行的 *// 为止（能嵌套，syntax.md 第 1 节）；别的 // 到行尾。
                // 不分普通注释和文档注释（贴在声明上面的就是文档）
                if (blockMark(i) == 1) return BasaltTokens.BLOCK_COMMENT to blockEnd(i)
                return BasaltTokens.LINE_COMMENT to lineEnd(i)
            }
            c == '\\' && at(i + 1) == '\\' -> return BasaltTokens.MULTILINE_STRING to lineEnd(i)
            c == '$' && at(i + 1) == '\\' && at(i + 2) == '\\' -> return BasaltTokens.ISTRING_LINE to lineEnd(i)
            c == '$' && at(i + 1) == '"' -> return BasaltTokens.ISTRING to scanIString(i + 2)
            c == '$' || c == '#' || c == '@' -> {
                if (!isIdentStart(at(i + 1))) return TokenType.BAD_CHARACTER to i + 1
                var end = identEnd(i + 1)
                // 限定名的注解 @orm.primary_key：. 和后面的名字紧挨着，整个算一个注解记号（规格 S 12.3）
                if (c == '@') while (at(end) == '.' && isIdentStart(at(end + 1))) end = identEnd(end + 1)
                val type = when (c) { '$' -> BasaltTokens.INFER; '#' -> BasaltTokens.BUILTIN; else -> BasaltTokens.ANNOTATION }
                return type to end
            }
            c == '"' -> return BasaltTokens.STRING to scanQuoted(i + 1, '"')
            c == '\'' -> return BasaltTokens.CHAR to scanQuoted(i + 1, '\'')
            c == '`' -> {
                var p = i + 1
                while (p < bufferEnd && buffer[p] != '`' && buffer[p] != '\n') p++
                return BasaltTokens.IDENTIFIER to if (at(p) == '`') p + 1 else p
            }
            c.isDigit() -> return BasaltTokens.NUMBER to scanNumber(i)
            isIdentStart(c) -> return identifier(i)
            c == '.' -> {
                if (at(i + 1) == '.') return BasaltTokens.OPERATOR to if (at(i + 2) == '.') i + 3 else i + 2
                if (at(i + 1) == '*' || at(i + 1) == '?') return BasaltTokens.OPERATOR to i + 2
                // .名字 前面不是一个值（名字、字面量、右括号）时是枚举字面量（后面跟 = 的是初始化里的字段名），否则是字段；
                // import .helper 的 . 是相对路径的开头
                if (isIdentStart(at(i + 1)) && prev != PREV_VALUE && prev != PREV_IMPORT) {
                    val end = identEnd(i + 1)
                    return (if (assignsAfter(end)) BasaltTokens.FIELD_INIT else BasaltTokens.ENUM_LITERAL) to end
                }
                return BasaltTokens.DOT to i + 1
            }
            c == '(' -> return BasaltTokens.LPAREN to i + 1
            c == ')' -> return BasaltTokens.RPAREN to i + 1
            c == '[' -> return BasaltTokens.LBRACKET to i + 1
            c == ']' -> return BasaltTokens.RBRACKET to i + 1
            c == '{' -> return BasaltTokens.LBRACE to i + 1
            c == '}' -> return BasaltTokens.RBRACE to i + 1
            c == ',' -> return BasaltTokens.COMMA to i + 1
            c == ';' -> return BasaltTokens.SEMICOLON to i + 1
        }
        // 紧凑的 lambda 结束符后接箭头，不能先合并成按位或赋值。
        if (c == '|' && at(i + 1) == '=' && at(i + 2) == '>') return BasaltTokens.OPERATOR to i + 1
        // 运算符：按最长匹配（规格 L 5.1）
        for (len in 4 downTo 1) {
            if (i + len <= bufferEnd && text(i, i + len) in OPERATORS) return BasaltTokens.OPERATOR to i + len
        }
        return TokenType.BAD_CHARACTER to i + 1
    }

    private fun identifier(i: Int): Pair<IElementType, Int> {
        val end = identEnd(i)
        val name = text(i, end)
        val type = when {
            name in BasaltTokens.KEYWORDS || name in BasaltTokens.MODIFIER_WORDS -> BasaltTokens.KEYWORD
            // 上下文关键字（同一行里看）：test / bench / fuzz "名字"、test const / var / fn、scope [(参数)] 名字 = / :、take 名字、
            // 查询开头的 from 名字 in（查询里别的 12 个词要跨记号的状态，这里不认，照名字着色）
            (name == "test" || name == "bench" || name == "fuzz") && nextNonSpace(end) == '"' -> BasaltTokens.KEYWORD
            name == "test" && nextWord(end) in TEST_DECL_WORDS -> BasaltTokens.KEYWORD
            name == "from" && startsQuery(end) -> BasaltTokens.KEYWORD
            BasaltTokens.isPrimitiveType(name) -> BasaltTokens.PRIMITIVE_TYPE
            prev == PREV_FN -> BasaltTokens.FUNCTION_DECLARATION
            BasaltTokens.isTypeName(name) -> BasaltTokens.TYPE_NAME
            nextNonSpace(end) == '(' -> BasaltTokens.FUNCTION_CALL
            else -> BasaltTokens.IDENTIFIER
        }
        return type to end
    }

    // i 往后是「[(参数)] 名字 = / :」（不是 ==）：scope x = …、scope(a) m: T = … 的开头
    private fun bindsName(i: Int): Boolean {
        var p = skipSpaces(i)
        if (at(p) == '(') {
            while (p < bufferEnd && buffer[p] != ')' && buffer[p] != '\n') p++
            if (at(p) != ')') return false
            p = skipSpaces(p + 1)
        } else if (p == i) {
            return false
        }
        if (!isIdentStart(at(p))) return false
        p = skipSpaces(identEnd(p))
        return (at(p) == '=' && at(p + 1) != '=') || at(p) == ':'
    }

    // i 往后是「名字 in」：查询 from u in users … 的开头
    private fun startsQuery(i: Int): Boolean {
        var p = skipSpaces(i)
        if (p == i || !isIdentStart(at(p))) return false
        p = identEnd(p)
        val q = skipSpaces(p)
        return q > p && at(q) == 'i' && at(q + 1) == 'n' && q + 2 <= bufferEnd && !isIdentPart(at(q + 2))
    }

    private fun skipSpaces(i: Int): Int {
        var p = i
        while (p < bufferEnd && (buffer[p] == ' ' || buffer[p] == '\t')) p++
        return p
    }

    // i 往后（跳过空格）是赋值的 =（不是 == 或 =>）
    private fun assignsAfter(i: Int): Boolean {
        var p = i
        while (p < bufferEnd && (buffer[p] == ' ' || buffer[p] == '\t')) p++
        return at(p) == '=' && at(p + 1) != '=' && at(p + 1) != '>'
    }

    private fun nextNonSpace(i: Int): Char {
        var p = i
        while (p < bufferEnd && (buffer[p] == ' ' || buffer[p] == '\t')) p++
        return at(p)
    }

    // i 往后（跳过空格）的那个词；不是名字时是空串
    private fun nextWord(i: Int): String {
        var p = i
        while (p < bufferEnd && (buffer[p] == ' ' || buffer[p] == '\t')) p++
        return if (isIdentStart(at(p))) text(p, identEnd(p)) else ""
    }

    private fun identEnd(i: Int): Int {
        var p = i
        while (p < bufferEnd && isIdentPart(buffer[p])) p++
        return p
    }

    // "…" 和 '…'：到配对的引号或行尾（转义的引号跳过）
    private fun scanQuoted(i: Int, quote: Char): Int {
        var p = i
        while (p < bufferEnd) {
            val ch = buffer[p]
            if (ch == '\n') return p
            if (ch == '\\') { p += 2; continue }
            if (ch == quote) return p + 1
            p++
        }
        return minOf(p, bufferEnd)
    }

    // $"…" 的结尾：{{ }} 是字面的花括号，{ 开始一个洞（到配对的 }），洞里可以有嵌套的字符串
    private fun scanIString(i: Int): Int {
        var p = i
        while (p < bufferEnd) {
            when (buffer[p]) {
                '\n' -> return p
                '\\' -> p += 2
                '"' -> return p + 1
                '{' -> p = if (at(p + 1) == '{') p + 2 else scanHole(p + 1).end
                '}' -> p += if (at(p + 1) == '}') 2 else 1
                else -> p++
            }
        }
        return minOf(p, bufferEnd)
    }

    private fun scanNumber(i: Int): Int {
        var p = i
        val hex = at(i) == '0' && at(i + 1) == 'x'
        if (at(i) == '0' && (at(i + 1) == 'x' || at(i + 1) == 'o' || at(i + 1) == 'b')) p += 2
        fun digit(ch: Char) = ch == '_' || ch.isDigit() || (hex && ch.lowercaseChar() in 'a'..'f')
        while (digit(at(p))) p++
        // 小数点后面必须是数字（1..n 是区间）
        if (at(p) == '.' && (at(p + 1).isDigit() || (hex && digit(at(p + 1)) && at(p + 1) != '_'))) {
            p++
            while (digit(at(p))) p++
        }
        val exp = if (hex) 'p' else 'e'
        if (at(p).lowercaseChar() == exp) {
            var q = p + 1
            if (at(q) == '+' || at(q) == '-') q++
            if (at(q).isDigit()) {
                p = q
                while (at(p).isDigit() || at(p) == '_') p++
            }
        }
        return p
    }

    /** 洞（从 { 后面开始）：内容的结尾、格式（第一个不在括号和字符串里的 :）的开头、洞的结尾 */
    data class Hole(val contentEnd: Int, val formatStart: Int, val end: Int)

    fun scanHole(i: Int): Hole {
        var p = i
        var depth = 0
        var format = -1
        while (p < bufferEnd) {
            when (buffer[p]) {
                '\n' -> return Hole(if (format >= 0) format else p, format, p)
                '"' -> p = scanQuoted(p + 1, '"')
                '\'' -> p = scanQuoted(p + 1, '\'')
                '$' -> p = if (at(p + 1) == '"') scanIString(p + 2) else p + 1
                '(', '[', '{' -> { depth++; p++ }
                ')', ']' -> { depth--; p++ }
                '}' -> {
                    if (depth == 0) return Hole(if (format >= 0) format else p, format, p + 1)
                    depth--
                    p++
                }
                ':' -> { if (depth == 0 && format < 0) format = p; p++ }
                else -> p++
            }
        }
        return Hole(if (format >= 0) format else p, format, minOf(p, bufferEnd))
    }

    /** 给 BasaltStringLexer 用：在同一段文字上找洞 */
    fun reset(buffer: CharSequence, endOffset: Int) {
        this.buffer = buffer
        bufferEnd = endOffset
    }

    companion object {
        const val PREV_OTHER = 0
        const val PREV_VALUE = 1 // 名字、字面量、右括号：后面的 .x 是字段
        const val PREV_FN = 2    // fn：后面的名字是函数声明
        const val PREV_IMPORT = 3 // import：后面的 .x 是相对路径，不是枚举字面量

        // test 后面跟这些词时是只给测试用的声明（规格 S 16.4）
        private val TEST_DECL_WORDS = setOf("const", "var", "fn", "threadlocal")

        private val OPERATORS = setOf(
            "=>", "...", "..", ".*", ".?", "?.",
            "+", "-", "*", "/", "%", "+%", "-%", "*%", "+|", "-|", "*|", "<<", ">>", "<<|",
            "&", "|", "^", "~", "!", "==", "!=", "<", ">", "<=", ">=",
            "=", "+=", "-=", "*=", "/=", "%=", "+%=", "-%=", "*%=", "+|=", "-|=", "*|=", "<<=", ">>=", "<<|=", "&=", "|=", "^=",
            "?", "||", ":",
            // 管道和符号运算符（syntax.md 第 6.4 节）
            "|>", "<|", "<|>", "<>", "<+>", "<*>", "~>", "**",
            "∘", "⊗", "⊕", "⊙", "×", "⋅", "∪", "∩", "∈", "∉", "⊂", "⊆", "⊃", "⊇", "≈", "≡",
        )

        fun isIdentStart(c: Char) = c == '_' || c in 'a'..'z' || c in 'A'..'Z'
        fun isIdentPart(c: Char) = isIdentStart(c) || c in '0'..'9'
    }
}

/**
 * 高亮时把字符串类的记号拆开：文字、转义（规格 L 7.2；不合法的单独标出）、插值的洞（{ } 和洞里按代码切的记号、: 后面的格式）。
 * 一次切完放进数组（一个字符串很短），洞里嵌套的字符串递归地拆。
 */
class BasaltStringLexer : LexerBase() {
    private var buffer: CharSequence = ""
    private var bufferEnd = 0
    private val starts = ArrayList<Int>()
    private val types = ArrayList<IElementType>()
    private var index = 0
    private var endOfAll = 0

    override fun start(buffer: CharSequence, startOffset: Int, endOffset: Int, initialState: Int) {
        this.buffer = buffer
        bufferEnd = endOffset
        starts.clear()
        types.clear()
        index = 0
        endOfAll = endOffset
        split(startOffset, endOffset)
    }

    override fun getState(): Int = 0
    override fun getTokenType(): IElementType? = if (index < types.size) types[index] else null
    override fun getTokenStart(): Int = starts[index]
    override fun getTokenEnd(): Int = if (index + 1 < starts.size) starts[index + 1] else endOfAll
    override fun advance() { index++ }
    override fun getBufferSequence(): CharSequence = buffer
    override fun getBufferEnd(): Int = bufferEnd

    private fun emit(start: Int, type: IElementType) {
        // 相邻的同类文字并成一个
        if (types.isNotEmpty() && types.last() == type && type == BasaltTokens.STRING) return
        starts.add(start)
        types.add(type)
    }

    private fun at(i: Int, end: Int): Char = if (i < end) buffer[i] else '\u0000'

    private fun split(start: Int, end: Int) {
        val c = buffer[start]
        when {
            c == '"' || c == '\'' -> text(start, start + 1, end, escapes = true, holes = false)
            c == '$' && at(start + 1, end) == '"' -> text(start, start + 2, end, escapes = true, holes = true)
            c == '$' -> text(start, start + 3, end, escapes = false, holes = true) // $\\ 行
            else -> emit(start, BasaltTokens.STRING)                               // \\ 行：没有转义
        }
    }

    private fun text(start: Int, bodyStart: Int, end: Int, escapes: Boolean, holes: Boolean) {
        emit(start, BasaltTokens.STRING)
        var p = bodyStart
        while (p < end) {
            val ch = buffer[p]
            when {
                escapes && ch == '\\' -> {
                    val len = escapeLength(p, end)
                    emit(p, if (len > 0) StringEscapesTokenTypes.VALID_STRING_ESCAPE_TOKEN else StringEscapesTokenTypes.INVALID_CHARACTER_ESCAPE_TOKEN)
                    p += if (len > 0) len else minOf(2, end - p)
                    if (p < end) emit(p, BasaltTokens.STRING)
                }
                holes && (ch == '{' || ch == '}') && at(p + 1, end) == ch -> {
                    emit(p, StringEscapesTokenTypes.VALID_STRING_ESCAPE_TOKEN)
                    p += 2
                    if (p < end) emit(p, BasaltTokens.STRING)
                }
                holes && ch == '{' -> p = hole(p, end)
                else -> p++
            }
        }
    }

    // \n \r \t \\ \' \" \0、\xNN、\u{1～6 位}：合法时返回长度，否则 0
    private fun escapeLength(p: Int, end: Int): Int {
        val e = at(p + 1, end)
        if (e in "nrt\\'\"0") return 2
        fun hex(ch: Char) = ch.isDigit() || ch.lowercaseChar() in 'a'..'f'
        if (e == 'x') return if (hex(at(p + 2, end)) && hex(at(p + 3, end))) 4 else 0
        if (e == 'u' && at(p + 2, end) == '{') {
            var q = p + 3
            while (q < end && hex(buffer[q])) q++
            val digits = q - (p + 3)
            return if (at(q, end) == '}' && digits in 1..6) q + 1 - p else 0
        }
        return 0
    }

    private fun hole(open: Int, end: Int): Int {
        val scanner = BasaltLexer().also { it.reset(buffer, end) }
        val h = scanner.scanHole(open + 1)
        emit(open, BasaltTokens.INTERPOLATION)
        // 洞里按代码切；嵌套的字符串再拆
        if (h.contentEnd > open + 1) {
            val code = BasaltLexer()
            code.start(buffer, open + 1, h.contentEnd, BasaltLexer.PREV_OTHER)
            while (code.tokenType != null) {
                val t = code.tokenType!!
                if (t in BasaltTokens.STRINGS) split(code.tokenStart, code.tokenEnd) else emit(code.tokenStart, t)
                code.advance()
            }
        }
        val closeAt = if (h.end > h.contentEnd && at(h.end - 1, end) == '}') h.end - 1 else h.end
        if (h.formatStart >= 0) emit(h.formatStart, BasaltTokens.FORMAT_SPEC)
        if (closeAt < h.end) emit(closeAt, BasaltTokens.INTERPOLATION)
        if (h.end < end) emit(h.end, BasaltTokens.STRING)
        return h.end
    }
}

/**
 * 高亮时把注释拆开（syntax.md 第 1.2 节；不分普通注释和文档注释）：行首的块标签（`@param` / `@error` / `@see` 名字、
 * `@return` / `@returns`、`@example`）标出标记和名字，反引号里的代码单独标出，别的照注释本身的颜色（base：行注释或块注释）。
 * 一行一行切：行注释跳过 //，块注释跳过 //* 和 *// 那两行、正文行的缩进。一个记号一次切完。
 */
class BasaltCommentLexer(private val base: IElementType) : LexerBase() {
    private var buffer: CharSequence = ""
    private var bufferEnd = 0
    private val starts = ArrayList<Int>()
    private val types = ArrayList<IElementType>()
    private var index = 0
    private var endOfAll = 0

    override fun start(buffer: CharSequence, startOffset: Int, endOffset: Int, initialState: Int) {
        this.buffer = buffer
        bufferEnd = endOffset
        starts.clear()
        types.clear()
        index = 0
        endOfAll = endOffset
        split(startOffset, endOffset)
    }

    override fun getState(): Int = 0
    override fun getTokenType(): IElementType? = if (index < types.size) types[index] else null
    override fun getTokenStart(): Int = starts[index]
    override fun getTokenEnd(): Int = if (index + 1 < starts.size) starts[index + 1] else endOfAll
    override fun advance() { index++ }
    override fun getBufferSequence(): CharSequence = buffer
    override fun getBufferEnd(): Int = bufferEnd

    private fun emit(start: Int, type: IElementType) {
        if (types.isNotEmpty() && types.last() == type) return // 相邻的同类并成一个
        starts.add(start)
        types.add(type)
    }

    private fun split(start: Int, end: Int) {
        emit(start, base)
        var lineStart = start
        while (lineStart < end) {
            var lineEnd = lineStart
            while (lineEnd < end && buffer[lineEnd] != '\n') lineEnd++
            var p = lineStart
            while (p < lineEnd && buffer[p] == ' ') p++
            val text = buffer.subSequence(p, lineEnd).toString().trimEnd()
            if (text != "//*" && text != "*//") { // 块的开头结尾那两行没有标签
                if (base == BasaltTokens.LINE_COMMENT && text.startsWith("//")) { p += 2; while (p < lineEnd && buffer[p] == ' ') p++ }
                line(p, lineEnd)
            }
            if (lineEnd < end) emit(lineEnd, base) // 换行还是注释
            lineStart = lineEnd + 1
        }
    }

    // 一行里去掉前缀以后的部分：开头的块标签和它的名字、反引号里的代码
    private fun line(start: Int, end: Int) {
        var p = start
        val tag = TAGS.firstOrNull { t -> p + t.length <= end && buffer.subSequence(p, p + t.length).toString() == t && (p + t.length == end || buffer[p + t.length] == ' ') }
        if (tag != null) {
            emit(p, BasaltTokens.DOC_TAG)
            p += tag.length
            if (tag in NAMED) {
                var q = p
                while (q < end && buffer[q] == ' ') q++
                var e = q
                while (e < end && buffer[e] != ' ') e++
                if (e > q) {
                    emit(p, base)
                    emit(q, BasaltTokens.DOC_TAG_VALUE)
                    p = e
                }
            }
            if (p < end) emit(p, base)
        }
        while (p < end) { // `代码`
            if (buffer[p] == '`') {
                var q = p + 1
                while (q < end && buffer[q] != '`') q++
                if (q < end) {
                    emit(p, BasaltTokens.DOC_CODE)
                    p = q + 1
                    if (p < end) emit(p, base)
                    continue
                }
            }
            p++
        }
    }

    private companion object {
        val TAGS = listOf("@param", "@returns", "@return", "@error", "@example", "@see")
        val NAMED = setOf("@param", "@error", "@see") // 后面跟一个名字
    }
}

// TODO 的索引（照 intellij-community 的 TOML 插件）：注释里的 TODO / FIXME 进 TODO 工具窗口、编辑器里高亮；
// 词法这一层就够（注释只有 // 和 //* … *// 两种记号）
class BasaltTodoIndexPatternBuilder : IndexPatternBuilder {
    override fun getIndexingLexer(file: PsiFile): Lexer? = if (file is BasaltFile) BasaltLexer() else null
    override fun getCommentTokenSet(file: PsiFile): TokenSet? = if (file is BasaltFile) BasaltTokens.COMMENTS else null
    override fun getCommentStartDelta(tokenType: IElementType?): Int = when (tokenType) {
        BasaltTokens.LINE_COMMENT -> 2 // //
        BasaltTokens.BLOCK_COMMENT -> 3 // //*
        else -> 0
    }
    override fun getCommentEndDelta(tokenType: IElementType?): Int = if (tokenType == BasaltTokens.BLOCK_COMMENT) 3 else 0 // *//
}

class BasaltTodoIndexer : LexerBasedTodoIndexer() {
    override fun createLexer(consumer: OccurrenceConsumer): Lexer =
        object : BaseFilterLexer(BasaltLexer(), consumer) {
            override fun advance() {
                if (myDelegate.tokenType in BasaltTokens.COMMENTS) {
                    scanWordsInToken(UsageSearchContext.IN_COMMENTS.toInt(), false, false)
                    advanceTodoItemCountsInToken()
                }
                myDelegate.advance()
            }
        }
}
