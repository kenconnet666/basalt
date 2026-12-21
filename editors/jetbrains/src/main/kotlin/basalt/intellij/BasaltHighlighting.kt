// 语法高亮：配色键（都挂在平台的默认配色上，换主题自动跟着变；Rider 系的主题另有 colorSchemes/ 里的一份，
// 结构体、枚举、名字空间和它们的 C# / C++ 一个颜色）、高亮器（词法 + 字符串拆分的一层）、语义着色（basalt lsp 的 semantic tokens → 配色键）、
// 设置里 Editor | Color Scheme | basalt 的配色页、彩虹括号（BasaltRainbowAnnotator）。分类同 editors/tree-sitter-basalt/queries/highlights.scm。
package basalt.intellij

import com.intellij.lang.annotation.AnnotationHolder
import com.intellij.lang.annotation.Annotator
import com.intellij.lang.annotation.HighlightSeverity
import com.intellij.lexer.LayeredLexer
import com.intellij.lexer.Lexer
import com.intellij.openapi.editor.DefaultLanguageHighlighterColors as D
import com.intellij.openapi.editor.HighlighterColors
import com.intellij.openapi.editor.colors.TextAttributesKey
import com.intellij.openapi.editor.colors.TextAttributesKey.createTextAttributesKey
import com.intellij.openapi.fileTypes.SyntaxHighlighter
import com.intellij.openapi.fileTypes.SyntaxHighlighterBase
import com.intellij.openapi.options.colors.AttributesDescriptor
import com.intellij.openapi.options.colors.ColorDescriptor
import com.intellij.openapi.options.colors.ColorSettingsPage
import com.intellij.openapi.project.DumbAware
import com.intellij.openapi.util.TextRange
import com.intellij.psi.PsiElement
import com.intellij.psi.StringEscapesTokenTypes
import com.intellij.psi.TokenType
import com.intellij.psi.tree.IElementType
import com.intellij.psi.tree.TokenSet
import com.intellij.psi.util.CachedValueProvider
import com.intellij.psi.util.CachedValuesManager
import javax.swing.Icon

object BasaltColors {
    @JvmField val LINE_COMMENT = createTextAttributesKey("BASALT_LINE_COMMENT", D.LINE_COMMENT)
    @JvmField val BLOCK_COMMENT = createTextAttributesKey("BASALT_BLOCK_COMMENT", D.BLOCK_COMMENT)
    @JvmField val DOC_TAG = createTextAttributesKey("BASALT_DOC_TAG", D.DOC_COMMENT_TAG)
    @JvmField val DOC_TAG_VALUE = createTextAttributesKey("BASALT_DOC_TAG_VALUE", D.DOC_COMMENT_TAG_VALUE)
    @JvmField val DOC_CODE = createTextAttributesKey("BASALT_DOC_CODE", D.DOC_COMMENT_MARKUP)
    @JvmField val KEYWORD = createTextAttributesKey("BASALT_KEYWORD", D.KEYWORD)
    @JvmField val PRIMITIVE_TYPE = createTextAttributesKey("BASALT_PRIMITIVE_TYPE", D.KEYWORD)
    @JvmField val STRING = createTextAttributesKey("BASALT_STRING", D.STRING)
    @JvmField val VALID_ESCAPE = createTextAttributesKey("BASALT_VALID_ESCAPE", D.VALID_STRING_ESCAPE)
    @JvmField val INVALID_ESCAPE = createTextAttributesKey("BASALT_INVALID_ESCAPE", D.INVALID_STRING_ESCAPE)
    @JvmField val INTERPOLATION = createTextAttributesKey("BASALT_INTERPOLATION", D.KEYWORD)
    @JvmField val FORMAT_SPEC = createTextAttributesKey("BASALT_FORMAT_SPEC", D.VALID_STRING_ESCAPE)
    @JvmField val NUMBER = createTextAttributesKey("BASALT_NUMBER", D.NUMBER)
    @JvmField val IDENTIFIER = createTextAttributesKey("BASALT_IDENTIFIER", D.IDENTIFIER)
    @JvmField val TYPE_NAME = createTextAttributesKey("BASALT_TYPE_NAME", D.CLASS_NAME)
    @JvmField val FUNCTION_DECLARATION = createTextAttributesKey("BASALT_FUNCTION_DECLARATION", D.FUNCTION_DECLARATION)
    @JvmField val FUNCTION_CALL = createTextAttributesKey("BASALT_FUNCTION_CALL", D.FUNCTION_CALL)
    @JvmField val BUILTIN = createTextAttributesKey("BASALT_BUILTIN", D.PREDEFINED_SYMBOL)
    @JvmField val ANNOTATION = createTextAttributesKey("BASALT_ANNOTATION", D.METADATA)
    @JvmField val INFER = createTextAttributesKey("BASALT_INFER", D.PARAMETER)
    @JvmField val ENUM_LITERAL = createTextAttributesKey("BASALT_ENUM_LITERAL", D.CONSTANT)
    // 语义着色（basalt lsp 给的种类，见 BasaltSemanticTokens）
    @JvmField val NAMESPACE = createTextAttributesKey("BASALT_NAMESPACE", D.IDENTIFIER)
    @JvmField val STRUCT = createTextAttributesKey("BASALT_STRUCT", D.CLASS_NAME)
    @JvmField val ENUM = createTextAttributesKey("BASALT_ENUM", D.CLASS_NAME)
    @JvmField val TYPE_PARAMETER = createTextAttributesKey("BASALT_TYPE_PARAMETER", TYPE_NAME)
    @JvmField val METHOD = createTextAttributesKey("BASALT_METHOD", D.INSTANCE_METHOD)
    @JvmField val PARAMETER = createTextAttributesKey("BASALT_PARAMETER", D.PARAMETER)
    @JvmField val VARIABLE = createTextAttributesKey("BASALT_VARIABLE", D.LOCAL_VARIABLE)
    @JvmField val CONSTANT = createTextAttributesKey("BASALT_CONSTANT", D.CONSTANT)
    @JvmField val FIELD = createTextAttributesKey("BASALT_FIELD", D.INSTANCE_FIELD)
    @JvmField val LABEL = createTextAttributesKey("BASALT_LABEL", D.LABEL) // outer: while、break :outer
    @JvmField val OPERATOR = createTextAttributesKey("BASALT_OPERATOR", D.OPERATION_SIGN)
    @JvmField val PARENTHESES = createTextAttributesKey("BASALT_PARENTHESES", D.PARENTHESES)
    @JvmField val BRACKETS = createTextAttributesKey("BASALT_BRACKETS", D.BRACKETS)
    @JvmField val BRACES = createTextAttributesKey("BASALT_BRACES", D.BRACES)
    @JvmField val COMMA = createTextAttributesKey("BASALT_COMMA", D.COMMA)
    @JvmField val SEMICOLON = createTextAttributesKey("BASALT_SEMICOLON", D.SEMICOLON)
    @JvmField val DOT = createTextAttributesKey("BASALT_DOT", D.DOT)
    @JvmField val BAD_CHARACTER = createTextAttributesKey("BASALT_BAD_CHARACTER", HighlighterColors.BAD_CHARACTER)
    // 彩虹括号的第 1～5 层（再往里从头轮）：颜色在 colorSchemes/BasaltDefault.xml、BasaltDarcula.xml（别的方案从这两个继承）；没配的退到花括号的颜色
    @JvmField val RAINBOW = Array(5) { createTextAttributesKey("BASALT_RAINBOW_${it + 1}", D.BRACES) }
}

class BasaltSyntaxHighlighter : SyntaxHighlighterBase() {
    // 字符串类的记号再过一层：转义、插值的洞；注释再过一层（不分普通注释和文档注释）：@param / @return、参数名、`代码`
    override fun getHighlightingLexer(): Lexer = LayeredLexer(BasaltLexer()).apply {
        registerLayer(BasaltStringLexer(), *BasaltTokens.STRINGS.types)
        registerLayer(BasaltCommentLexer(BasaltTokens.LINE_COMMENT), BasaltTokens.LINE_COMMENT)
        registerLayer(BasaltCommentLexer(BasaltTokens.BLOCK_COMMENT), BasaltTokens.BLOCK_COMMENT)
    }

    override fun getTokenHighlights(tokenType: IElementType): Array<TextAttributesKey> = pack(ATTRIBUTES[tokenType])

    private companion object {
        val ATTRIBUTES: Map<IElementType, TextAttributesKey> = buildMap {
            put(BasaltTokens.LINE_COMMENT, BasaltColors.LINE_COMMENT)
            put(BasaltTokens.BLOCK_COMMENT, BasaltColors.BLOCK_COMMENT)
            put(BasaltTokens.DOC_TAG, BasaltColors.DOC_TAG)
            put(BasaltTokens.DOC_TAG_VALUE, BasaltColors.DOC_TAG_VALUE)
            put(BasaltTokens.DOC_CODE, BasaltColors.DOC_CODE)
            put(BasaltTokens.KEYWORD, BasaltColors.KEYWORD)
            put(BasaltTokens.PRIMITIVE_TYPE, BasaltColors.PRIMITIVE_TYPE)
            for (t in BasaltTokens.STRINGS.types) put(t, BasaltColors.STRING)
            put(StringEscapesTokenTypes.VALID_STRING_ESCAPE_TOKEN, BasaltColors.VALID_ESCAPE)
            put(StringEscapesTokenTypes.INVALID_CHARACTER_ESCAPE_TOKEN, BasaltColors.INVALID_ESCAPE)
            put(StringEscapesTokenTypes.INVALID_UNICODE_ESCAPE_TOKEN, BasaltColors.INVALID_ESCAPE)
            put(BasaltTokens.INTERPOLATION, BasaltColors.INTERPOLATION)
            put(BasaltTokens.FORMAT_SPEC, BasaltColors.FORMAT_SPEC)
            put(BasaltTokens.NUMBER, BasaltColors.NUMBER)
            put(BasaltTokens.IDENTIFIER, BasaltColors.IDENTIFIER)
            put(BasaltTokens.TYPE_NAME, BasaltColors.TYPE_NAME)
            put(BasaltTokens.FUNCTION_DECLARATION, BasaltColors.FUNCTION_DECLARATION)
            put(BasaltTokens.FUNCTION_CALL, BasaltColors.FUNCTION_CALL)
            put(BasaltTokens.BUILTIN, BasaltColors.BUILTIN)
            put(BasaltTokens.ANNOTATION, BasaltColors.ANNOTATION)
            put(BasaltTokens.INFER, BasaltColors.INFER)
            put(BasaltTokens.ENUM_LITERAL, BasaltColors.ENUM_LITERAL)
            put(BasaltTokens.FIELD_INIT, BasaltColors.FIELD)
            put(BasaltTokens.OPERATOR, BasaltColors.OPERATOR)
            put(BasaltTokens.LPAREN, BasaltColors.PARENTHESES)
            put(BasaltTokens.RPAREN, BasaltColors.PARENTHESES)
            put(BasaltTokens.LBRACKET, BasaltColors.BRACKETS)
            put(BasaltTokens.RBRACKET, BasaltColors.BRACKETS)
            put(BasaltTokens.LBRACE, BasaltColors.BRACES)
            put(BasaltTokens.RBRACE, BasaltColors.BRACES)
            put(BasaltTokens.COMMA, BasaltColors.COMMA)
            put(BasaltTokens.SEMICOLON, BasaltColors.SEMICOLON)
            put(BasaltTokens.DOT, BasaltColors.DOT)
            put(TokenType.BAD_CHARACTER, BasaltColors.BAD_CHARACTER)
        }
    }
}

class BasaltColorSettingsPage : ColorSettingsPage {
    override fun getDisplayName(): String = "basalt"
    override fun getIcon(): Icon = BasaltIcons.FILE
    override fun getHighlighter(): SyntaxHighlighter = BasaltSyntaxHighlighter()
    // 预览里用 <名字>…</名字> 标出语义着色（平时由 basalt lsp 给）
    override fun getAdditionalHighlightingTagToDescriptorMap(): Map<String, TextAttributesKey> = mapOf(
        "ns" to BasaltColors.NAMESPACE, "struct" to BasaltColors.STRUCT, "enum" to BasaltColors.ENUM, "method" to BasaltColors.METHOD,
        "param" to BasaltColors.PARAMETER, "tparam" to BasaltColors.TYPE_PARAMETER, "var" to BasaltColors.VARIABLE, "const" to BasaltColors.CONSTANT, "field" to BasaltColors.FIELD,
        "r1" to BasaltColors.RAINBOW[0], "r2" to BasaltColors.RAINBOW[1], "r3" to BasaltColors.RAINBOW[2],
    )
    override fun getAttributeDescriptors(): Array<AttributesDescriptor> = DESCRIPTORS
    override fun getColorDescriptors(): Array<ColorDescriptor> = ColorDescriptor.EMPTY_ARRAY

    override fun getDemoText(): String = """
        //*
        示例模块：配色页的预览（块注释；文件开头这一段是模块说明）
        *//
        import <ns>std</ns>.<ns>mem</ns>.<struct>Allocator</struct>;

        // 一个待办事项
        pub const <struct>Todo</struct> = struct {
            @min_len(1) <field>title</field>: []const u8,
            <field>done</field>: bool = false,
            <field>priority</field>: <enum>Priority</enum> = .normal,

            pub fn <method>is_open</method>(<param>self</param>: <struct>Todo</struct>) bool {
                return !<param>self</param>.<field>done</field>;
            }
        };

        const <enum>Priority</enum> = enum { low, normal, high };
        const <const>max_items</const> = 64;

        // 数一数还没做完的，最多看 `limit` 条
        // @param items 待办事项
        // @param limit 最多看几条
        // @return 没做完的条数
        pub fn summary(<param>items</param>: []const <struct>Todo</struct>, <param>limit</param>: usize) anyerror!usize {
            var <var>count</var>: usize = 0;
            for (<param>items</param>, 0..) |<param>item</param>, <param>i</param>| {
                if (<param>i</param> >= <param>limit</param> or <param>i</param> >= <const>max_items</const>) break;
                if (<param>item</param>.<method>is_open</method>() and <param>item</param>.<field>priority</field> != .low) <var>count</var> += 1;
            }
            const <var>todo</var> = <struct>Todo</struct>{ .title = "买菜", .priority = .high };
            const <var>sizes</var> = <r1>[</r1>_<r1>]</r1>usize<r1>{</r1> <r2>(</r2><r3>(</r3><param>limit</param> + 1<r3>)</r3> * 2<r2>)</r2>, <const>max_items</const> <r1>}</r1>;
            _ = <var>sizes</var>;
            _ = <var>todo</var>;
            <ns>std</ns>.<ns>io</ns>.println(${'$'}"共 {count} 项，前 {limit:>4} 条\t\q");
            const banner =
                \\多行字符串
                \\没有转义
            ;
            _ = banner;
            return if (count == 0) error.Empty else count * 0x10 + 1.5e3 as usize;
        }

        fn max(${'$'}T: type, a: T, b: T) T {
            return if (a > b) a else b;
        }
    """.trimIndent()

    private companion object {
        val DESCRIPTORS = arrayOf(
            AttributesDescriptor("Comments//Line comment", BasaltColors.LINE_COMMENT),
            AttributesDescriptor("Comments//Block comment", BasaltColors.BLOCK_COMMENT),
            AttributesDescriptor("Comments//Doc tag (@param, @return)", BasaltColors.DOC_TAG),
            AttributesDescriptor("Comments//Doc tag name", BasaltColors.DOC_TAG_VALUE),
            AttributesDescriptor("Comments//Code in comments (`…`)", BasaltColors.DOC_CODE),
            AttributesDescriptor("Keyword", BasaltColors.KEYWORD),
            AttributesDescriptor("Primitive type", BasaltColors.PRIMITIVE_TYPE),
            AttributesDescriptor("Strings//String", BasaltColors.STRING),
            AttributesDescriptor("Strings//Valid escape", BasaltColors.VALID_ESCAPE),
            AttributesDescriptor("Strings//Invalid escape", BasaltColors.INVALID_ESCAPE),
            AttributesDescriptor("Strings//Interpolation braces", BasaltColors.INTERPOLATION),
            AttributesDescriptor("Strings//Format spec", BasaltColors.FORMAT_SPEC),
            AttributesDescriptor("Number", BasaltColors.NUMBER),
            AttributesDescriptor("Identifiers//Identifier", BasaltColors.IDENTIFIER),
            AttributesDescriptor("Identifiers//Type name", BasaltColors.TYPE_NAME),
            AttributesDescriptor("Identifiers//Function declaration", BasaltColors.FUNCTION_DECLARATION),
            AttributesDescriptor("Identifiers//Function call", BasaltColors.FUNCTION_CALL),
            AttributesDescriptor("Identifiers//Inferred comptime parameter (\$T)", BasaltColors.INFER),
            AttributesDescriptor("Identifiers//Enum literal (.name)", BasaltColors.ENUM_LITERAL),
            AttributesDescriptor("Semantic//Module or package", BasaltColors.NAMESPACE),
            AttributesDescriptor("Semantic//Struct or union", BasaltColors.STRUCT),
            AttributesDescriptor("Semantic//Enum", BasaltColors.ENUM),
            AttributesDescriptor("Semantic//Type parameter (T: type)", BasaltColors.TYPE_PARAMETER),
            AttributesDescriptor("Semantic//Method", BasaltColors.METHOD),
            AttributesDescriptor("Semantic//Parameter", BasaltColors.PARAMETER),
            AttributesDescriptor("Semantic//Local or global variable", BasaltColors.VARIABLE),
            AttributesDescriptor("Semantic//Compile-time constant", BasaltColors.CONSTANT),
            AttributesDescriptor("Semantic//Loop or switch label", BasaltColors.LABEL),
            AttributesDescriptor("Semantic//Field (also .name = in initializers)", BasaltColors.FIELD),
            AttributesDescriptor("Builtin (#name)", BasaltColors.BUILTIN),
            AttributesDescriptor("Annotation (@name)", BasaltColors.ANNOTATION),
            AttributesDescriptor("Braces and Operators//Operator", BasaltColors.OPERATOR),
            AttributesDescriptor("Braces and Operators//Parentheses", BasaltColors.PARENTHESES),
            AttributesDescriptor("Braces and Operators//Brackets", BasaltColors.BRACKETS),
            AttributesDescriptor("Braces and Operators//Braces", BasaltColors.BRACES),
            AttributesDescriptor("Braces and Operators//Comma", BasaltColors.COMMA),
            AttributesDescriptor("Braces and Operators//Semicolon", BasaltColors.SEMICOLON),
            AttributesDescriptor("Braces and Operators//Dot", BasaltColors.DOT),
            AttributesDescriptor("Bad character", BasaltColors.BAD_CHARACTER),
            *Array(BasaltColors.RAINBOW.size) { AttributesDescriptor("Rainbow brackets//Level ${it + 1}", BasaltColors.RAINBOW[it]) },
        )
    }
}

/**
 * 彩虹括号（用户 2026-12-14 要的：插件自带、不用第三方插件）：按词法的记号配对——字符串、注释里的括号不算，插值字符串
 * `$"…{…}…"` 洞里的代码照样配（洞的 `{ }` 算一层、颜色照插值的）；`( [ {` 一起数层数（同 VS Code 的括号配对着色），
 * 第 n 层用第 n % 5 种颜色；配不上的（多出来的、种类不对的、没合上的）不上色，语法错误由 basalt lsp 报。
 * 整个文件算一遍、缓存在文件上（PSI 一变就重算）；每个括号记号（和插值字符串记号里的括号）各自上色，局部重新高亮时也对。
 * 设置里能关（Settings | Languages & Frameworks | basalt）。
 */
class BasaltRainbowAnnotator : Annotator, DumbAware {
    override fun annotate(element: PsiElement, holder: AnnotationHolder) {
        if (element.node?.elementType !in HOSTS) return
        if (!BasaltSettings.getInstance().rainbowBrackets) return
        val file = element.containingFile as? BasaltFile ?: return
        val levels = CachedValuesManager.getCachedValue(file) { CachedValueProvider.Result.create(RainbowLevels.of(file.viewProvider.contents), file) }
        val range = element.textRange
        levels.forEachIn(range.startOffset, range.endOffset) { offset, depth ->
            holder.newSilentAnnotation(HighlightSeverity.INFORMATION).range(TextRange(offset, offset + 1))
                .textAttributes(BasaltColors.RAINBOW[depth % BasaltColors.RAINBOW.size]).create()
        }
    }

    private companion object {
        val HOSTS = TokenSet.create(
            BasaltTokens.LPAREN, BasaltTokens.RPAREN, BasaltTokens.LBRACKET, BasaltTokens.RBRACKET, BasaltTokens.LBRACE, BasaltTokens.RBRACE,
            BasaltTokens.ISTRING, BasaltTokens.ISTRING_LINE,
        )
    }
}

/** 配上了的括号：位置（升序）和层数（最外层是 0） */
class RainbowLevels private constructor(private val offsets: IntArray, private val depths: IntArray) {
    fun forEachIn(start: Int, end: Int, f: (offset: Int, depth: Int) -> Unit) {
        var i = offsets.binarySearch(start).let { if (it < 0) -it - 1 else it }
        while (i < offsets.size && offsets[i] < end) {
            f(offsets[i], depths[i])
            i++
        }
    }

    // range：这一层里出现过 ..（数学区间 [0..n)、(a..b]）：左右括号可以不一样，) 和 ] 都能合上它
    private class Open(val close: Char, val offset: Int, val colored: Boolean, var range: Boolean = false)

    companion object {
        fun of(text: CharSequence): RainbowLevels {
            val stack = ArrayList<Open>()
            val found = ArrayList<Long>() // 位置 << 8 | 层数，最后按位置排
            fun open(offset: Int, close: Char, colored: Boolean) = stack.add(Open(close, offset, colored))
            fun close(offset: Int, ch: Char, colored: Boolean) {
                val top = stack.lastOrNull()
                val at = if (top != null && top.range && (ch == ')' || ch == ']')) stack.size - 1 else stack.indexOfLast { it.close == ch }
                if (at < 0) return // 多出来的右括号
                while (stack.size > at + 1) stack.removeAt(stack.size - 1) // 中间没合上的不上色
                val o = stack.removeAt(at)
                val depth = stack.size.toLong()
                if (o.colored) found.add(o.offset.toLong() shl 8 or depth.coerceAtMost(255))
                if (colored) found.add(offset.toLong() shl 8 or depth.coerceAtMost(255))
            }
            fun token(type: IElementType, start: Int, end: Int) {
                when (type) {
                    BasaltTokens.OPERATOR -> if (end - start == 2 && text[start] == '.' && text[start + 1] == '.') {
                        val top = stack.lastOrNull()
                        if (top != null && (top.close == ')' || top.close == ']')) top.range = true
                    }
                    BasaltTokens.LPAREN -> open(start, ')', true)
                    BasaltTokens.LBRACKET -> open(start, ']', true)
                    BasaltTokens.LBRACE -> open(start, '}', true)
                    BasaltTokens.RPAREN -> close(start, ')', true)
                    BasaltTokens.RBRACKET -> close(start, ']', true)
                    BasaltTokens.RBRACE -> close(start, '}', true)
                    BasaltTokens.INTERPOLATION -> if (text[start] == '{') open(start, '}', false) else close(start, '}', false)
                }
            }
            val lexer = BasaltLexer()
            lexer.start(text, 0, text.length, 0)
            while (true) {
                val type = lexer.tokenType ?: break
                if (type == BasaltTokens.ISTRING || type == BasaltTokens.ISTRING_LINE) { // 插值字符串：拆开，洞里的代码照样配
                    val parts = BasaltStringLexer()
                    parts.start(text, lexer.tokenStart, lexer.tokenEnd, 0)
                    while (true) {
                        token(parts.tokenType ?: break, parts.tokenStart, parts.tokenEnd)
                        parts.advance()
                    }
                } else {
                    token(type, lexer.tokenStart, lexer.tokenEnd)
                }
                lexer.advance()
            }
            found.sort()
            return RainbowLevels(IntArray(found.size) { (found[it] shr 8).toInt() }, IntArray(found.size) { (found[it] and 0xFF).toInt() })
        }
    }
}
