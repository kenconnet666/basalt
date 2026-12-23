// 悬停 / 快速文档自己做，不用平台的 LSP 悬停（用户 2026-12-14 要的：同 TS 的悬停，签名里的名字能点；
// 着色、跳转的规则和编辑器里一样，不是悬停自己一套）。平台把服务回的 Markdown 开头的代码块按语言着色当签名，
// 但只有词法的颜色、没有链接（lsp-impl 的 LspDocumentationData）。basalt lsp 在悬停的 Markdown 末尾附上链接引用定义
// （[名字]: 声明的位置 "语义着色的种类 修饰…"，Markdown 里不显示，selfhost/ide/queries.bsl 的 hover_names），这里读出来：
// - 代码块（签名、值的类型的轮廓）先按词法着色，名字再按它的种类、修饰取编辑器语义着色的同一个映射（BasaltSemanticTokens）；
// - 有去处的名字（编辑器里 Ctrl+单击能跳的：类型、函数、参数、字段、枚举成员、模块……）做成链接：点了在弹窗里看它的文档
//   （同 TS，带前进后退），笔形按钮跳到它的声明；指两处的名字、悬停的名字自己不做链接；
// - [basalt.declaration] 是悬停的名字自己的声明：弹窗底下写它在哪个文件、笔形按钮（编辑源码，F4）跳过去。
// 平台自己的 LSP 悬停关掉（BasaltLspClientDescriptor 的 hoverCustomizer），不然弹两份；Ctrl+悬停的简短提示用签名。
package basalt.intellij

import com.intellij.lang.documentation.DocumentationMarkup
import com.intellij.lang.documentation.QuickDocHighlightingHelper
import com.intellij.lang.documentation.QuickDocHighlightingHelper.appendStyledSignatureFragment
import com.intellij.markdown.utils.doc.DocMarkdownToHtmlConverter
import com.intellij.model.Pointer
import com.intellij.openapi.editor.colors.EditorColorsManager
import com.intellij.openapi.editor.colors.EditorColorsScheme
import com.intellij.openapi.editor.colors.TextAttributesKey
import com.intellij.openapi.editor.markup.TextAttributes
import com.intellij.openapi.fileEditor.FileDocumentManager
import com.intellij.openapi.fileEditor.OpenFileDescriptor
import com.intellij.openapi.project.Project
import com.intellij.openapi.project.guessProjectDir
import com.intellij.openapi.util.TextRange
import com.intellij.openapi.util.io.FileUtil
import com.intellij.openapi.util.text.StringUtil
import com.intellij.openapi.vfs.VfsUtil
import com.intellij.openapi.vfs.VfsUtilCore
import com.intellij.openapi.vfs.VirtualFile
import com.intellij.platform.backend.documentation.DocumentationLinkHandler
import com.intellij.platform.backend.documentation.DocumentationResult
import com.intellij.platform.backend.documentation.DocumentationTarget
import com.intellij.platform.backend.documentation.DocumentationTargetProvider
import com.intellij.platform.backend.documentation.LinkResolveResult
import com.intellij.platform.backend.presentation.TargetPresentation
import com.intellij.pom.Navigatable
import com.intellij.psi.PsiFile
import org.eclipse.lsp4j.Hover
import org.eclipse.lsp4j.HoverParams
import org.eclipse.lsp4j.Position
import org.eclipse.lsp4j.TextDocumentIdentifier
import java.net.URI
import java.nio.file.Path

/** 光标 / 鼠标处的悬停：问 basalt lsp 的 textDocument/hover（同一个文件没改、还在上次的范围里时用上次的） */
class BasaltDocumentationTargetProvider : DocumentationTargetProvider {
    override fun documentationTargets(file: PsiFile, offset: Int): List<DocumentationTarget> {
        val vf = file.virtualFile ?: return emptyList()
        if (vf.fileType != BasaltFileType) return emptyList()
        val project = file.project
        val document = FileDocumentManager.getInstance().getDocument(vf) ?: return emptyList()
        val stamp = document.modificationStamp
        val cached = last?.takeIf { it.path == vf.path && it.stamp == stamp && it.range.containsOffset(offset) }
        val (doc, range) = cached?.let { it.doc to it.range } ?: run {
            val client = BasaltLspIntegrationProvider.client(project) ?: return emptyList()
            val line = document.getLineNumber(offset)
            val params = HoverParams(client.getDocumentIdentifier(vf), Position(line, offset - document.getLineStartOffset(line))) // 列按 UTF-16，同 Java 的字符串
            // 鼠标悬停时可以取消；按快捷键时不能取消、挡着界面：超时和平台自己的 LSP 悬停一样短（LspClientImpl.NOT_CANCELLABLE_REQUEST_TIMEOUT_MS）
            val hover = runCatching { client.sendRequestSync(HOVER_TIMEOUT_MS) { it.textDocumentService.hover(params) } }.getOrNull() ?: return emptyList()
            val doc = BasaltHoverDoc.of(hover) ?: return emptyList()
            val range = hover.range?.let { rangeOf(document, it.start, it.end) } ?: TextRange(offset, offset)
            last = Cached(vf.path, stamp, range, doc)
            doc to range
        }
        val title = range.takeIf { it.length > 0 && it.endOffset <= document.textLength }?.substring(document.text) ?: vf.name
        return listOf(BasaltDocumentationTarget(project, title, doc, null))
    }

    private fun rangeOf(document: com.intellij.openapi.editor.Document, start: Position, end: Position): TextRange? {
        fun offset(p: Position): Int? {
            if (p.line < 0 || p.line >= document.lineCount) return null
            return (document.getLineStartOffset(p.line) + p.character).coerceAtMost(document.getLineEndOffset(p.line))
        }
        val s = offset(start) ?: return null
        val e = offset(end) ?: return null
        return if (s <= e) TextRange(s, e) else null
    }

    private data class Cached(val path: String, val stamp: Long, val range: TextRange, val doc: BasaltHoverDoc)

    private companion object {
        const val HOVER_TIMEOUT_MS = 300

        @Volatile
        var last: Cached? = null
    }
}

/** 点悬停里的名字：链接 basalt-link:名字 → 那个名字的声明处的文档 */
class BasaltDocumentationLinkHandler : DocumentationLinkHandler {
    override fun resolveLink(target: DocumentationTarget, url: String): LinkResolveResult? {
        if (target !is BasaltDocumentationTarget || !url.startsWith(LINK_SCHEME)) return null
        val name = url.removePrefix(LINK_SCHEME)
        val at = target.link(name) ?: return null
        return LinkResolveResult.resolvedTarget(BasaltDocumentationTarget(target.project, name, null, at))
    }
}

/** 一份悬停的文档：doc 是已经问到的（光标处的）；没有时按 at 再问（点链接点到的声明） */
class BasaltDocumentationTarget(
    val project: Project,
    private val title: String,
    doc: BasaltHoverDoc?,
    private val at: BasaltLocation?,
) : DocumentationTarget {
    private val doc: BasaltHoverDoc? by lazy { doc ?: at?.let { hoverAt(project, it) } }

    fun link(name: String): BasaltLocation? = doc?.link(name)

    override fun createPointer(): Pointer<out DocumentationTarget> = Pointer.hardPointer(this)

    override fun computePresentation(): TargetPresentation {
        val builder = TargetPresentation.builder(title).icon(BasaltIcons.FILE)
        val where = doc?.declaration ?: at
        where?.let { describe(project, it) }?.let { builder.locationText(it, BasaltIcons.FILE) }
        return builder.presentation()
    }

    override val navigatable: Navigatable?
        get() = (doc?.declaration ?: at)?.let { loc -> loc.file()?.let { OpenFileDescriptor(project, it, loc.line, loc.column) } }

    override fun computeDocumentationHint(): String? = doc?.let { BasaltDocRenderer.definition(project, it) }

    override fun computeDocumentation(): DocumentationResult? = doc?.let { DocumentationResult.documentation(BasaltDocRenderer.html(project, it)) }

    private companion object {
        const val LINKED_HOVER_TIMEOUT_MS = 2000

        // 点到的声明处问一次悬停（在后台线程：可以等久一点）；那个文件没打开时服务借一个包含它的分析来答
        fun hoverAt(project: Project, at: BasaltLocation): BasaltHoverDoc? {
            val client = BasaltLspIntegrationProvider.client(project) ?: return null
            val params = HoverParams(TextDocumentIdentifier(at.uri), Position(at.line, at.column))
            val hover = runCatching { client.sendRequestSync(LINKED_HOVER_TIMEOUT_MS) { it.textDocumentService.hover(params) } }.getOrNull() ?: return null
            return BasaltHoverDoc.of(hover)
        }

        // 弹窗底下写的位置：项目里的写相对路径，别处的（工具链的 std）写到用户目录的路径；加上行号
        fun describe(project: Project, at: BasaltLocation): String? {
            val file = at.file() ?: return null
            val base = project.guessProjectDir()
            val path = base?.let { VfsUtilCore.getRelativePath(file, it) } ?: FileUtil.getLocationRelativeToUserHome(file.presentableUrl)
            return "$path:${at.line + 1}"
        }
    }
}

/** 一个位置（行、列从 0 数，列按 UTF-16） */
data class BasaltLocation(val uri: String, val line: Int, val column: Int) {
    fun file(): VirtualFile? = runCatching { VfsUtil.findFile(Path.of(URI(uri)), true) }.getOrNull()

    companion object {
        /** file:///…#L行,列（从 1 数，同 VS Code 的文件链接） */
        fun parse(url: String): BasaltLocation? {
            val hash = url.lastIndexOf("#L")
            if (hash < 0) return null
            val (line, column) = url.substring(hash + 2).split(',').map { it.toIntOrNull() ?: return null }.let { if (it.size == 2) it[0] to it[1] else return null }
            return BasaltLocation(url.substring(0, hash), line - 1, column - 1)
        }
    }
}

/** 悬停里的一个名字：声明在哪（null：指两处的），语义着色的种类和修饰（同编辑器的语义着色） */
class BasaltHoverName(val location: BasaltLocation?, val type: String?, val modifiers: List<String>)

/** 服务回的悬停：正文（Markdown）和末尾的链接引用定义（名字 → 去处、种类；[basalt.declaration] 是悬停的名字自己的声明） */
class BasaltHoverDoc(val body: String, val names: Map<String, BasaltHoverName>, val declaration: BasaltLocation?) {
    /** 点得了的：有去处（同编辑器里 Ctrl+单击能跳的）、不是悬停的名字自己 */
    fun link(name: String): BasaltLocation? = names[name]?.location?.takeIf { it != declaration }

    companion object {
        private val DEFINITION = Regex("""^\[([^\]\n]+)]:[ \t]*(\S+)(?:[ \t]+"([^"\n]*)")?[ \t]*$""", RegexOption.MULTILINE)

        fun of(hover: Hover): BasaltHoverDoc? {
            val contents = hover.contents ?: return null
            val markdown = if (contents.isRight) contents.right.value else contents.left.joinToString("\n\n") { if (it.isLeft) it.left else "```${it.right.language}\n${it.right.value}\n```" }
            if (markdown.isBlank()) return null
            val names = LinkedHashMap<String, BasaltHoverName>()
            var declaration: BasaltLocation? = null
            for (m in DEFINITION.findAll(markdown)) {
                val (label, dest, title) = m.destructured
                val loc = BasaltLocation.parse(dest) // <> 是没有去处
                if (label == DECLARATION) {
                    declaration = loc
                    continue
                }
                val words = title.split(' ').filter { it.isNotEmpty() }
                names[label] = BasaltHoverName(loc, words.firstOrNull(), words.drop(1))
            }
            return BasaltHoverDoc(DEFINITION.replace(markdown, "").trimEnd(), names, declaration)
        }

        private const val DECLARATION = "basalt.declaration"
    }
}

/** 悬停的 HTML：开头的代码块是签名（定义区），后面的 Markdown 和代码块是正文；代码块按 basalt 的词法着色，链接到的名字做成链接 */
object BasaltDocRenderer {
    private val FENCE = Regex("""```basalt\n(.*?)\n```""", RegexOption.DOT_MATCHES_ALL)

    fun definition(project: Project, doc: BasaltHoverDoc): String? {
        val m = FENCE.matchAt(doc.body, 0) ?: return null
        return DocumentationMarkup.DEFINITION_START + code(m.groupValues[1], doc) + DocumentationMarkup.DEFINITION_END
    }

    fun html(project: Project, doc: BasaltHoverDoc): String {
        val out = StringBuilder()
        var rest = doc.body
        FENCE.matchAt(rest, 0)?.let { m ->
            out.append(DocumentationMarkup.DEFINITION_START).append(code(m.groupValues[1], doc)).append(DocumentationMarkup.DEFINITION_END)
            rest = rest.substring(m.range.last + 1)
        }
        val content = StringBuilder()
        var from = 0
        for (m in FENCE.findAll(rest)) {
            content.append(markdown(project, rest.substring(from, m.range.first)))
            content.append(QuickDocHighlightingHelper.CODE_BLOCK_PREFIX).append(code(m.groupValues[1], doc)).append(QuickDocHighlightingHelper.CODE_BLOCK_SUFFIX)
            from = m.range.last + 1
        }
        content.append(markdown(project, rest.substring(from)))
        // 服务在签名和文档之间放了 ---：定义区已经和正文分开了，同平台的 LSP 悬停去掉开头的那条线
        val text = content.toString().trim().removePrefix("<hr />").removePrefix("<hr/>").trim()
        if (text.isNotEmpty()) out.append(DocumentationMarkup.CONTENT_START).append(text).append(DocumentationMarkup.CONTENT_END)
        return out.toString()
    }

    private fun markdown(project: Project, text: String): String =
        if (text.isBlank()) "" else DocMarkdownToHtmlConverter.convert(project, text, BasaltLanguage)

    // 一段 basalt 的代码：同编辑器先按词法着色，服务说了种类的名字再按语义着色的同一个映射取颜色；能跳的名字做成 <a>。
    // 文字自己转义（着色的辅助函数原样插入）
    private fun code(text: String, doc: BasaltHoverDoc): String {
        val out = StringBuilder()
        val scheme = EditorColorsManager.getInstance().globalScheme
        val highlighter = BasaltSyntaxHighlighter()
        val lexer = highlighter.highlightingLexer
        lexer.start(text)
        while (true) {
            val type = lexer.tokenType ?: break
            val token = text.substring(lexer.tokenStart, lexer.tokenEnd)
            val escaped = StringUtil.escapeXmlEntities(token)
            if (token.isBlank()) { // 空白原样写：包进带样式的片段里换行就没了（轮廓挤成一行，2026-12-14 沙箱里看到的）
                out.append(escaped)
                lexer.advance()
                continue
            }
            // .red、.x =、#StructField 这样的记号带着点、等号、井号：名字是里面的词
            val name = if (type in NAMES) token.trimStart('.', '#').takeWhile { it.isLetterOrDigit() || it == '_' } else ""
            val info = doc.names[name]
            val semantic = info?.type?.let { BasaltSemanticTokens.getTextAttributesKey(it, info.modifiers) }
            val attrs = attributes(scheme, highlighter.getTokenHighlights(type), semantic)
            // 链接里放带颜色的片段（行内的颜色盖过链接色）：同编辑器，名字照常着色、点了能跳。
            // 平台的 appendStyledLinkFragment 在默认设置下（链接不做语义着色）一律用链接色，2026-12-14 沙箱里看到整行都是蓝的
            val linked = name.isNotEmpty() && doc.link(name) != null
            if (linked) out.append("<a href=\"").append(LINK_SCHEME).append(name).append("\">")
            out.appendStyledSignatureFragment(escaped, attrs)
            if (linked) out.append("</a>")
            lexer.advance()
        }
        return out.toString()
    }

    // 同编辑器：词法给的几个键按顺序叠起来，语义着色的键叠在上面；还没有前景色的用编辑器的默认文字色。
    // 不补的话这些字在文档弹窗里用它定义区自己的默认色（2026-12-14 沙箱里：枚举成员在编辑器里是白的、悬停里是金的）
    private fun attributes(scheme: EditorColorsScheme, lexical: Array<TextAttributesKey>, semantic: TextAttributesKey?): TextAttributes {
        var attrs = TextAttributes()
        for (key in lexical) scheme.getAttributes(key)?.let { attrs = TextAttributes.merge(attrs, it) }
        semantic?.let { key -> scheme.getAttributes(key)?.let { attrs = TextAttributes.merge(attrs, it) } }
        if (attrs.foregroundColor == null) attrs = attrs.clone().apply { foregroundColor = scheme.defaultForeground }
        return attrs
    }

    private val NAMES = setOf(
        BasaltTokens.IDENTIFIER, BasaltTokens.TYPE_NAME, BasaltTokens.FUNCTION_CALL, BasaltTokens.FUNCTION_DECLARATION,
        BasaltTokens.ENUM_LITERAL, BasaltTokens.FIELD_INIT, BasaltTokens.BUILTIN,
    )
}

private const val LINK_SCHEME = "basalt-link:"
