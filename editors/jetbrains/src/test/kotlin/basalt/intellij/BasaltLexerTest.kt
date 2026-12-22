package basalt.intellij

import com.intellij.lexer.Lexer
import com.intellij.psi.TokenType
import org.junit.Assert.assertEquals
import org.junit.Test
import java.nio.file.Files
import java.nio.file.Path

class BasaltLexerTest {
    private fun dump(lexer: Lexer, text: String): String {
        lexer.start(text)
        val out = ArrayList<String>()
        while (lexer.tokenType != null) {
            if (lexer.tokenType != TokenType.WHITE_SPACE) out.add("${lexer.tokenType} '${text.substring(lexer.tokenStart, lexer.tokenEnd)}'")
            lexer.advance()
        }
        return out.joinToString("\n")
    }

    @Test
    fun `紧凑 lambda 的箭头与按位或赋值`() {
        assertEquals(
            """
            OPERATOR '|'
            IDENTIFIER 'n'
            OPERATOR '|'
            OPERATOR '=>'
            IDENTIFIER 'n'
            OPERATOR '||'
            OPERATOR '=>'
            NUMBER '1'
            OPERATOR '|='
            """.trimIndent(),
            dump(BasaltLexer(), "|n|=>n ||=>1 |="),
        )
    }

    @Test
    fun `声明、调用、类型名、枚举字面量和字段`() {
        assertEquals(
            """
            KEYWORD 'pub'
            KEYWORD 'fn'
            FUNCTION_DECLARATION 'area'
            ( '('
            IDENTIFIER 's'
            OPERATOR ':'
            TYPE_NAME 'Shape'
            ) ')'
            PRIMITIVE_TYPE 'u32'
            { '{'
            KEYWORD 'return'
            FUNCTION_CALL 'scale'
            ( '('
            IDENTIFIER 's'
            . '.'
            IDENTIFIER 'w'
            , ','
            ENUM_LITERAL '.twice'
            ) ')'
            OPERATOR '+%'
            NUMBER '0x1.8p3'
            ; ';'
            } '}'
            """.trimIndent(),
            dump(BasaltLexer(), "pub fn area(s: Shape) u32 { return scale(s.w, .twice) +% 0x1.8p3; }"),
        )
    }

    @Test
    fun `注释、内建、注解、推断参数、区间、反引号名字`() {
        assertEquals(
            """
            LINE_COMMENT '/// doc'
            LINE_COMMENT '//// plain'
            LINE_COMMENT '//! module'
            ANNOTATION '@min_len'
            BUILTIN '#import'
            INFER '${'$'}T'
            NUMBER '1'
            OPERATOR '..'
            IDENTIFIER 'n'
            IDENTIFIER '`error`'
            . '.'
            { '{'
            } '}'
            OPERATOR '<<|='
            OPERATOR '?.'
            """.trimIndent(),
            dump(BasaltLexer(), "/// doc\n//// plain\n//! module\n@min_len #import ${'$'}T 1..n `error` .{} <<|= ?."),
        )
    }

    @Test
    fun `限定名的注解是一个记号，按名字的参数照常切`() {
        assertEquals(
            """
            ANNOTATION '@orm.column'
            ( '('
            FIELD_INIT '.length'
            OPERATOR '='
            NUMBER '50'
            ) ')'
            ANNOTATION '@a'
            . '.'
            """.trimIndent(),
            dump(BasaltLexer(), "@orm.column(.length = 50) @a ."),
        )
    }

    @Test
    fun `插值字符串是一个记号，高亮时拆成文字、洞、格式和转义`() {
        val text = "${'$'}\"a {f(\"x\")} {n:>4} {{ \\t \\q\""
        assertEquals("ISTRING '$text'", dump(BasaltLexer(), text))
        assertEquals(
            """
            STRING '${'$'}"a '
            INTERPOLATION '{'
            FUNCTION_CALL 'f'
            ( '('
            STRING '"x"'
            ) ')'
            INTERPOLATION '}'
            STRING ' '
            INTERPOLATION '{'
            IDENTIFIER 'n'
            FORMAT_SPEC ':>4'
            INTERPOLATION '}'
            STRING ' '
            VALID_STRING_ESCAPE_TOKEN '{{'
            STRING ' '
            VALID_STRING_ESCAPE_TOKEN '\t'
            STRING ' '
            INVALID_CHARACTER_ESCAPE_TOKEN '\q'
            STRING '"'
            """.trimIndent(),
            dump(BasaltSyntaxHighlighter().highlightingLexer, text),
        )
    }

    @Test
    fun `初始化里的「点名字 等号」是字段名，比较里的还是枚举字面量；import 后面的点不是枚举字面量`() {
        assertEquals(
            """
            . '.'
            { '{'
            FIELD_INIT '.alloc'
            OPERATOR '='
            IDENTIFIER 'a'
            , ','
            ENUM_LITERAL '.low'
            OPERATOR '=='
            IDENTIFIER 'p'
            } '}'
            """.trimIndent(),
            dump(BasaltLexer(), ".{ .alloc = a, .low == p }"),
        )
        assertEquals(
            """
            KEYWORD 'import'
            . '.'
            IDENTIFIER 'helper'
            . '.'
            TYPE_NAME 'Vec'
            ; ';'
            """.trimIndent(),
            dump(BasaltLexer(), "import .helper.Vec;"),
        )
    }

    @Test
    fun `链式查询的方法是普通的调用，where 只在约束和守卫的位置是关键字`() {
        assertEquals(
            """
            IDENTIFIER 'db'
            . '.'
            FUNCTION_CALL 'from'
            ( '('
            TYPE_NAME 'User'
            ) ')'
            . '.'
            FUNCTION_CALL 'where'
            ( '('
            IDENTIFIER 'f'
            ) ')'
            . '.'
            FUNCTION_CALL 'select'
            ( '('
            IDENTIFIER 'f'
            ) ')'
            """.trimIndent(),
            dump(BasaltLexer(), "db.from(User).where(f).select(f)"),
        )
        assertEquals("KEYWORD 'where'\nTYPE_NAME 'Text'\nOPERATOR ':'\nTYPE_NAME 'Shape'", dump(BasaltLexer(), "where Text: Shape"))
        assertEquals("KEYWORD 'fn'\nFUNCTION_DECLARATION 'where'\n( '('\n) ')'", dump(BasaltLexer(), "fn where()"))
    }

    @Test
    fun `in、is 夹在两个值中间是关键字，叫这些名字的变量不算`() {
        assertEquals("KEYWORD 'for'\nIDENTIFIER 'x'\nKEYWORD 'in'\nIDENTIFIER 'xs'", dump(BasaltLexer(), "for x in xs"))
        assertEquals("IDENTIFIER 'in'\nOPERATOR '='\nIDENTIFIER 'from'", dump(BasaltLexer(), "in = from"))
    }

    @Test
    fun `fuzz 块；scope、take 是普通的名字（第十四批去掉了）`() {
        assertEquals(
            """
            KEYWORD 'fuzz'
            STRING '"p"'
            FUNCTION_CALL 'scope'
            ( '('
            IDENTIFIER 'a'
            ) ')'
            IDENTIFIER 'm'
            OPERATOR ':'
            IDENTIFIER 'take'
            IDENTIFIER 'm'
            IDENTIFIER 'take'
            OPERATOR '='
            NUMBER '1'
            """.trimIndent(),
            dump(BasaltLexer(), "fuzz \"p\" scope(a) m: take m take = 1"),
        )
    }

    @Test
    fun `scope、using 都不是关键字`() {
        assertEquals(
            """
            IDENTIFIER 'scope'
            IDENTIFIER 'g'
            OPERATOR '='
            IDENTIFIER 'using'
            IDENTIFIER '_'
            OPERATOR '='
            FUNCTION_CALL 'using'
            ( '('
            ) ')'
            IDENTIFIER 'scope'
            OPERATOR '=='
            NUMBER '1'
            """.trimIndent(),
            dump(BasaltLexer(), "scope g = using _ = using() scope == 1"),
        )
    }

    @Test
    fun `多行字符串到行尾，字符和普通字符串一样有转义`() {
        val text = """
            \\a "b" {c}
            ${'$'}\\{x}
            '\u{4e2d}'
        """.trimIndent()
        assertEquals(
            """
            MULTILINE_STRING '\\a "b" {c}'
            ISTRING_LINE '${'$'}\\{x}'
            CHAR ''\u{4e2d}''
            """.trimIndent(),
            dump(BasaltLexer(), text),
        )
    }

    // 从任何一个记号的开头带着它的状态重新切，结果要和一口气切的一样（编辑器增量重高亮靠这个）
    @Test
    fun `从任何记号带状态重启结果一样`() {
        val files = listOf("../../examples", "../../std").flatMap { dir -> Path.of(dir).toFile().walk().filter { it.extension == "bsl" }.toList() }
        check(files.size >= 5)
        for (file in files) checkRestart(Files.readString(file.toPath()))
    }

    private fun checkRestart(text: String) {
        val full = BasaltLexer()
        full.start(text)
        val tokens = ArrayList<Triple<Int, Int, Int>>() // start、state、type 的序号
        while (full.tokenType != null) {
            tokens.add(Triple(full.tokenStart, full.state, full.tokenType!!.index.toInt()))
            full.advance()
        }
        for (k in tokens.indices step 7) {
            val (start, state, _) = tokens[k]
            val again = BasaltLexer()
            again.start(text, start, text.length, state)
            var j = k
            while (again.tokenType != null) {
                assertEquals("restart at $start", tokens[j].first, again.tokenStart)
                assertEquals("restart at $start", tokens[j].third, again.tokenType!!.index.toInt())
                again.advance()
                j++
            }
            assertEquals(tokens.size, j)
        }
    }

    // 注释的块标签（syntax.md 第 1.2 节；不分普通注释和文档注释）：带名字的（@param / @error / @see）标出名字，@return / @example 只标标签
    @Test
    fun `注释里的块标签`() {
        assertEquals(
            """
            LINE_COMMENT '// '
            DOC_TAG '@error'
            LINE_COMMENT ' '
            DOC_TAG_VALUE 'missing'
            LINE_COMMENT ' 文件不在'
            """.trimIndent(),
            dump(BasaltCommentLexer(BasaltTokens.LINE_COMMENT), "// @error missing 文件不在"),
        )
        assertEquals("LINE_COMMENT '// '\nDOC_TAG '@example'", dump(BasaltCommentLexer(BasaltTokens.LINE_COMMENT), "// @example"))
        assertEquals("LINE_COMMENT '// '\nDOC_TAG '@see'\nLINE_COMMENT ' '\nDOC_TAG_VALUE 'Vec2.len2'", dump(BasaltCommentLexer(BasaltTokens.LINE_COMMENT), "// @see Vec2.len2"))
    }

    // 块注释：单独一行的 //* 到单独一行的 *//，能嵌套；后面跟了字的 //* 是行注释；块里正文行首的块标签标出
    @Test
    fun `块注释`() {
        assertEquals(
            "IDENTIFIER 'x'\nBLOCK_COMMENT '//*\n外\n  //*\n里\n  *//\n*//'\nIDENTIFIER 'y'\nLINE_COMMENT '//* 行注释'",
            dump(BasaltLexer(), "x\n  //*\n外\n  //*\n里\n  *//\n*//\ny //* 行注释"),
        )
        assertEquals(
            "BLOCK_COMMENT '//*\n说明\n'\nDOC_TAG '@param'\nBLOCK_COMMENT ' '\nDOC_TAG_VALUE 'w'\nBLOCK_COMMENT ' 宽\n*//'",
            dump(BasaltCommentLexer(BasaltTokens.BLOCK_COMMENT), "//*\n说明\n@param w 宽\n*//"),
        )
    }

    // 保留关键字以编译器为准（basalt 写的词法器 selfhost/syntax/lexer.bsl 的 keywords 表：.{ .text = "and", .kind = .kw_and }）
    @Test
    fun `关键字和编译器一致`() {
        val lexer = Files.readString(Path.of("../../selfhost/syntax/lexer.bsl"))
        val compiler = Regex("""\.text = "(\w+)", \.kind = \.kw_\w+""").findAll(lexer).map { it.groupValues[1] }.toSortedSet()
        assertEquals(compiler, BasaltTokens.KEYWORDS.toSortedSet())
    }

    private fun rainbow(text: String): String {
        val out = ArrayList<String>()
        RainbowLevels.of(text).forEachIn(0, text.length) { offset, depth -> out.add("${text[offset]}$depth") }
        return out.joinToString(" ")
    }

    @Test
    fun `彩虹括号：按记号配对，字符串和注释里的不算，插值的洞里照样配，配不上的不上色`() {
        assertEquals("(0 [1 ]1 {1 }1 )0 (1 )1", rainbow("f(a[1], \"(\", .{ x }) // (\n${'$'}\"{g(h)}\" )"))
        assertEquals("", rainbow("(]"))
        assertEquals("(0 )0", rainbow("([)]"))
    }

    @Test
    fun `彩虹括号：数学区间的左右括号不一样也是一对`() {
        assertEquals("[0 )0 {0 [1 ]1 }0", rainbow("for i in [0..rest) { xs[i] }"))
        assertEquals("(0 ]0", rainbow("(a..b]"))
        assertEquals("f0 (0 [1 )1 )0".drop(3), rainbow("f([0..n))"))
        assertEquals("", rainbow("[a, b)")) // 没有 .. 的不算区间
    }
}
