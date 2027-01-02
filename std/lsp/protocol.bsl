//*
生成的（tools/gen/lsp.py，别手改）：LSP 3.18.0 的协议类型，取自 microsoft/vscode-languageserver-node 的 protocol/metaModel.json。
读写用 json 的 lsp.json_options（case = .camel、enums = .numbers、omit_null）；联合的 json_parse 按顺序试变体，读的时候用 Arena。
*//

import std.core.collections.{ArrayHashMap};
import std.core.json;

// A set of predefined token types. This set is not fixed
// an clients can specify additional token types via the
// corresponding client capabilities.
pub const SemanticTokenTypes = struct {
    pub const namespace: []const u8 = "namespace";
    // Represents a generic type. Acts as a fallback for types which can't be mapped to
    // a specific type like class or enum.
    pub const type_: []const u8 = "type";
    pub const class: []const u8 = "class";
    pub const enum_: []const u8 = "enum";
    pub const interface_: []const u8 = "interface";
    pub const struct_: []const u8 = "struct";
    pub const type_parameter: []const u8 = "typeParameter";
    pub const parameter: []const u8 = "parameter";
    pub const variable: []const u8 = "variable";
    pub const property: []const u8 = "property";
    pub const enum_member: []const u8 = "enumMember";
    pub const event: []const u8 = "event";
    pub const function: []const u8 = "function";
    pub const method: []const u8 = "method";
    pub const macro: []const u8 = "macro";
    pub const keyword: []const u8 = "keyword";
    pub const modifier: []const u8 = "modifier";
    pub const comment: []const u8 = "comment";
    pub const string: []const u8 = "string";
    pub const number: []const u8 = "number";
    pub const regexp: []const u8 = "regexp";
    pub const operator: []const u8 = "operator";
    pub const decorator: []const u8 = "decorator";
    pub const label: []const u8 = "label";
};

// A set of predefined token modifiers. This set is not fixed
// an clients can specify additional token types via the
// corresponding client capabilities.
pub const SemanticTokenModifiers = struct {
    pub const declaration: []const u8 = "declaration";
    pub const definition: []const u8 = "definition";
    pub const readonly: []const u8 = "readonly";
    pub const static: []const u8 = "static";
    pub const deprecated: []const u8 = "deprecated";
    pub const abstract: []const u8 = "abstract";
    pub const async: []const u8 = "async";
    pub const modification: []const u8 = "modification";
    pub const documentation: []const u8 = "documentation";
    pub const default_library: []const u8 = "defaultLibrary";
};

// The document diagnostic report kinds.
pub const DocumentDiagnosticReportKind = struct {
    // A diagnostic report with a full
    // set of problems.
    pub const full: []const u8 = "full";
    // A report indicating that the last
    // returned report is still accurate.
    pub const unchanged: []const u8 = "unchanged";
};

// Predefined error codes.
pub const ErrorCodes = struct {
    pub const parse_error: i32 = -32700;
    pub const invalid_request: i32 = -32600;
    pub const method_not_found: i32 = -32601;
    pub const invalid_params: i32 = -32602;
    pub const internal_error: i32 = -32603;
    // Error code indicating that a server received a notification or
    // request before the server has received the `initialize` request.
    pub const server_not_initialized: i32 = -32002;
    pub const unknown_error_code: i32 = -32001;
};

pub const LspErrorCodes = struct {
    // A request failed but it was syntactically correct, e.g the
    // method name was known and the parameters were valid. The error
    // message should contain human readable information about why
    pub const request_failed: i32 = -32803;
    // The server cancelled the request. This error code should
    // only be used for requests that explicitly support being
    // server cancellable.
    pub const server_cancelled: i32 = -32802;
    // The server detected that the content of a document got
    // modified outside normal conditions. A server should
    // NOT send this error code if it detects a content change
    pub const content_modified: i32 = -32801;
    // The client has canceled a request and a server has detected
    // the cancel.
    pub const request_cancelled: i32 = -32800;
};

// A set of predefined range kinds.
pub const FoldingRangeKind = struct {
    // Folding range for a comment
    pub const comment: []const u8 = "comment";
    // Folding range for an import or include
    pub const imports: []const u8 = "imports";
    // Folding range for a region (e.g. `#region`)
    pub const region: []const u8 = "region";
};

// A symbol kind.
pub const SymbolKind = enum(u32) {
    file = 1,
    module = 2,
    namespace = 3,
    package = 4,
    class = 5,
    method = 6,
    property = 7,
    field = 8,
    constructor = 9,
    enum_ = 10,
    interface_ = 11,
    function = 12,
    variable = 13,
    constant = 14,
    string = 15,
    number = 16,
    boolean = 17,
    array = 18,
    object = 19,
    key = 20,
    null_ = 21,
    enum_member = 22,
    struct_ = 23,
    event = 24,
    operator = 25,
    type_parameter = 26,
    @json.Other other = 4294967295
};

// Symbol tags are extra annotations that tweak the rendering of a symbol.
pub const SymbolTag = enum(u32) {
    // Render a symbol as obsolete, usually using a strike-out.
    deprecated = 1,
    @json.Other other = 4294967295
};

// Moniker uniqueness level to define scope of the moniker.
pub const UniquenessLevel = struct {
    // The moniker is only unique inside a document
    pub const document: []const u8 = "document";
    // The moniker is unique inside a project for which a dump got created
    pub const project: []const u8 = "project";
    // The moniker is unique inside the group to which a project belongs
    pub const group: []const u8 = "group";
    // The moniker is unique inside the moniker scheme.
    pub const scheme: []const u8 = "scheme";
    // The moniker is globally unique
    pub const global: []const u8 = "global";
};

// The moniker kind.
pub const MonikerKind = struct {
    // The moniker represent a symbol that is imported into a project
    pub const import_: []const u8 = "import";
    // The moniker represents a symbol that is exported from a project
    pub const export_: []const u8 = "export";
    // The moniker represents a symbol that is local to a project (e.g. a local
    // variable of a function, a class not visible outside the project, ...)
    pub const local: []const u8 = "local";
};

// Inlay hint kinds.
pub const InlayHintKind = enum(u32) {
    // An inlay hint that for a type annotation.
    type_ = 1,
    // An inlay hint that is for a parameter.
    parameter = 2,
    @json.Other other = 4294967295
};

// The message type
pub const MessageType = enum(u32) {
    // An error message.
    error_ = 1,
    // A warning message.
    warning = 2,
    // An information message.
    info = 3,
    // A log message.
    log = 4,
    // A debug message.
    debug = 5,
    @json.Other other = 4294967295
};

// Defines how the host (editor) should sync
// document changes to the language server.
pub const TextDocumentSyncKind = enum(u32) {
    // Documents should not be synced at all.
    none = 0,
    // Documents are synced by always sending the full content
    // of the document.
    full = 1,
    // Documents are synced by sending the full content on open.
    // After that only incremental updates to the document are
    // send.
    incremental = 2,
    @json.Other other = 4294967295
};

// Represents reasons why a text document is saved.
pub const TextDocumentSaveReason = enum(u32) {
    // Manually triggered, e.g. by the user pressing save, by starting debugging,
    // or by an API call.
    manual = 1,
    // Automatic after a delay.
    after_delay = 2,
    // When the editor lost focus.
    focus_out = 3,
    @json.Other other = 4294967295
};

// The kind of a completion entry.
pub const CompletionItemKind = enum(u32) {
    text = 1,
    method = 2,
    function = 3,
    constructor = 4,
    field = 5,
    variable = 6,
    class = 7,
    interface_ = 8,
    module = 9,
    property = 10,
    unit = 11,
    value = 12,
    enum_ = 13,
    keyword = 14,
    snippet = 15,
    color = 16,
    file = 17,
    reference = 18,
    folder = 19,
    enum_member = 20,
    constant = 21,
    struct_ = 22,
    event = 23,
    operator = 24,
    type_parameter = 25,
    @json.Other other = 4294967295
};

// Completion item tags are extra annotations that tweak the rendering of a completion
// item.
pub const CompletionItemTag = enum(u32) {
    // Render a completion as obsolete, usually using a strike-out.
    deprecated = 1,
    @json.Other other = 4294967295
};

// Defines whether the insert text in a completion item should be interpreted as
// plain text or a snippet.
pub const InsertTextFormat = enum(u32) {
    // The primary text to be inserted is treated as a plain string.
    plain_text = 1,
    // The primary text to be inserted is treated as a snippet.
    snippet = 2,
    @json.Other other = 4294967295
};

// How whitespace and indentation is handled during completion
// item insertion.
pub const InsertTextMode = enum(u32) {
    // The insertion or replace strings is taken as it is. If the
    // value is multi line the lines below the cursor will be
    // inserted using the indentation defined in the string value.
    as_is = 1,
    // The editor adjusts leading whitespace of new lines so that
    // they match the indentation up to the cursor of the line for
    // which the item is accepted.
    adjust_indentation = 2,
    @json.Other other = 4294967295
};

// A document highlight kind.
pub const DocumentHighlightKind = enum(u32) {
    // A textual occurrence.
    text = 1,
    // Read-access of a symbol, like reading a variable.
    read = 2,
    // Write-access of a symbol, like writing to a variable.
    write = 3,
    @json.Other other = 4294967295
};

// A set of predefined code action kinds
pub const CodeActionKind = struct {
    // Empty kind.
    pub const empty: []const u8 = "";
    // Base kind for quickfix actions: 'quickfix'
    pub const quick_fix: []const u8 = "quickfix";
    // Base kind for refactoring actions: 'refactor'
    pub const refactor: []const u8 = "refactor";
    // Base kind for refactoring extraction actions: 'refactor.extract'
    pub const refactor_extract: []const u8 = "refactor.extract";
    // Base kind for refactoring inline actions: 'refactor.inline'
    pub const refactor_inline: []const u8 = "refactor.inline";
    // Base kind for refactoring move actions: `refactor.move`
    pub const refactor_move: []const u8 = "refactor.move";
    // Base kind for refactoring rewrite actions: 'refactor.rewrite'
    pub const refactor_rewrite: []const u8 = "refactor.rewrite";
    // Base kind for source actions: `source`
    pub const source: []const u8 = "source";
    // Base kind for an organize imports source action: `source.organizeImports`
    pub const source_organize_imports: []const u8 = "source.organizeImports";
    // Base kind for auto-fix source actions: `source.fixAll`.
    pub const source_fix_all: []const u8 = "source.fixAll";
    // Base kind for all code actions applying to the entire notebook's scope. CodeActionKinds using
    // this should always begin with `notebook.`
    pub const notebook: []const u8 = "notebook";
};

// Code action tags are extra annotations that tweak the behavior of a code action.
pub const CodeActionTag = enum(u32) {
    // Marks the code action as LLM-generated.
    llm_generated = 1,
    @json.Other other = 4294967295
};

pub const TraceValue = struct {
    // Turn tracing off.
    pub const off: []const u8 = "off";
    // Trace messages only.
    pub const messages: []const u8 = "messages";
    // Verbose message tracing.
    pub const verbose: []const u8 = "verbose";
};

// Describes the content type that a client supports in various
// result literals like `Hover`, `ParameterInfo` or `CompletionItem`.
pub const MarkupKind = struct {
    // Plain text is supported as a content format
    pub const plain_text: []const u8 = "plaintext";
    // Markdown is supported as a content format
    pub const markdown: []const u8 = "markdown";
};

// Predefined Language kinds
pub const LanguageKind = struct {
    pub const abap: []const u8 = "abap";
    pub const windows_bat: []const u8 = "bat";
    pub const bib_te_x: []const u8 = "bibtex";
    pub const clojure: []const u8 = "clojure";
    pub const coffeescript: []const u8 = "coffeescript";
    pub const c: []const u8 = "c";
    pub const cpp: []const u8 = "cpp";
    pub const c_sharp: []const u8 = "csharp";
    pub const css: []const u8 = "css";
    pub const d: []const u8 = "d";
    pub const delphi: []const u8 = "pascal";
    pub const diff: []const u8 = "diff";
    pub const dart: []const u8 = "dart";
    pub const dockerfile: []const u8 = "dockerfile";
    pub const elixir: []const u8 = "elixir";
    pub const erlang: []const u8 = "erlang";
    pub const f_sharp: []const u8 = "fsharp";
    pub const git_commit: []const u8 = "git-commit";
    pub const git_rebase: []const u8 = "git-rebase";
    pub const go: []const u8 = "go";
    pub const groovy: []const u8 = "groovy";
    pub const handlebars: []const u8 = "handlebars";
    pub const haskell: []const u8 = "haskell";
    pub const html: []const u8 = "html";
    pub const ini: []const u8 = "ini";
    pub const java: []const u8 = "java";
    pub const java_script: []const u8 = "javascript";
    pub const java_script_react: []const u8 = "javascriptreact";
    pub const json: []const u8 = "json";
    pub const la_te_x: []const u8 = "latex";
    pub const less: []const u8 = "less";
    pub const lua: []const u8 = "lua";
    pub const makefile: []const u8 = "makefile";
    pub const markdown: []const u8 = "markdown";
    pub const objective_c: []const u8 = "objective-c";
    pub const objective_cpp: []const u8 = "objective-cpp";
    pub const pascal: []const u8 = "pascal";
    pub const perl: []const u8 = "perl";
    pub const perl6: []const u8 = "perl6";
    pub const php: []const u8 = "php";
    pub const plaintext: []const u8 = "plaintext";
    pub const powershell: []const u8 = "powershell";
    pub const pug: []const u8 = "jade";
    pub const python: []const u8 = "python";
    pub const r: []const u8 = "r";
    pub const razor: []const u8 = "razor";
    pub const ruby: []const u8 = "ruby";
    pub const rust: []const u8 = "rust";
    pub const scss: []const u8 = "scss";
    pub const sass: []const u8 = "sass";
    pub const scala: []const u8 = "scala";
    pub const shader_lab: []const u8 = "shaderlab";
    pub const shell_script: []const u8 = "shellscript";
    pub const sql: []const u8 = "sql";
    pub const swift: []const u8 = "swift";
    pub const type_script: []const u8 = "typescript";
    pub const type_script_react: []const u8 = "typescriptreact";
    pub const te_x: []const u8 = "tex";
    pub const visual_basic: []const u8 = "vb";
    pub const xml: []const u8 = "xml";
    pub const xsl: []const u8 = "xsl";
    pub const yaml: []const u8 = "yaml";
};

// Describes how an {@link InlineCompletionItemProvider inline completion provider} was triggered.
pub const InlineCompletionTriggerKind = enum(u32) {
    // Completion was triggered explicitly by a user gesture.
    invoked = 1,
    // Completion was triggered automatically while editing.
    automatic = 2,
    @json.Other other = 4294967295
};

// A set of predefined position encoding kinds.
pub const PositionEncodingKind = struct {
    // Character offsets count UTF-8 code units (e.g. bytes).
    pub const utf8: []const u8 = "utf-8";
    // Character offsets count UTF-16 code units.
    pub const utf16: []const u8 = "utf-16";
    // Character offsets count UTF-32 code units.
    pub const utf32: []const u8 = "utf-32";
};

// The file event type
pub const FileChangeType = enum(u32) {
    // The file got created.
    created = 1,
    // The file got changed.
    changed = 2,
    // The file got deleted.
    deleted = 3,
    @json.Other other = 4294967295
};

pub const WatchKind = struct {
    // Interested in create events.
    pub const create: u32 = 1;
    // Interested in change events
    pub const change: u32 = 2;
    // Interested in delete events
    pub const delete: u32 = 4;
};

// The diagnostic's severity.
pub const DiagnosticSeverity = enum(u32) {
    // Reports an error.
    error_ = 1,
    // Reports a warning.
    warning = 2,
    // Reports an information.
    information = 3,
    // Reports a hint.
    hint = 4,
    @json.Other other = 4294967295
};

// The diagnostic tags.
pub const DiagnosticTag = enum(u32) {
    // Unused or unnecessary code.
    unnecessary = 1,
    // Deprecated or obsolete code.
    deprecated = 2,
    @json.Other other = 4294967295
};

// How a completion was triggered
pub const CompletionTriggerKind = enum(u32) {
    // Completion was triggered by typing an identifier (24x7 code
    // complete), manual invocation (e.g Ctrl+Space) or via API.
    invoked = 1,
    // Completion was triggered by a trigger character specified by
    // the `triggerCharacters` properties of the `CompletionRegistrationOptions`.
    trigger_character = 2,
    // Completion was re-triggered as current completion list is incomplete
    trigger_for_incomplete_completions = 3,
    @json.Other other = 4294967295
};

// Defines how values from a set of defaults and an individual item will be
// merged.
pub const ApplyKind = enum(u32) {
    // The value from the individual item (if provided and not `null`) will be
    // used instead of the default.
    replace = 1,
    // The value from the item will be merged with the default.
    merge = 2,
    @json.Other other = 4294967295
};

// How a signature help was triggered.
pub const SignatureHelpTriggerKind = enum(u32) {
    // Signature help was invoked manually by the user or by a command.
    invoked = 1,
    // Signature help was triggered by a trigger character.
    trigger_character = 2,
    // Signature help was triggered by the cursor moving or by the document content changing.
    content_change = 3,
    @json.Other other = 4294967295
};

// The reason why code actions were requested.
pub const CodeActionTriggerKind = enum(u32) {
    // Code actions were explicitly requested by the user or by an extension.
    invoked = 1,
    // Code actions were requested automatically.
    automatic = 2,
    @json.Other other = 4294967295
};

// A pattern kind describing if a glob pattern matches a file a folder or
// both.
pub const FileOperationPatternKind = struct {
    // The pattern matches a file only.
    pub const file: []const u8 = "file";
    // The pattern matches a folder only.
    pub const folder: []const u8 = "folder";
};

// A notebook cell kind.
pub const NotebookCellKind = enum(u32) {
    // A markup-cell is formatted source that is used for display.
    markup = 1,
    // A code-cell is source code.
    code = 2,
    @json.Other other = 4294967295
};

pub const ResourceOperationKind = struct {
    // Supports creating new files and folders.
    pub const create: []const u8 = "create";
    // Supports renaming existing files and folders.
    pub const rename: []const u8 = "rename";
    // Supports deleting existing files and folders.
    pub const delete: []const u8 = "delete";
};

pub const FailureHandlingKind = struct {
    // Applying the workspace change is simply aborted if one of the changes provided
    // fails. All operations executed before the failing operation stay executed.
    pub const abort: []const u8 = "abort";
    // All operations are executed transactional. That means they either all
    // succeed or no changes at all are applied to the workspace.
    pub const transactional: []const u8 = "transactional";
    // If the workspace edit contains only textual file changes they are executed transactional.
    // If resource changes (create, rename or delete file) are part of the change the failure
    // handling strategy is abort.
    pub const text_only_transactional: []const u8 = "textOnlyTransactional";
    // The client tries to undo the operations already executed. But there is no
    // guarantee that this is succeeding.
    pub const undo: []const u8 = "undo";
};

pub const PrepareSupportDefaultBehavior = enum(u32) {
    // The client's default behavior is to select the identifier
    // according the to language's syntax rule.
    identifier = 1,
    @json.Other other = 4294967295
};

pub const TokenFormat = struct {
    pub const relative: []const u8 = "relative";
};

// The definition of a symbol represented as one or many {@link Location locations}.
// For most programming languages there is only one location at which a symbol is
// defined.

// Information about where a symbol is defined.
pub const DefinitionLink = LocationLink;

// LSP arrays.
pub const LspArray = json.Value;

// The LSP any type.
// Please note that strictly speaking a property with the value `undefined`
// can't be converted into JSON preserving the property name. However for
pub const LspAny = json.Value;

// The declaration of a symbol representation as one or many {@link Location locations}.

// Information about where a symbol is declared.
pub const DeclarationLink = LocationLink;

// Inline value information can be provided by different means:
// - directly as a text value (class InlineValueText).
// - as a name to use for a variable lookup (class InlineValueVariableLookup)

// The result of a document diagnostic pull request. A report can
// either be a full report containing all diagnostics for the
// requested document or an unchanged report indicating that nothing

// The document diagnostic report used when reporting partial result.

// An identifier to refer to a change annotation stored with a workspace edit.
pub const ChangeAnnotationIdentifier = []const u8;

// A workspace diagnostic document report.

// A document selector is the combination of one or many document filters.
pub const DocumentSelector = []const DocumentFilter;

// An event describing a change to a text document. If only a text is provided
// it is considered to be the full content of the document.

// MarkedString can be used to render human readable text. It is either a markdown string
// or a code-block that provides a language and a code snippet. The language identifier
// is semantically equal to the optional language identifier in fenced code blocks in GitHub

// LSP object definition.
pub const LspObject = json.Value;

// A document filter describes a top level text document or
// a notebook cell document.

// The glob pattern. Either a string pattern or a relative pattern.

// A notebook document filter denotes a notebook document by
// different properties. The properties will be match
// against the notebook's URI (same as with documents)

// A document filter denotes a document by different properties like
// the {@link TextDocument.languageId language}, the {@link Uri.scheme scheme} of
// its resource, or a glob-pattern that is applied to the {@link TextDocument.fileName path}.

// The glob pattern to watch relative to the base path. Glob patterns can have the following syntax:
// - `*` to match zero or more characters in a path segment
// - `?` to match on one character in a path segment
pub const Pattern = []const u8;

pub const RegularExpressionEngineKind = []const u8;

pub const ImplementationParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
};

// Represents a location inside a resource, such as a line
// inside a text file.
@derive(.eq)
pub const Location = struct {
    uri: []const u8,
    range: Range,
};

pub const ImplementationRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

pub const TypeDefinitionParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
};

pub const TypeDefinitionRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

// A workspace folder inside a client.
pub const WorkspaceFolder = struct {
    // The associated URI for this workspace folder.
    uri: []const u8,
    // The name of the workspace folder. Used to refer to this
    // workspace folder in the user interface.
    name: []const u8,
};

// The parameters of a `workspace/didChangeWorkspaceFolders` notification.
pub const DidChangeWorkspaceFoldersParams = struct {
    // The actual workspace folder change event.
    event: WorkspaceFoldersChangeEvent,
};

// The parameters of a configuration request.
pub const ConfigurationParams = struct {
    items: []const ConfigurationItem,
};

// Parameters for a {@link DocumentColorRequest}.
pub const DocumentColorParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The text document.
    text_document: TextDocumentIdentifier,
};

// Represents a color range from a document.
pub const ColorInformation = struct {
    // The range in the document where this color appears.
    range: Range,
    // The actual color value for this color range.
    color: Color,
};

pub const DocumentColorRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

// Parameters for a {@link ColorPresentationRequest}.
pub const ColorPresentationParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The text document.
    text_document: TextDocumentIdentifier,
    // The color to request presentations for.
    color: Color,
    // The range where the color would be inserted. Serves as a context.
    range: Range,
};

pub const ColorPresentation = struct {
    // The label of this color presentation. It will be shown on the color
    // picker header. By default this is also the text that is inserted when selecting
    // this color presentation.
    label: []const u8,
    // An {@link TextEdit edit} which is applied to a document when selecting
    // this presentation for the color.  When `falsy` the {@link ColorPresentation.label label}
    // is used.
    text_edit: ?TextEdit = null,
    // An optional array of additional {@link TextEdit text edits} that are applied when
    // selecting this color presentation. Edits must not overlap with the main {@link ColorPresentation.textEdit edit} nor with themselves.
    additional_text_edits: ?[]const TextEdit = null,
};

// Parameters for a {@link FoldingRangeRequest}.
pub const FoldingRangeParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The text document.
    text_document: TextDocumentIdentifier,
};

// Represents a folding range. To be valid, start and end line must be bigger than zero and smaller
// than the number of lines in the document. Clients are free to ignore invalid ranges.
pub const FoldingRange = struct {
    // The zero-based start line of the range to fold. The folded area starts after the line's last character.
    // To be valid, the end must be zero or larger and smaller than the number of lines in the document.
    start_line: u32,
    // The zero-based character offset from where the folded range starts. If not defined, defaults to the length of the start line.
    start_character: ?u32 = null,
    // The zero-based end line of the range to fold. The folded area ends with the line's last character.
    // To be valid, the end must be zero or larger and smaller than the number of lines in the document.
    end_line: u32,
    // The zero-based character offset before the folded range ends. If not defined, defaults to the length of the end line.
    end_character: ?u32 = null,
    // Describes the kind of the folding range such as 'comment' or 'region'. The kind
    // is used to categorize folding ranges and used by commands like 'Fold all comments'.
    // See {@link FoldingRangeKind} for an enumeration of standardized kinds.
    kind: ?[]const u8 = null,
    // The text that the client should show when the specified range is
    // collapsed. If not defined or not supported by the client, a default
    // will be chosen by the client.
    collapsed_text: ?[]const u8 = null,
};

pub const FoldingRangeRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

pub const DeclarationParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
};

pub const DeclarationRegistrationOptions = struct {
    work_done_progress: ?bool = null,
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

// A parameter literal used in selection range requests.
pub const SelectionRangeParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The text document.
    text_document: TextDocumentIdentifier,
    // The positions inside the text document.
    positions: []const Position,
};

// A selection range represents a part of a selection hierarchy. A selection range
// may have a parent selection range that contains it.
pub const SelectionRange = struct {
    // The {@link Range range} of this selection range.
    range: Range,
    // The parent selection range containing this range. Therefore `parent.range` must contain `this.range`.
    parent: ?*const SelectionRange = null,
};

pub const SelectionRangeRegistrationOptions = struct {
    work_done_progress: ?bool = null,
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

pub const WorkDoneProgressCreateParams = struct {
    // The token to be used to report progress.
    token: ProgressToken,
};

pub const WorkDoneProgressCancelParams = struct {
    // The token to be used to report progress.
    token: ProgressToken,
};

// The parameter of a `textDocument/prepareCallHierarchy` request.
pub const CallHierarchyPrepareParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
};

// Represents programming constructs like functions or constructors in the context
// of call hierarchy.
pub const CallHierarchyItem = struct {
    // The name of this item.
    name: []const u8,
    // The kind of this item.
    kind: SymbolKind,
    // Tags for this item.
    tags: ?[]const SymbolTag = null,
    // More detail for this item, e.g. the signature of a function.
    detail: ?[]const u8 = null,
    // The resource identifier of this item.
    uri: []const u8,
    // The range enclosing this symbol not including leading/trailing whitespace but everything else, e.g. comments and code.
    range: Range,
    // The range that should be selected and revealed when this symbol is being picked, e.g. the name of a function.
    // Must be contained by the {@link CallHierarchyItem.range `range`}.
    selection_range: Range,
    // A data entry field that is preserved between a call hierarchy prepare and
    // incoming calls or outgoing calls requests.
    data: ?json.Value = null,
};

// Call hierarchy options used during static or dynamic registration.
pub const CallHierarchyRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

// The parameter of a `callHierarchy/incomingCalls` request.
pub const CallHierarchyIncomingCallsParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    item: CallHierarchyItem,
};

// Represents an incoming call, e.g. a caller of a method or constructor.
pub const CallHierarchyIncomingCall = struct {
    // The item that makes the call.
    from: CallHierarchyItem,
    // The ranges at which the calls appear. This is relative to the caller
    // denoted by {@link CallHierarchyIncomingCall.from `this.from`}.
    from_ranges: []const Range,
};

// The parameter of a `callHierarchy/outgoingCalls` request.
pub const CallHierarchyOutgoingCallsParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    item: CallHierarchyItem,
};

// Represents an outgoing call, e.g. calling a getter from a method or a method from a constructor etc.
pub const CallHierarchyOutgoingCall = struct {
    // The item that is called.
    to: CallHierarchyItem,
    // The range at which this item is called. This is the range relative to the caller, e.g the item
    // passed to {@link CallHierarchyItemProvider.provideCallHierarchyOutgoingCalls `provideCallHierarchyOutgoingCalls`}
    // and not {@link CallHierarchyOutgoingCall.to `this.to`}.
    from_ranges: []const Range,
};

pub const SemanticTokensParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The text document.
    text_document: TextDocumentIdentifier,
};

pub const SemanticTokens = struct {
    // An optional result id. If provided and clients support delta updating
    // the client will include the result id in the next semantic token request.
    // A server can then instead of computing all semantic tokens again simply
    result_id: ?[]const u8 = null,
    // The actual tokens.
    data: []const u32,
};

pub const SemanticTokensPartialResult = struct {
    data: []const u32,
};

pub const SemanticTokensRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // The legend used by the server
    legend: SemanticTokensLegend,
    // Server supports providing semantic tokens for a specific range
    // of a document.
    range: ?SemanticTokensRegistrationOptionsRange = null,
    // Server supports providing semantic tokens for a full document.
    full: ?SemanticTokensRegistrationOptionsFull = null,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

pub const SemanticTokensDeltaParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The text document.
    text_document: TextDocumentIdentifier,
    // The result id of a previous response. The result Id can either point to a full response
    // or a delta response depending on what was received last.
    previous_result_id: []const u8,
};

pub const SemanticTokensDelta = struct {
    result_id: ?[]const u8 = null,
    // The semantic token edits to transform a previous result into a new result.
    edits: []const SemanticTokensEdit,
};

pub const SemanticTokensDeltaPartialResult = struct {
    edits: []const SemanticTokensEdit,
};

pub const SemanticTokensRangeParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The text document.
    text_document: TextDocumentIdentifier,
    // The range the semantic tokens are requested for.
    range: Range,
};

// Params to show a resource in the UI.
pub const ShowDocumentParams = struct {
    // The uri to show.
    uri: []const u8,
    // Indicates to show the resource in an external program.
    // To show, for example, `https://code.visualstudio.com/`
    // in the default WEB browser set `external` to `true`.
    external: ?bool = null,
    // An optional property to indicate whether the editor
    // showing the document should take focus or not.
    // Clients might ignore this property if an external
    take_focus: ?bool = null,
    // An optional selection range if the document is a text
    // document. Clients might ignore the property if an
    // external program is started or the file is not a text
    selection: ?Range = null,
};

// The result of a showDocument request.
pub const ShowDocumentResult = struct {
    // A boolean indicating if the show was successful.
    success: bool,
};

pub const LinkedEditingRangeParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
};

// The result of a linked editing range request.
pub const LinkedEditingRanges = struct {
    // A list of ranges that can be edited together. The ranges must have
    // identical length and contain identical text content. The ranges cannot overlap.
    ranges: []const Range,
    // An optional word pattern (regular expression) that describes valid contents for
    // the given ranges. If no pattern is provided, the client configuration's word
    // pattern will be used.
    word_pattern: ?[]const u8 = null,
};

pub const LinkedEditingRangeRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

// The parameters sent in notifications/requests for user-initiated creation of
// files.
pub const CreateFilesParams = struct {
    // An array of all files/folders created in this operation.
    files: []const FileCreate,
};

// A workspace edit represents changes to many resources managed in the workspace. The edit
// should either provide `changes` or `documentChanges`. If documentChanges are present
// they are preferred over `changes` if the client can handle versioned document edits.
pub const WorkspaceEdit = struct {
    // Holds changes to existing resources.
    changes: ?ArrayHashMap([]const u8, []const TextEdit) = null,
    // Depending on the client capability `workspace.workspaceEdit.resourceOperations` document changes
    // are either an array of `TextDocumentEdit`s to express changes to n different text documents
    // where each text document edit addresses a specific version of a text document. Or it can contain
    document_changes: ?[]const WorkspaceEditDocumentChangesItem = null,
    // A map of change annotations that can be referenced in `AnnotatedTextEdit`s or create, rename and
    // delete file / folder operations.
    change_annotations: ?ArrayHashMap([]const u8, ChangeAnnotation) = null,
};

// The options to register for file operations.
pub const FileOperationRegistrationOptions = struct {
    // The actual filters.
    filters: []const FileOperationFilter,
};

// The parameters sent in notifications/requests for user-initiated renames of
// files.
pub const RenameFilesParams = struct {
    // An array of all files/folders renamed in this operation. When a folder is renamed, only
    // the folder will be included, and not its children.
    files: []const FileRename,
};

// The parameters sent in notifications/requests for user-initiated deletes of
// files.
pub const DeleteFilesParams = struct {
    // An array of all files/folders deleted in this operation.
    files: []const FileDelete,
};

pub const MonikerParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
};

// Moniker definition to match LSIF 0.5 moniker definition.
pub const Moniker = struct {
    // The scheme of the moniker. For example tsc or .Net
    scheme: []const u8,
    // The identifier of the moniker. The value is opaque in LSIF however
    // schema owners are allowed to define the structure if they want.
    identifier: []const u8,
    // The scope in which the moniker is unique
    unique: []const u8,
    // The moniker kind if known.
    kind: ?[]const u8 = null,
};

pub const MonikerRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
};

// The parameter of a `textDocument/prepareTypeHierarchy` request.
pub const TypeHierarchyPrepareParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
};

pub const TypeHierarchyItem = struct {
    // The name of this item.
    name: []const u8,
    // The kind of this item.
    kind: SymbolKind,
    // Tags for this item.
    tags: ?[]const SymbolTag = null,
    // More detail for this item, e.g. the signature of a function.
    detail: ?[]const u8 = null,
    // The resource identifier of this item.
    uri: []const u8,
    // The range enclosing this symbol not including leading/trailing whitespace
    // but everything else, e.g. comments and code.
    range: Range,
    // The range that should be selected and revealed when this symbol is being
    // picked, e.g. the name of a function. Must be contained by the
    // {@link TypeHierarchyItem.range `range`}.
    selection_range: Range,
    // A data entry field that is preserved between a type hierarchy prepare and
    // supertypes or subtypes requests. It could also be used to identify the
    // type hierarchy in the server, helping improve the performance on
    data: ?json.Value = null,
};

// Type hierarchy options used during static or dynamic registration.
pub const TypeHierarchyRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

// The parameter of a `typeHierarchy/supertypes` request.
pub const TypeHierarchySupertypesParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    item: TypeHierarchyItem,
};

// The parameter of a `typeHierarchy/subtypes` request.
pub const TypeHierarchySubtypesParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    item: TypeHierarchyItem,
};

// A parameter literal used in inline value requests.
pub const InlineValueParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The text document.
    text_document: TextDocumentIdentifier,
    // The document range for which inline values information will be returned.
    range: Range,
    // Additional information about the context in which inline values information was
    // requested.
    context: InlineValueContext,
};

// Inline value options used during static or dynamic registration.
pub const InlineValueRegistrationOptions = struct {
    work_done_progress: ?bool = null,
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

// A parameter literal used in inlay hint requests.
pub const InlayHintParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The text document.
    text_document: TextDocumentIdentifier,
    // The document range for which inlay hints should be computed.
    range: Range,
};

// Inlay hint information.
pub const InlayHint = struct {
    // The position of this hint.
    position: Position,
    // The label of this hint. A human readable string or an array of
    // InlayHintLabelPart label parts.
    label: InlayHintLabel,
    // The kind of this hint. Can be omitted in which case the client
    // should fall back to a reasonable default.
    kind: ?InlayHintKind = null,
    // Optional text edits that are performed when accepting this inlay hint.
    text_edits: ?[]const TextEdit = null,
    // The tooltip text when you hover over this item.
    tooltip: ?InlayHintTooltip = null,
    // Render padding before the hint.
    padding_left: ?bool = null,
    // Render padding after the hint.
    padding_right: ?bool = null,
    // A data entry field that is preserved on an inlay hint between
    // a `textDocument/inlayHint` and a `inlayHint/resolve` request.
    data: ?json.Value = null,
};

// Inlay hint options used during static or dynamic registration.
pub const InlayHintRegistrationOptions = struct {
    work_done_progress: ?bool = null,
    // The server provides support to resolve additional
    // information for an inlay hint item.
    resolve_provider: ?bool = null,
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

// Parameters of the document diagnostic request.
pub const DocumentDiagnosticParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The text document.
    text_document: TextDocumentIdentifier,
    // The additional identifier  provided during registration.
    identifier: ?[]const u8 = null,
    // The result id of a previous response if provided.
    previous_result_id: ?[]const u8 = null,
};

// Cancellation data returned from a diagnostic request.
pub const DiagnosticServerCancellationData = struct {
    retrigger_request: bool,
};

// Diagnostic registration options.
pub const DiagnosticRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // An optional identifier under which the diagnostics are
    // managed by the client.
    identifier: ?[]const u8 = null,
    // Whether the language has inter file dependencies meaning that
    // editing code in one file can result in a different diagnostic
    // set in another file. Inter file dependencies are common for
    inter_file_dependencies: bool,
    // The server provides support for workspace diagnostics as well.
    workspace_diagnostics: bool,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

// Parameters of the workspace diagnostic request.
pub const WorkspaceDiagnosticParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The additional identifier provided during registration.
    identifier: ?[]const u8 = null,
    // The currently known diagnostic reports with their
    // previous result ids.
    previous_result_ids: []const PreviousResultId,
};

// A workspace diagnostic report.
pub const WorkspaceDiagnosticReport = struct {
    items: []const WorkspaceDocumentDiagnosticReport,
};

// A partial result for a workspace diagnostic report.
pub const WorkspaceDiagnosticReportPartialResult = struct {
    items: []const WorkspaceDocumentDiagnosticReport,
};

// The params sent in an open notebook document notification.
pub const DidOpenNotebookDocumentParams = struct {
    // The notebook document that got opened.
    notebook_document: NotebookDocument,
    // The text documents that represent the content
    // of a notebook cell.
    cell_text_documents: []const TextDocumentItem,
};

// Registration options specific to a notebook.
pub const NotebookDocumentSyncRegistrationOptions = struct {
    // The notebooks to be synced
    notebook_selector: []const NotebookDocumentSyncRegistrationOptionsNotebookSelectorItem,
    // Whether save notification should be forwarded to
    // the server. Will only be honored if mode === `notebook`.
    save: ?bool = null,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

// The params sent in a change notebook document notification.
pub const DidChangeNotebookDocumentParams = struct {
    // The notebook document that did change. The version number points
    // to the version after all provided changes have been applied. If
    // only the text document content of a cell changes the notebook version
    notebook_document: VersionedNotebookDocumentIdentifier,
    // The actual changes to the notebook document.
    change: NotebookDocumentChangeEvent,
};

// The params sent in a save notebook document notification.
pub const DidSaveNotebookDocumentParams = struct {
    // The notebook document that got saved.
    notebook_document: NotebookDocumentIdentifier,
};

// The params sent in a close notebook document notification.
pub const DidCloseNotebookDocumentParams = struct {
    // The notebook document that got closed.
    notebook_document: NotebookDocumentIdentifier,
    // The text documents that represent the content
    // of a notebook cell that got closed.
    cell_text_documents: []const TextDocumentIdentifier,
};

// A parameter literal used in inline completion requests.
pub const InlineCompletionParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // Additional information about the context in which inline completions were
    // requested.
    context: InlineCompletionContext,
};

// Represents a collection of {@link InlineCompletionItem inline completion items} to be presented in the editor.
pub const InlineCompletionList = struct {
    // The inline completion items
    items: []const InlineCompletionItem,
};

// An inline completion item represents a text snippet that is proposed inline to complete text that is being typed.
pub const InlineCompletionItem = struct {
    // The text to replace the range with. Must be set.
    insert_text: InlineCompletionItemInsertText,
    // A text that is used to decide if this inline completion should be shown. When `falsy` the {@link InlineCompletionItem.insertText} is used.
    filter_text: ?[]const u8 = null,
    // The range to replace. Must begin and end on the same line.
    range: ?Range = null,
    // An optional {@link Command} that is executed *after* inserting this completion.
    command: ?Command = null,
};

// Inline completion options used during static or dynamic registration.
pub const InlineCompletionRegistrationOptions = struct {
    work_done_progress: ?bool = null,
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

// Parameters for the `workspace/textDocumentContent` request.
pub const TextDocumentContentParams = struct {
    // The uri of the text document.
    uri: []const u8,
};

// Result of the `workspace/textDocumentContent` request.
pub const TextDocumentContentResult = struct {
    // The text content of the text document. Please note, that the content of
    // any subsequent open notifications for the text document might differ
    // from the returned content due to whitespace and line ending
    text: []const u8,
};

// Text document content provider registration options.
pub const TextDocumentContentRegistrationOptions = struct {
    // The schemes for which the server provides content.
    schemes: []const []const u8,
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

// Parameters for the `workspace/textDocumentContent/refresh` request.
pub const TextDocumentContentRefreshParams = struct {
    // The uri of the text document to refresh.
    uri: []const u8,
};

pub const RegistrationParams = struct {
    registrations: []const Registration,
};

pub const UnregistrationParams = struct {
    unregisterations: []const Unregistration,
};

pub const InitializeParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // The process Id of the parent process that started
    // the server.
    process_id: ?i32,
    // Information about the client
    client_info: ?ClientInfo = null,
    // The locale the client is currently showing the user interface
    // in. This must not necessarily be the locale of the operating
    // system.
    locale: ?[]const u8 = null,
    // The rootPath of the workspace. Is null
    // if no folder is open.
    root_path: ?[]const u8 = null,
    // The rootUri of the workspace. Is null if no
    // folder is open. If both `rootPath` and `rootUri` are set
    // `rootUri` wins.
    root_uri: ?[]const u8,
    // The capabilities provided by the client (editor or tool)
    capabilities: ClientCapabilities,
    // User provided initialization options.
    initialization_options: ?json.Value = null,
    // The initial trace setting. If omitted trace is disabled ('off').
    trace: ?[]const u8 = null,
    // The workspace folders configured in the client when the server starts.
    workspace_folders: ?[]const WorkspaceFolder = null,
};

// The result returned from an initialize request.
pub const InitializeResult = struct {
    // The capabilities the language server provides.
    capabilities: ServerCapabilities,
    // Information about the server.
    server_info: ?ServerInfo = null,
};

// The data type of the ResponseError if the
// initialize request fails.
pub const InitializeError = struct {
    // Indicates whether the client execute the following retry logic:
    // (1) show the message provided by the ResponseError to the user
    // (2) user selects retry or cancel
    retry: bool,
};

pub const InitializedParams = struct {
};

// The parameters of a change configuration notification.
pub const DidChangeConfigurationParams = struct {
    // The actual changed settings
    settings: json.Value,
};

pub const DidChangeConfigurationRegistrationOptions = struct {
    section: ?DidChangeConfigurationRegistrationOptionsSection = null,
};

// The parameters of a notification message.
pub const ShowMessageParams = struct {
    // The message type. See {@link MessageType}
    type_: MessageType,
    // The actual message.
    message: []const u8,
};

pub const ShowMessageRequestParams = struct {
    // The message type. See {@link MessageType}
    type_: MessageType,
    // The actual message.
    message: []const u8,
    // The message action items to present.
    actions: ?[]const MessageActionItem = null,
};

pub const MessageActionItem = struct {
    // A short title like 'Retry', 'Open Log' etc.
    title: []const u8,
};

// The log message parameters.
pub const LogMessageParams = struct {
    // The message type. See {@link MessageType}
    type_: MessageType,
    // The actual message.
    message: []const u8,
};

// The parameters sent in an open text document notification
pub const DidOpenTextDocumentParams = struct {
    // The document that was opened.
    text_document: TextDocumentItem,
};

// General text document registration options.
pub const TextDocumentRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
};

// The change text document notification's parameters.
pub const DidChangeTextDocumentParams = struct {
    // The document that did change. The version number points
    // to the version after all provided content changes have
    // been applied.
    text_document: VersionedTextDocumentIdentifier,
    // The actual content changes. The content changes describe single state changes
    // to the document. So if there are two content changes c1 (at array index 0) and
    // c2 (at array index 1) for a document in state S then c1 moves the document from
    content_changes: []const TextDocumentContentChangeEvent,
};

// Describe options to be used when registered for text document change events.
pub const TextDocumentChangeRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    // How documents are synced to the server.
    sync_kind: TextDocumentSyncKind,
};

// The parameters sent in a close text document notification
pub const DidCloseTextDocumentParams = struct {
    // The document that was closed.
    text_document: TextDocumentIdentifier,
};

// The parameters sent in a save text document notification
pub const DidSaveTextDocumentParams = struct {
    // The document that was saved.
    text_document: TextDocumentIdentifier,
    // Optional the content when saved. Depends on the includeText value
    // when the save notification was requested.
    text: ?[]const u8 = null,
};

// Save registration options.
pub const TextDocumentSaveRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    // The client is supposed to include the content on save.
    include_text: ?bool = null,
};

// The parameters sent in a will save text document notification.
pub const WillSaveTextDocumentParams = struct {
    // The document that will be saved.
    text_document: TextDocumentIdentifier,
    // The 'TextDocumentSaveReason'.
    reason: TextDocumentSaveReason,
};

// A text edit applicable to a text document.
pub const TextEdit = struct {
    // The range of the text document to be manipulated. To insert
    // text into a document create a range where start === end.
    range: Range,
    // The string to be inserted. For delete operations use an
    // empty string.
    new_text: []const u8,
};

// The watched files change notification's parameters.
pub const DidChangeWatchedFilesParams = struct {
    // The actual file events.
    changes: []const FileEvent,
};

// Describe options to be used when registered for text document change events.
pub const DidChangeWatchedFilesRegistrationOptions = struct {
    // The watchers to register.
    watchers: []const FileSystemWatcher,
};

// The publish diagnostic notification's parameters.
pub const PublishDiagnosticsParams = struct {
    // The URI for which diagnostic information is reported.
    uri: []const u8,
    // Optional the version number of the document the diagnostics are published for.
    version: ?i32 = null,
    // An array of diagnostic information items.
    diagnostics: []const Diagnostic,
};

// Completion parameters
pub const CompletionParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The completion context. This is only available it the client specifies
    // to send this using the client capability `textDocument.completion.contextSupport === true`
    context: ?CompletionContext = null,
};

// A completion item represents a text snippet that is
// proposed to complete text that is being typed.
pub const CompletionItem = struct {
    // The label of this completion item.
    label: []const u8,
    // Additional details for the label
    label_details: ?CompletionItemLabelDetails = null,
    // The kind of this completion item. Based of the kind
    // an icon is chosen by the editor.
    kind: ?CompletionItemKind = null,
    // Tags for this completion item.
    tags: ?[]const CompletionItemTag = null,
    // A human-readable string with additional information
    // about this item, like type or symbol information.
    detail: ?[]const u8 = null,
    // A human-readable string that represents a doc-comment.
    documentation: ?CompletionItemDocumentation = null,
    // Indicates if this item is deprecated.
    deprecated: ?bool = null,
    // Select this item when showing.
    preselect: ?bool = null,
    // A string that should be used when comparing this item
    // with other items. When `falsy` the {@link CompletionItem.label label}
    // is used.
    sort_text: ?[]const u8 = null,
    // A string that should be used when filtering a set of
    // completion items. When `falsy` the {@link CompletionItem.label label}
    // is used.
    filter_text: ?[]const u8 = null,
    // A string that should be inserted into a document when selecting
    // this completion. When `falsy` the {@link CompletionItem.label label}
    // is used.
    insert_text: ?[]const u8 = null,
    // The format of the insert text. The format applies to both the
    // `insertText` property and the `newText` property of a provided
    // `textEdit`. If omitted defaults to `InsertTextFormat.PlainText`.
    insert_text_format: ?InsertTextFormat = null,
    // How whitespace and indentation is handled during completion
    // item insertion. If not provided the clients default value depends on
    // the `textDocument.completion.insertTextMode` client capability.
    insert_text_mode: ?InsertTextMode = null,
    // An {@link TextEdit edit} which is applied to a document when selecting
    // this completion. When an edit is provided the value of
    // {@link CompletionItem.insertText insertText} is ignored.
    text_edit: ?CompletionItemTextEdit = null,
    // The edit text used if the completion item is part of a CompletionList and
    // CompletionList defines an item default for the text edit range.
    text_edit_text: ?[]const u8 = null,
    // An optional array of additional {@link TextEdit text edits} that are applied when
    // selecting this completion. Edits must not overlap (including the same insert position)
    // with the main {@link CompletionItem.textEdit edit} nor with themselves.
    additional_text_edits: ?[]const TextEdit = null,
    // An optional set of characters that when pressed while this completion is active will accept it first and
    // then type that character. *Note* that all commit characters should have `length=1` and that superfluous
    // characters will be ignored.
    commit_characters: ?[]const []const u8 = null,
    // An optional {@link Command command} that is executed *after* inserting this completion. *Note* that
    // additional modifications to the current document should be described with the
    // {@link CompletionItem.additionalTextEdits additionalTextEdits}-property.
    command: ?Command = null,
    // A data entry field that is preserved on a completion item between a
    // {@link CompletionRequest} and a {@link CompletionResolveRequest}.
    data: ?json.Value = null,
};

// Represents a collection of {@link CompletionItem completion items} to be presented
// in the editor.
pub const CompletionList = struct {
    // This list it not complete. Further typing results in recomputing this list.
    is_incomplete: bool,
    // In many cases the items of an actual completion result share the same
    // value for properties like `commitCharacters` or the range of a text
    // edit. A completion list can therefore define item defaults which will
    item_defaults: ?CompletionItemDefaults = null,
    // Specifies how fields from a completion item should be combined with those
    // from `completionList.itemDefaults`.
    apply_kind: ?CompletionItemApplyKinds = null,
    // The completion items.
    items: []const CompletionItem,
};

// Registration options for a {@link CompletionRequest}.
pub const CompletionRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // Most tools trigger completion request automatically without explicitly requesting
    // it using a keyboard shortcut (e.g. Ctrl+Space). Typically they do so when the user
    // starts to type an identifier. For example if the user types `c` in a JavaScript file
    trigger_characters: ?[]const []const u8 = null,
    // The list of all possible characters that commit a completion. This field can be used
    // if clients don't support individual commit characters per completion item. See
    // `ClientCapabilities.textDocument.completion.completionItem.commitCharactersSupport`
    all_commit_characters: ?[]const []const u8 = null,
    // The server provides support to resolve additional
    // information for a completion item.
    resolve_provider: ?bool = null,
    // The server supports the following `CompletionItem` specific
    // capabilities.
    completion_item: ?ServerCompletionItemOptions = null,
};

// Parameters for a {@link HoverRequest}.
pub const HoverParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
};

// The result of a hover request.
pub const Hover = struct {
    // The hover's content
    contents: HoverContents,
    // An optional range inside the text document that is used to
    // visualize the hover, e.g. by changing the background color.
    range: ?Range = null,
};

// Registration options for a {@link HoverRequest}.
pub const HoverRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
};

// Parameters for a {@link SignatureHelpRequest}.
pub const SignatureHelpParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // The signature help context. This is only available if the client specifies
    // to send this using the client capability `textDocument.signatureHelp.contextSupport === true`
    context: ?SignatureHelpContext = null,
};

// Signature help represents the signature of something
// callable. There can be multiple signature but only one
// active and only one active parameter.
pub const SignatureHelp = struct {
    // One or more signatures.
    signatures: []const SignatureInformation,
    // The active signature. If omitted or the value lies outside the
    // range of `signatures` the value defaults to zero or is ignored if
    // the `SignatureHelp` has no signatures.
    active_signature: ?u32 = null,
    // The active parameter of the active signature.
    active_parameter: ?u32 = null,
};

// Registration options for a {@link SignatureHelpRequest}.
pub const SignatureHelpRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // List of characters that trigger signature help automatically.
    trigger_characters: ?[]const []const u8 = null,
    // List of characters that re-trigger signature help.
    retrigger_characters: ?[]const []const u8 = null,
};

// Parameters for a {@link DefinitionRequest}.
pub const DefinitionParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
};

// Registration options for a {@link DefinitionRequest}.
pub const DefinitionRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
};

// Parameters for a {@link ReferencesRequest}.
pub const ReferenceParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    context: ReferenceContext,
};

// Registration options for a {@link ReferencesRequest}.
pub const ReferenceRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
};

// Parameters for a {@link DocumentHighlightRequest}.
pub const DocumentHighlightParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
};

// A document highlight is a range inside a text document which deserves
// special attention. Usually a document highlight is visualized by changing
// the background color of its range.
pub const DocumentHighlight = struct {
    // The range this highlight applies to.
    range: Range,
    // The highlight kind, default is {@link DocumentHighlightKind.Text text}.
    kind: ?DocumentHighlightKind = null,
};

// Registration options for a {@link DocumentHighlightRequest}.
pub const DocumentHighlightRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
};

// Parameters for a {@link DocumentSymbolRequest}.
pub const DocumentSymbolParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The text document.
    text_document: TextDocumentIdentifier,
};

// Represents information about programming constructs like variables, classes,
// interfaces etc.
pub const SymbolInformation = struct {
    // The name of this symbol.
    name: []const u8,
    // The kind of this symbol.
    kind: SymbolKind,
    // Tags for this symbol.
    tags: ?[]const SymbolTag = null,
    // The name of the symbol containing this symbol. This information is for
    // user interface purposes (e.g. to render a qualifier in the user interface
    // if necessary). It can't be used to re-infer a hierarchy for the document
    container_name: ?[]const u8 = null,
    // Indicates if this symbol is deprecated.
    deprecated: ?bool = null,
    // The location of this symbol. The location's range is used by a tool
    // to reveal the location in the editor. If the symbol is selected in the
    // tool the range's start information is used to position the cursor. So
    location: Location,
};

// Represents programming constructs like variables, classes, interfaces etc.
// that appear in a document. Document symbols can be hierarchical and they
// have two ranges: one that encloses its definition and one that points to
pub const DocumentSymbol = struct {
    // The name of this symbol. Will be displayed in the user interface and therefore must not be
    // an empty string or a string only consisting of white spaces.
    name: []const u8,
    // More detail for this symbol, e.g the signature of a function.
    detail: ?[]const u8 = null,
    // The kind of this symbol.
    kind: SymbolKind,
    // Tags for this document symbol.
    tags: ?[]const SymbolTag = null,
    // Indicates if this symbol is deprecated.
    deprecated: ?bool = null,
    // The range enclosing this symbol not including leading/trailing whitespace but everything else
    // like comments. This information is typically used to determine if the clients cursor is
    // inside the symbol to reveal in the symbol in the UI.
    range: Range,
    // The range that should be selected and revealed when this symbol is being picked, e.g the name of a function.
    // Must be contained by the `range`.
    selection_range: Range,
    // Children of this symbol, e.g. properties of a class.
    children: ?[]const DocumentSymbol = null,
};

// Registration options for a {@link DocumentSymbolRequest}.
pub const DocumentSymbolRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // A human-readable string that is shown when multiple outlines trees
    // are shown for the same document.
    label: ?[]const u8 = null,
};

// The parameters of a {@link CodeActionRequest}.
pub const CodeActionParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The document in which the command was invoked.
    text_document: TextDocumentIdentifier,
    // The range for which the command was invoked.
    range: Range,
    // Context carrying additional information.
    context: CodeActionContext,
};

// Represents a reference to a command. Provides a title which
// will be used to represent a command in the UI and, optionally,
// an array of arguments which will be passed to the command handler
pub const Command = struct {
    // Title of the command, like `save`.
    title: []const u8,
    // An optional tooltip.
    tooltip: ?[]const u8 = null,
    // The identifier of the actual command handler.
    command: []const u8,
    // Arguments that the command handler should be
    // invoked with.
    arguments: ?[]const json.Value = null,
};

// A code action represents a change that can be performed in code, e.g. to fix a problem or
// to refactor code.
pub const CodeAction = struct {
    // A short, human-readable, title for this code action.
    title: []const u8,
    // The kind of the code action.
    kind: ?[]const u8 = null,
    // The diagnostics that this code action resolves.
    diagnostics: ?[]const Diagnostic = null,
    // Marks this as a preferred action. Preferred actions are used by the `auto fix` command and can be targeted
    // by keybindings.
    is_preferred: ?bool = null,
    // Marks that the code action cannot currently be applied.
    disabled: ?CodeActionDisabled = null,
    // The workspace edit this code action performs.
    edit: ?WorkspaceEdit = null,
    // A command this code action executes. If a code action
    // provides an edit and a command, first the edit is
    // executed and then the command.
    command: ?Command = null,
    // A data entry field that is preserved on a code action between
    // a `textDocument/codeAction` and a `codeAction/resolve` request.
    data: ?json.Value = null,
    // Tags for this code action.
    tags: ?[]const CodeActionTag = null,
};

// Registration options for a {@link CodeActionRequest}.
pub const CodeActionRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // CodeActionKinds that this server may return.
    code_action_kinds: ?[]const []const u8 = null,
    // Static documentation for a class of code actions.
    documentation: ?[]const CodeActionKindDocumentation = null,
    // The server provides support to resolve additional
    // information for a code action.
    resolve_provider: ?bool = null,
};

// The parameters of a {@link WorkspaceSymbolRequest}.
pub const WorkspaceSymbolParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // A query string to filter symbols by. Clients may send an empty
    // string here to request all symbols.
    query: []const u8,
};

// A special workspace symbol that supports locations without a range.
pub const WorkspaceSymbol = struct {
    // The name of this symbol.
    name: []const u8,
    // The kind of this symbol.
    kind: SymbolKind,
    // Tags for this symbol.
    tags: ?[]const SymbolTag = null,
    // The name of the symbol containing this symbol. This information is for
    // user interface purposes (e.g. to render a qualifier in the user interface
    // if necessary). It can't be used to re-infer a hierarchy for the document
    container_name: ?[]const u8 = null,
    // The location of the symbol. Whether a server is allowed to
    // return a location without a range depends on the client
    // capability `workspace.symbol.resolveSupport`.
    location: WorkspaceSymbolLocation,
    // A data entry field that is preserved on a workspace symbol between a
    // workspace symbol request and a workspace symbol resolve request.
    data: ?json.Value = null,
};

// Registration options for a {@link WorkspaceSymbolRequest}.
pub const WorkspaceSymbolRegistrationOptions = struct {
    work_done_progress: ?bool = null,
    // The server provides support to resolve additional
    // information for a workspace symbol.
    resolve_provider: ?bool = null,
};

// The parameters of a {@link CodeLensRequest}.
pub const CodeLensParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The document to request code lens for.
    text_document: TextDocumentIdentifier,
};

// A code lens represents a {@link Command command} that should be shown along with
// source text, like the number of references, a way to run tests, etc.
pub const CodeLens = struct {
    // The range in which this code lens is valid. Should only span a single line.
    range: Range,
    // The command this code lens represents.
    command: ?Command = null,
    // A data entry field that is preserved on a code lens item between
    // a {@link CodeLensRequest} and a {@link CodeLensResolveRequest}
    data: ?json.Value = null,
};

// Registration options for a {@link CodeLensRequest}.
pub const CodeLensRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // Code lens has a resolve provider as well.
    resolve_provider: ?bool = null,
};

// The parameters of a {@link DocumentLinkRequest}.
pub const DocumentLinkParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
    // The document to provide document links for.
    text_document: TextDocumentIdentifier,
};

// A document link is a range in a text document that links to an internal or external resource, like another
// text document or a web site.
pub const DocumentLink = struct {
    // The range this link applies to.
    range: Range,
    // The uri this link points to. If missing a resolve request is sent later.
    target: ?[]const u8 = null,
    // The tooltip text when you hover over this link.
    tooltip: ?[]const u8 = null,
    // A data entry field that is preserved on a document link between a
    // DocumentLinkRequest and a DocumentLinkResolveRequest.
    data: ?json.Value = null,
};

// Registration options for a {@link DocumentLinkRequest}.
pub const DocumentLinkRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // Document links have a resolve provider as well.
    resolve_provider: ?bool = null,
};

// The parameters of a {@link DocumentFormattingRequest}.
pub const DocumentFormattingParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // The document to format.
    text_document: TextDocumentIdentifier,
    // The format options.
    options: FormattingOptions,
};

// Registration options for a {@link DocumentFormattingRequest}.
pub const DocumentFormattingRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
};

// The parameters of a {@link DocumentRangeFormattingRequest}.
pub const DocumentRangeFormattingParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // The document to format.
    text_document: TextDocumentIdentifier,
    // The range to format
    range: Range,
    // The format options
    options: FormattingOptions,
};

// Registration options for a {@link DocumentRangeFormattingRequest}.
pub const DocumentRangeFormattingRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // Whether the server supports formatting multiple ranges at once.
    ranges_support: ?bool = null,
};

// The parameters of a {@link DocumentRangesFormattingRequest}.
pub const DocumentRangesFormattingParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // The document to format.
    text_document: TextDocumentIdentifier,
    // The ranges to format
    ranges: []const Range,
    // The format options
    options: FormattingOptions,
};

// The parameters of a {@link DocumentOnTypeFormattingRequest}.
pub const DocumentOnTypeFormattingParams = struct {
    // The document to format.
    text_document: TextDocumentIdentifier,
    // The position around which the on type formatting should happen.
    // This is not necessarily the exact position where the character denoted
    // by the property `ch` got typed.
    position: Position,
    // The character that has been typed that triggered the formatting
    // on type request. That is not necessarily the last character that
    // got inserted into the document since the client could auto insert
    ch: []const u8,
    // The formatting options.
    options: FormattingOptions,
};

// Registration options for a {@link DocumentOnTypeFormattingRequest}.
pub const DocumentOnTypeFormattingRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    // A character on which formatting should be triggered, like `{`.
    first_trigger_character: []const u8,
    // More trigger characters.
    more_trigger_character: ?[]const []const u8 = null,
};

// The parameters of a {@link RenameRequest}.
pub const RenameParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // The new name of the symbol. If the given name is not valid the
    // request must return a {@link ResponseError} with an
    // appropriate message set.
    new_name: []const u8,
};

// Registration options for a {@link RenameRequest}.
pub const RenameRegistrationOptions = struct {
    // A document selector to identify the scope of the registration. If set to null
    // the document selector provided on the client side will be used.
    document_selector: ?DocumentSelector,
    work_done_progress: ?bool = null,
    // Renames should be checked and tested before being executed.
    prepare_provider: ?bool = null,
};

pub const PrepareRenameParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
};

// The parameters of a {@link ExecuteCommandRequest}.
pub const ExecuteCommandParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // The identifier of the actual command handler.
    command: []const u8,
    // Arguments that the command should be invoked with.
    arguments: ?[]const json.Value = null,
};

// Registration options for a {@link ExecuteCommandRequest}.
pub const ExecuteCommandRegistrationOptions = struct {
    work_done_progress: ?bool = null,
    // The commands to be executed on the server
    commands: []const []const u8,
};

// The parameters passed via an apply workspace edit request.
pub const ApplyWorkspaceEditParams = struct {
    // An optional label of the workspace edit. This label is
    // presented in the user interface for example on an undo
    // stack to undo the workspace edit.
    label: ?[]const u8 = null,
    // The edits to apply.
    edit: WorkspaceEdit,
    // Additional data about the edit.
    metadata: ?WorkspaceEditMetadata = null,
};

// The result returned from the apply workspace edit request.
pub const ApplyWorkspaceEditResult = struct {
    // Indicates whether the edit was applied or not.
    applied: bool,
    // An optional textual description for why the edit was not applied.
    // This may be used by the server for diagnostic logging or to provide
    // a suitable error for a request that triggered the edit.
    failure_reason: ?[]const u8 = null,
    // Depending on the client's failure handling strategy `failedChange` might
    // contain the index of the change that failed. This property is only available
    // if the client signals a `failureHandlingStrategy` in its client capabilities.
    failed_change: ?u32 = null,
};

pub const WorkDoneProgressBegin = struct {
    kind: []const u8 = "begin",
    // Mandatory title of the progress operation. Used to briefly inform about
    // the kind of operation being performed.
    title: []const u8,
    // Controls if a cancel button should show to allow the user to cancel the
    // long running operation. Clients that don't support cancellation are allowed
    // to ignore the setting.
    cancellable: ?bool = null,
    // Optional, more detailed associated progress message. Contains
    // complementary information to the `title`.
    message: ?[]const u8 = null,
    // Optional progress percentage to display (value 100 is considered 100%).
    // If not provided infinite progress is assumed and clients are allowed
    // to ignore the `percentage` value in subsequent in report notifications.
    percentage: ?u32 = null,
};

pub const WorkDoneProgressReport = struct {
    kind: []const u8 = "report",
    // Controls enablement state of a cancel button.
    cancellable: ?bool = null,
    // Optional, more detailed associated progress message. Contains
    // complementary information to the `title`.
    message: ?[]const u8 = null,
    // Optional progress percentage to display (value 100 is considered 100%).
    // If not provided infinite progress is assumed and clients are allowed
    // to ignore the `percentage` value in subsequent in report notifications.
    percentage: ?u32 = null,
};

pub const WorkDoneProgressEnd = struct {
    kind: []const u8 = "end",
    // Optional, a final message indicating to for example indicate the outcome
    // of the operation.
    message: ?[]const u8 = null,
};

pub const SetTraceParams = struct {
    value: []const u8,
};

pub const LogTraceParams = struct {
    message: []const u8,
    verbose: ?[]const u8 = null,
};

pub const CancelParams = struct {
    // The request id to cancel.
    id: CancelParamsId,
};

pub const ProgressParams = struct {
    // The progress token provided by the client or server.
    token: ProgressToken,
    // The progress data.
    value: json.Value,
};

// A parameter literal used in requests to pass a text document and a position inside that
// document.
pub const TextDocumentPositionParams = struct {
    // The text document.
    text_document: TextDocumentIdentifier,
    // The position inside the text document.
    position: Position,
};

pub const WorkDoneProgressParams = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
};

pub const PartialResultParams = struct {
    // An optional token that a server can use to report partial results (e.g. streaming) to
    // the client.
    partial_result_token: ?ProgressToken = null,
};

// Represents the connection of two locations. Provides additional metadata over normal {@link Location locations},
// including an origin range.
pub const LocationLink = struct {
    // Span of the origin of this link.
    origin_selection_range: ?Range = null,
    // The target resource identifier of this link.
    target_uri: []const u8,
    // The full target range of this link. If the target for example is a symbol then target range is the
    // range enclosing this symbol not including leading/trailing whitespace but everything else
    // like comments. This information is typically used to highlight the range in the editor.
    target_range: Range,
    // The range that should be selected and revealed when this link is being followed, e.g the name of a function.
    // Must be contained by the `targetRange`. See also `DocumentSymbol#range`
    target_selection_range: Range,
};

// A range in a text document expressed as (zero-based) start and end positions.
@derive(.eq)
pub const Range = struct {
    // The range's start position.
    start: Position,
    // The range's end position.
    end: Position,
};

pub const ImplementationOptions = struct {
    work_done_progress: ?bool = null,
};

// Static registration options to be returned in the initialize
// request.
pub const StaticRegistrationOptions = struct {
    // The id used to register the request. The id can be used to deregister
    // the request again. See also Registration#id.
    id: ?[]const u8 = null,
};

pub const TypeDefinitionOptions = struct {
    work_done_progress: ?bool = null,
};

// The workspace folder change event.
pub const WorkspaceFoldersChangeEvent = struct {
    // The array of added workspace folders
    added: []const WorkspaceFolder,
    // The array of the removed workspace folders
    removed: []const WorkspaceFolder,
};

pub const ConfigurationItem = struct {
    // The scope to get the configuration section for.
    scope_uri: ?[]const u8 = null,
    // The configuration section asked for.
    section: ?[]const u8 = null,
};

// A literal to identify a text document in the client.
pub const TextDocumentIdentifier = struct {
    // The text document's uri.
    uri: []const u8,
};

// Represents a color in RGBA space.
pub const Color = struct {
    // The red component of this color in the range [0-1].
    red: f64,
    // The green component of this color in the range [0-1].
    green: f64,
    // The blue component of this color in the range [0-1].
    blue: f64,
    // The alpha component of this color in the range [0-1].
    alpha: f64,
};

pub const DocumentColorOptions = struct {
    work_done_progress: ?bool = null,
};

pub const FoldingRangeOptions = struct {
    work_done_progress: ?bool = null,
};

pub const DeclarationOptions = struct {
    work_done_progress: ?bool = null,
};

// Position in a text document expressed as zero-based line and character
// offset. Prior to 3.17 the offsets were always based on a UTF-16 string
// representation. So a string of the form `a𐐀b` the character offset of the
@derive(.eq, .order)
pub const Position = struct {
    // Line position in a document (zero-based).
    line: u32,
    // Character offset on a line in a document (zero-based).
    character: u32,
};

pub const SelectionRangeOptions = struct {
    work_done_progress: ?bool = null,
};

// Call hierarchy options used during static registration.
pub const CallHierarchyOptions = struct {
    work_done_progress: ?bool = null,
};

pub const SemanticTokensOptions = struct {
    work_done_progress: ?bool = null,
    // The legend used by the server
    legend: SemanticTokensLegend,
    // Server supports providing semantic tokens for a specific range
    // of a document.
    range: ?SemanticTokensOptionsRange = null,
    // Server supports providing semantic tokens for a full document.
    full: ?SemanticTokensOptionsFull = null,
};

pub const SemanticTokensEdit = struct {
    // The start offset of the edit.
    start: u32,
    // The count of elements to remove.
    delete_count: u32,
    // The elements to insert.
    data: ?[]const u32 = null,
};

pub const LinkedEditingRangeOptions = struct {
    work_done_progress: ?bool = null,
};

// Represents information on a file/folder create.
pub const FileCreate = struct {
    // A URI for the location of the file/folder being created.
    uri: []const u8,
};

// Describes textual changes on a text document. A TextDocumentEdit describes all changes
// on a document version Si and after they are applied move the document to version Si+1.
// So the creator of a TextDocumentEdit doesn't need to sort the array of edits or do any
pub const TextDocumentEdit = struct {
    // The text document to change.
    text_document: OptionalVersionedTextDocumentIdentifier,
    // The edits to be applied.
    edits: []const TextDocumentEditEditsItem,
};

// Create file operation.
pub const CreateFile = struct {
    // A create
    kind: []const u8 = "create",
    // An optional annotation identifier describing the operation.
    annotation_id: ?ChangeAnnotationIdentifier = null,
    // The resource to create.
    uri: []const u8,
    // Additional options
    options: ?CreateFileOptions = null,
};

// Rename file operation
pub const RenameFile = struct {
    // A rename
    kind: []const u8 = "rename",
    // An optional annotation identifier describing the operation.
    annotation_id: ?ChangeAnnotationIdentifier = null,
    // The old (existing) location.
    old_uri: []const u8,
    // The new location.
    new_uri: []const u8,
    // Rename options.
    options: ?RenameFileOptions = null,
};

// Delete file operation
pub const DeleteFile = struct {
    // A delete
    kind: []const u8 = "delete",
    // An optional annotation identifier describing the operation.
    annotation_id: ?ChangeAnnotationIdentifier = null,
    // The file to delete.
    uri: []const u8,
    // Delete options.
    options: ?DeleteFileOptions = null,
};

// Additional information that describes document changes.
pub const ChangeAnnotation = struct {
    // A human-readable string describing the actual change. The string
    // is rendered prominent in the user interface.
    label: []const u8,
    // A flag which indicates that user confirmation is needed
    // before applying the change.
    needs_confirmation: ?bool = null,
    // A human-readable string which is rendered less prominent in
    // the user interface.
    description: ?[]const u8 = null,
};

// A filter to describe in which file operation requests or notifications
// the server is interested in receiving.
pub const FileOperationFilter = struct {
    // A Uri scheme like `file` or `untitled`.
    scheme: ?[]const u8 = null,
    // The actual file operation pattern.
    pattern: FileOperationPattern,
};

// Represents information on a file/folder rename.
pub const FileRename = struct {
    // A URI for the original location of the file/folder being renamed.
    old_uri: []const u8,
    // A URI for the new location of the file/folder being renamed.
    new_uri: []const u8,
};

// Represents information on a file/folder delete.
pub const FileDelete = struct {
    // A URI for the location of the file/folder being deleted.
    uri: []const u8,
};

pub const MonikerOptions = struct {
    work_done_progress: ?bool = null,
};

// Type hierarchy options used during static registration.
pub const TypeHierarchyOptions = struct {
    work_done_progress: ?bool = null,
};

pub const InlineValueContext = struct {
    // The stack frame (as a DAP Id) where the execution has stopped.
    frame_id: i32,
    // The document range where execution has stopped.
    // Typically the end position of the range denotes the line where the inline values are shown.
    stopped_location: Range,
};

// Returns inline value information as the complete text to be shown.
pub const InlineValueText = struct {
    // The document range for which the inline value applies.
    range: Range,
    // The text of the inline value.
    text: []const u8,
};

// To compute inline value through a variable lookup.
pub const InlineValueVariableLookup = struct {
    // The document range for which the inline value applies.
    range: Range,
    // If specified the name of the variable to look up.
    variable_name: ?[]const u8 = null,
    // How to perform the lookup.
    case_sensitive_lookup: bool,
};

// To compute an inline value through an expression evaluation.
pub const InlineValueEvaluatableExpression = struct {
    // The document range for which the inline value applies.
    range: Range,
    // If specified the expression could be evaluated instead.
    expression: ?[]const u8 = null,
};

// Inline value options used during static registration.
pub const InlineValueOptions = struct {
    work_done_progress: ?bool = null,
};

// An inlay hint label part allows for interactive and composite labels
// of inlay hints.
pub const InlayHintLabelPart = struct {
    // The value of this label part.
    value: []const u8,
    // The tooltip text when you hover over this label part. Depending on
    // the client capability `inlayHint.resolveSupport` clients might resolve
    // this property late using the resolve request.
    tooltip: ?InlayHintLabelPartTooltip = null,
    // An optional source code location that represents this
    // label part.
    location: ?Location = null,
    // An optional command for this label part.
    command: ?Command = null,
};

// A `MarkupContent` literal represents a string value which content is interpreted base on its
// kind flag. Currently the protocol supports `plaintext` and `markdown` as markup kinds.
pub const MarkupContent = struct {
    // The type of the Markup
    kind: []const u8,
    // The content itself
    value: []const u8,
};

// Inlay hint options used during static registration.
pub const InlayHintOptions = struct {
    work_done_progress: ?bool = null,
    // The server provides support to resolve additional
    // information for an inlay hint item.
    resolve_provider: ?bool = null,
};

// A full diagnostic report with a set of related documents.
pub const RelatedFullDocumentDiagnosticReport = struct {
    // A full document diagnostic report.
    kind: []const u8 = "full",
    // An optional result id. If provided it will
    // be sent on the next diagnostic request for the
    // same document.
    result_id: ?[]const u8 = null,
    // The actual items.
    items: []const Diagnostic,
    // Diagnostics of related documents. This information is useful
    // in programming languages where code in a file A can generate
    // diagnostics in a file B which A depends on. An example of
    related_documents: ?ArrayHashMap([]const u8, RelatedFullDocumentDiagnosticReportRelatedDocumentsValue) = null,
};

// An unchanged diagnostic report with a set of related documents.
pub const RelatedUnchangedDocumentDiagnosticReport = struct {
    // A document diagnostic report indicating
    // no changes to the last result. A server can
    // only return `unchanged` if result ids are
    kind: []const u8 = "unchanged",
    // A result id which will be sent on the next
    // diagnostic request for the same document.
    result_id: []const u8,
    // Diagnostics of related documents. This information is useful
    // in programming languages where code in a file A can generate
    // diagnostics in a file B which A depends on. An example of
    related_documents: ?ArrayHashMap([]const u8, RelatedUnchangedDocumentDiagnosticReportRelatedDocumentsValue) = null,
};

// A partial result for a document diagnostic report.
pub const DocumentDiagnosticReportPartialResult = struct {
    related_documents: ArrayHashMap([]const u8, DocumentDiagnosticReportPartialResultRelatedDocumentsValue),
};

// Diagnostic options.
pub const DiagnosticOptions = struct {
    work_done_progress: ?bool = null,
    // An optional identifier under which the diagnostics are
    // managed by the client.
    identifier: ?[]const u8 = null,
    // Whether the language has inter file dependencies meaning that
    // editing code in one file can result in a different diagnostic
    // set in another file. Inter file dependencies are common for
    inter_file_dependencies: bool,
    // The server provides support for workspace diagnostics as well.
    workspace_diagnostics: bool,
};

// A previous result id in a workspace pull request.
pub const PreviousResultId = struct {
    // The URI for which the client knowns a
    // result id.
    uri: []const u8,
    // The value of the previous result id.
    value: []const u8,
};

// A notebook document.
pub const NotebookDocument = struct {
    // The notebook document's uri.
    uri: []const u8,
    // The type of the notebook.
    notebook_type: []const u8,
    // The version number of this document (it will increase after each
    // change, including undo/redo).
    version: i32,
    // Additional metadata stored with the notebook
    // document.
    metadata: ?json.Value = null,
    // The cells of a notebook.
    cells: []const NotebookCell,
};

// An item to transfer a text document from the client to the
// server.
pub const TextDocumentItem = struct {
    // The text document's uri.
    uri: []const u8,
    // The text document's language identifier.
    language_id: []const u8,
    // The version number of this document (it will increase after each
    // change, including undo/redo).
    version: i32,
    // The content of the opened text document.
    text: []const u8,
};

// Options specific to a notebook plus its cells
// to be synced to the server.
pub const NotebookDocumentSyncOptions = struct {
    // The notebooks to be synced
    notebook_selector: []const NotebookDocumentSyncOptionsNotebookSelectorItem,
    // Whether save notification should be forwarded to
    // the server. Will only be honored if mode === `notebook`.
    save: ?bool = null,
};

// A versioned notebook document identifier.
pub const VersionedNotebookDocumentIdentifier = struct {
    // The version number of this notebook document.
    version: i32,
    // The notebook document's uri.
    uri: []const u8,
};

// A change event for a notebook document.
pub const NotebookDocumentChangeEvent = struct {
    // The changed meta data if any.
    metadata: ?json.Value = null,
    // Changes to cells
    cells: ?NotebookDocumentCellChanges = null,
};

// A literal to identify a notebook document in the client.
pub const NotebookDocumentIdentifier = struct {
    // The notebook document's uri.
    uri: []const u8,
};

// Provides information about the context in which an inline completion was requested.
pub const InlineCompletionContext = struct {
    // Describes how the inline completion was triggered.
    trigger_kind: InlineCompletionTriggerKind,
    // Provides information about the currently selected item in the autocomplete widget if it is visible.
    selected_completion_info: ?SelectedCompletionInfo = null,
};

// A string value used as a snippet is a template which allows to insert text
// and to control the editor cursor when insertion happens.
pub const StringValue = struct {
    // The kind of string value.
    kind: []const u8 = "snippet",
    // The snippet string.
    value: []const u8,
};

// Inline completion options used during static registration.
pub const InlineCompletionOptions = struct {
    work_done_progress: ?bool = null,
};

// Text document content provider options.
pub const TextDocumentContentOptions = struct {
    // The schemes for which the server provides content.
    schemes: []const []const u8,
};

// General parameters to register for a notification or to register a provider.
pub const Registration = struct {
    // The id used to register the request. The id can be used to deregister
    // the request again.
    id: []const u8,
    // The method / capability to register for.
    method: []const u8,
    // Options necessary for the registration.
    register_options: ?json.Value = null,
};

// General parameters to unregister a request or notification.
pub const Unregistration = struct {
    // The id used to unregister the request or notification. Usually an id
    // provided during the register request.
    id: []const u8,
    // The method to unregister for.
    method: []const u8,
};

// The initialize parameters
pub const InitializeParamsBase = struct {
    // An optional token that a server can use to report work done progress.
    work_done_token: ?ProgressToken = null,
    // The process Id of the parent process that started
    // the server.
    process_id: ?i32,
    // Information about the client
    client_info: ?ClientInfo = null,
    // The locale the client is currently showing the user interface
    // in. This must not necessarily be the locale of the operating
    // system.
    locale: ?[]const u8 = null,
    // The rootPath of the workspace. Is null
    // if no folder is open.
    root_path: ?[]const u8 = null,
    // The rootUri of the workspace. Is null if no
    // folder is open. If both `rootPath` and `rootUri` are set
    // `rootUri` wins.
    root_uri: ?[]const u8,
    // The capabilities provided by the client (editor or tool)
    capabilities: ClientCapabilities,
    // User provided initialization options.
    initialization_options: ?json.Value = null,
    // The initial trace setting. If omitted trace is disabled ('off').
    trace: ?[]const u8 = null,
};

pub const WorkspaceFoldersInitializeParams = struct {
    // The workspace folders configured in the client when the server starts.
    workspace_folders: ?[]const WorkspaceFolder = null,
};

// Defines the capabilities provided by a language
// server.
pub const ServerCapabilities = struct {
    // The position encoding the server picked from the encodings offered
    // by the client via the client capability `general.positionEncodings`.
    position_encoding: ?[]const u8 = null,
    // Defines how text documents are synced. Is either a detailed structure
    // defining each notification or for backwards compatibility the
    // TextDocumentSyncKind number.
    text_document_sync: ?ServerCapabilitiesTextDocumentSync = null,
    // Defines how notebook documents are synced.
    notebook_document_sync: ?ServerCapabilitiesNotebookDocumentSync = null,
    // The server provides completion support.
    completion_provider: ?CompletionOptions = null,
    // The server provides hover support.
    hover_provider: ?ServerCapabilitiesHoverProvider = null,
    // The server provides signature help support.
    signature_help_provider: ?SignatureHelpOptions = null,
    // The server provides Goto Declaration support.
    declaration_provider: ?ServerCapabilitiesDeclarationProvider = null,
    // The server provides goto definition support.
    definition_provider: ?ServerCapabilitiesDefinitionProvider = null,
    // The server provides Goto Type Definition support.
    type_definition_provider: ?ServerCapabilitiesTypeDefinitionProvider = null,
    // The server provides Goto Implementation support.
    implementation_provider: ?ServerCapabilitiesImplementationProvider = null,
    // The server provides find references support.
    references_provider: ?ServerCapabilitiesReferencesProvider = null,
    // The server provides document highlight support.
    document_highlight_provider: ?ServerCapabilitiesDocumentHighlightProvider = null,
    // The server provides document symbol support.
    document_symbol_provider: ?ServerCapabilitiesDocumentSymbolProvider = null,
    // The server provides code actions. CodeActionOptions may only be
    // specified if the client states that it supports
    // `codeActionLiteralSupport` in its initial `initialize` request.
    code_action_provider: ?ServerCapabilitiesCodeActionProvider = null,
    // The server provides code lens.
    code_lens_provider: ?CodeLensOptions = null,
    // The server provides document link support.
    document_link_provider: ?DocumentLinkOptions = null,
    // The server provides color provider support.
    color_provider: ?ServerCapabilitiesColorProvider = null,
    // The server provides workspace symbol support.
    workspace_symbol_provider: ?ServerCapabilitiesWorkspaceSymbolProvider = null,
    // The server provides document formatting.
    document_formatting_provider: ?ServerCapabilitiesDocumentFormattingProvider = null,
    // The server provides document range formatting.
    document_range_formatting_provider: ?ServerCapabilitiesDocumentRangeFormattingProvider = null,
    // The server provides document formatting on typing.
    document_on_type_formatting_provider: ?DocumentOnTypeFormattingOptions = null,
    // The server provides rename support. RenameOptions may only be
    // specified if the client states that it supports
    // `prepareSupport` in its initial `initialize` request.
    rename_provider: ?ServerCapabilitiesRenameProvider = null,
    // The server provides folding provider support.
    folding_range_provider: ?ServerCapabilitiesFoldingRangeProvider = null,
    // The server provides selection range support.
    selection_range_provider: ?ServerCapabilitiesSelectionRangeProvider = null,
    // The server provides execute command support.
    execute_command_provider: ?ExecuteCommandOptions = null,
    // The server provides call hierarchy support.
    call_hierarchy_provider: ?ServerCapabilitiesCallHierarchyProvider = null,
    // The server provides linked editing range support.
    linked_editing_range_provider: ?ServerCapabilitiesLinkedEditingRangeProvider = null,
    // The server provides semantic tokens support.
    semantic_tokens_provider: ?ServerCapabilitiesSemanticTokensProvider = null,
    // The server provides moniker support.
    moniker_provider: ?ServerCapabilitiesMonikerProvider = null,
    // The server provides type hierarchy support.
    type_hierarchy_provider: ?ServerCapabilitiesTypeHierarchyProvider = null,
    // The server provides inline values.
    inline_value_provider: ?ServerCapabilitiesInlineValueProvider = null,
    // The server provides inlay hints.
    inlay_hint_provider: ?ServerCapabilitiesInlayHintProvider = null,
    // The server has support for pull model diagnostics.
    diagnostic_provider: ?ServerCapabilitiesDiagnosticProvider = null,
    // Inline completion options used during static registration.
    inline_completion_provider: ?ServerCapabilitiesInlineCompletionProvider = null,
    // Workspace specific server capabilities.
    workspace: ?WorkspaceOptions = null,
    // Experimental server capabilities.
    experimental: ?json.Value = null,
};

// Information about the server
pub const ServerInfo = struct {
    // The name of the server as defined by the server.
    name: []const u8,
    // The server's version as defined by the server.
    version: ?[]const u8 = null,
};

// A text document identifier to denote a specific version of a text document.
pub const VersionedTextDocumentIdentifier = struct {
    // The text document's uri.
    uri: []const u8,
    // The version number of this document.
    version: i32,
};

// Save options.
pub const SaveOptions = struct {
    // The client is supposed to include the content on save.
    include_text: ?bool = null,
};

// An event describing a file change.
pub const FileEvent = struct {
    // The file's uri.
    uri: []const u8,
    // The change type.
    type_: FileChangeType,
};

pub const FileSystemWatcher = struct {
    // The glob pattern to watch. See {@link GlobPattern glob pattern} for more detail.
    glob_pattern: GlobPattern,
    // The kind of events of interest. If omitted it defaults
    // to WatchKind.Create | WatchKind.Change | WatchKind.Delete
    // which is 7.
    kind: ?u32 = null,
};

// Represents a diagnostic, such as a compiler error or warning. Diagnostic objects
// are only valid in the scope of a resource.
pub const Diagnostic = struct {
    // The range at which the message applies
    range: Range,
    // The diagnostic's severity. To avoid interpretation mismatches when a
    // server is used with different clients it is highly recommended that servers
    // always provide a severity value.
    severity: ?DiagnosticSeverity = null,
    // The diagnostic's code, which usually appear in the user interface.
    code: ?DiagnosticCode = null,
    // An optional property to describe the error code.
    // Requires the code field (above) to be present/not null.
    code_description: ?CodeDescription = null,
    // A human-readable string describing the source of this
    // diagnostic, e.g. 'typescript' or 'super lint'. It usually
    // appears in the user interface.
    source: ?[]const u8 = null,
    // The diagnostic's message. It usually appears in the user interface.
    message: DiagnosticMessage,
    // Additional metadata about the diagnostic.
    tags: ?[]const DiagnosticTag = null,
    // An array of related diagnostic information, e.g. when symbol-names within
    // a scope collide all definitions can be marked via this property.
    related_information: ?[]const DiagnosticRelatedInformation = null,
    // A data entry field that is preserved between a `textDocument/publishDiagnostics`
    // notification and `textDocument/codeAction` request.
    data: ?json.Value = null,
};

// Contains additional information about the context in which a completion request is triggered.
pub const CompletionContext = struct {
    // How the completion was triggered.
    trigger_kind: CompletionTriggerKind,
    // The trigger character (a single character) that has trigger code complete.
    // Is undefined if `triggerKind !== CompletionTriggerKind.TriggerCharacter`
    trigger_character: ?[]const u8 = null,
};

// Additional details for a completion item label.
pub const CompletionItemLabelDetails = struct {
    // An optional string which is rendered less prominently directly after {@link CompletionItem.label label},
    // without any spacing. Should be used for function signatures and type annotations.
    detail: ?[]const u8 = null,
    // An optional string which is rendered less prominently after {@link CompletionItem.detail}. Should be used
    // for fully qualified names and file paths.
    description: ?[]const u8 = null,
};

// A special text edit to provide an insert and a replace operation.
pub const InsertReplaceEdit = struct {
    // The string to be inserted.
    new_text: []const u8,
    // The range if the insert is requested
    insert: Range,
    // The range if the replace is requested.
    replace: Range,
};

// In many cases the items of an actual completion result share the same
// value for properties like `commitCharacters` or the range of a text
// edit. A completion list can therefore define item defaults which will
pub const CompletionItemDefaults = struct {
    // A default commit character set.
    commit_characters: ?[]const []const u8 = null,
    // A default edit range.
    edit_range: ?CompletionItemDefaultsEditRange = null,
    // A default insert text format.
    insert_text_format: ?InsertTextFormat = null,
    // A default insert text mode.
    insert_text_mode: ?InsertTextMode = null,
    // A default data value.
    data: ?json.Value = null,
};

// Specifies how fields from a completion item should be combined with those
// from `completionList.itemDefaults`.
pub const CompletionItemApplyKinds = struct {
    // Specifies whether commitCharacters on a completion will replace or be
    // merged with those in `completionList.itemDefaults.commitCharacters`.
    commit_characters: ?ApplyKind = null,
    // Specifies whether the `data` field on a completion will replace or
    // be merged with data from `completionList.itemDefaults.data`.
    data: ?ApplyKind = null,
};

// Completion options.
pub const CompletionOptions = struct {
    work_done_progress: ?bool = null,
    // Most tools trigger completion request automatically without explicitly requesting
    // it using a keyboard shortcut (e.g. Ctrl+Space). Typically they do so when the user
    // starts to type an identifier. For example if the user types `c` in a JavaScript file
    trigger_characters: ?[]const []const u8 = null,
    // The list of all possible characters that commit a completion. This field can be used
    // if clients don't support individual commit characters per completion item. See
    // `ClientCapabilities.textDocument.completion.completionItem.commitCharactersSupport`
    all_commit_characters: ?[]const []const u8 = null,
    // The server provides support to resolve additional
    // information for a completion item.
    resolve_provider: ?bool = null,
    // The server supports the following `CompletionItem` specific
    // capabilities.
    completion_item: ?ServerCompletionItemOptions = null,
};

// Hover options.
pub const HoverOptions = struct {
    work_done_progress: ?bool = null,
};

// Additional information about the context in which a signature help request was triggered.
pub const SignatureHelpContext = struct {
    // Action that caused signature help to be triggered.
    trigger_kind: SignatureHelpTriggerKind,
    // Character that caused signature help to be triggered.
    trigger_character: ?[]const u8 = null,
    // `true` if signature help was already showing when it was triggered.
    is_retrigger: bool,
    // The currently active `SignatureHelp`.
    active_signature_help: ?SignatureHelp = null,
};

// Represents the signature of something callable. A signature
// can have a label, like a function-name, a doc-comment, and
// a set of parameters.
pub const SignatureInformation = struct {
    // The label of this signature. Will be shown in
    // the UI.
    label: []const u8,
    // The human-readable doc-comment of this signature. Will be shown
    // in the UI but can be omitted.
    documentation: ?SignatureInformationDocumentation = null,
    // The parameters of this signature.
    parameters: ?[]const ParameterInformation = null,
    // The index of the active parameter.
    active_parameter: ?u32 = null,
};

// Server Capabilities for a {@link SignatureHelpRequest}.
pub const SignatureHelpOptions = struct {
    work_done_progress: ?bool = null,
    // List of characters that trigger signature help automatically.
    trigger_characters: ?[]const []const u8 = null,
    // List of characters that re-trigger signature help.
    retrigger_characters: ?[]const []const u8 = null,
};

// Server Capabilities for a {@link DefinitionRequest}.
pub const DefinitionOptions = struct {
    work_done_progress: ?bool = null,
};

// Value-object that contains additional information when
// requesting references.
pub const ReferenceContext = struct {
    // Include the declaration of the current symbol.
    include_declaration: bool,
};

// Reference options.
pub const ReferenceOptions = struct {
    work_done_progress: ?bool = null,
};

// Provider options for a {@link DocumentHighlightRequest}.
pub const DocumentHighlightOptions = struct {
    work_done_progress: ?bool = null,
};

// A base for all symbol information.
pub const BaseSymbolInformation = struct {
    // The name of this symbol.
    name: []const u8,
    // The kind of this symbol.
    kind: SymbolKind,
    // Tags for this symbol.
    tags: ?[]const SymbolTag = null,
    // The name of the symbol containing this symbol. This information is for
    // user interface purposes (e.g. to render a qualifier in the user interface
    // if necessary). It can't be used to re-infer a hierarchy for the document
    container_name: ?[]const u8 = null,
};

// Provider options for a {@link DocumentSymbolRequest}.
pub const DocumentSymbolOptions = struct {
    work_done_progress: ?bool = null,
    // A human-readable string that is shown when multiple outlines trees
    // are shown for the same document.
    label: ?[]const u8 = null,
};

// Contains additional diagnostic information about the context in which
// a {@link CodeActionProvider.provideCodeActions code action} is run.
pub const CodeActionContext = struct {
    // An array of diagnostics known on the client side overlapping the range provided to the
    // `textDocument/codeAction` request. They are provided so that the server knows which
    // errors are currently presented to the user for the given range. There is no guarantee
    diagnostics: []const Diagnostic,
    // Requested kind of actions to return.
    only: ?[]const []const u8 = null,
    // The reason why code actions were requested.
    trigger_kind: ?CodeActionTriggerKind = null,
};

// Captures why the code action is currently disabled.
pub const CodeActionDisabled = struct {
    // Human readable description of why the code action is currently disabled.
    reason: []const u8,
};

// Provider options for a {@link CodeActionRequest}.
pub const CodeActionOptions = struct {
    work_done_progress: ?bool = null,
    // CodeActionKinds that this server may return.
    code_action_kinds: ?[]const []const u8 = null,
    // Static documentation for a class of code actions.
    documentation: ?[]const CodeActionKindDocumentation = null,
    // The server provides support to resolve additional
    // information for a code action.
    resolve_provider: ?bool = null,
};

// Location with only uri and does not include range.
pub const LocationUriOnly = struct {
    uri: []const u8,
};

// Server capabilities for a {@link WorkspaceSymbolRequest}.
pub const WorkspaceSymbolOptions = struct {
    work_done_progress: ?bool = null,
    // The server provides support to resolve additional
    // information for a workspace symbol.
    resolve_provider: ?bool = null,
};

// Code Lens provider options of a {@link CodeLensRequest}.
pub const CodeLensOptions = struct {
    work_done_progress: ?bool = null,
    // Code lens has a resolve provider as well.
    resolve_provider: ?bool = null,
};

// Provider options for a {@link DocumentLinkRequest}.
pub const DocumentLinkOptions = struct {
    work_done_progress: ?bool = null,
    // Document links have a resolve provider as well.
    resolve_provider: ?bool = null,
};

// Value-object describing what options formatting should use.
pub const FormattingOptions = struct {
    // Size of a tab in spaces.
    tab_size: u32,
    // Prefer spaces over tabs.
    insert_spaces: bool,
    // Trim trailing whitespace on a line.
    trim_trailing_whitespace: ?bool = null,
    // Insert a newline character at the end of the file if one does not exist.
    insert_final_newline: ?bool = null,
    // Trim all newlines after the final newline at the end of the file.
    trim_final_newlines: ?bool = null,
};

// Provider options for a {@link DocumentFormattingRequest}.
pub const DocumentFormattingOptions = struct {
    work_done_progress: ?bool = null,
};

// Provider options for a {@link DocumentRangeFormattingRequest}.
pub const DocumentRangeFormattingOptions = struct {
    work_done_progress: ?bool = null,
    // Whether the server supports formatting multiple ranges at once.
    ranges_support: ?bool = null,
};

// Provider options for a {@link DocumentOnTypeFormattingRequest}.
pub const DocumentOnTypeFormattingOptions = struct {
    // A character on which formatting should be triggered, like `{`.
    first_trigger_character: []const u8,
    // More trigger characters.
    more_trigger_character: ?[]const []const u8 = null,
};

// Provider options for a {@link RenameRequest}.
pub const RenameOptions = struct {
    work_done_progress: ?bool = null,
    // Renames should be checked and tested before being executed.
    prepare_provider: ?bool = null,
};

pub const PrepareRenamePlaceholder = struct {
    range: Range,
    placeholder: []const u8,
};

pub const PrepareRenameDefaultBehavior = struct {
    default_behavior: bool,
};

// The server capabilities of a {@link ExecuteCommandRequest}.
pub const ExecuteCommandOptions = struct {
    work_done_progress: ?bool = null,
    // The commands to be executed on the server
    commands: []const []const u8,
};

// Additional data about a workspace edit.
pub const WorkspaceEditMetadata = struct {
    // Signal to the editor that this edit is a refactoring.
    is_refactoring: ?bool = null,
};

pub const WorkDoneProgressOptions = struct {
    work_done_progress: ?bool = null,
};

pub const SemanticTokensLegend = struct {
    // The token types a server uses.
    token_types: []const []const u8,
    // The token modifiers a server uses.
    token_modifiers: []const []const u8,
};

// Semantic tokens options to support deltas for full documents
pub const SemanticTokensFullDelta = struct {
    // The server supports deltas for full documents.
    delta: ?bool = null,
};

// A text document identifier to optionally denote a specific version of a text document.
pub const OptionalVersionedTextDocumentIdentifier = struct {
    // The text document's uri.
    uri: []const u8,
    // The version number of this document. If a versioned text document identifier
    // is sent from the server to the client and the file is not open in the editor
    // (the server has not received an open notification before) the server can send
    version: ?i32,
};

// A special text edit with an additional change annotation.
pub const AnnotatedTextEdit = struct {
    // The range of the text document to be manipulated. To insert
    // text into a document create a range where start === end.
    range: Range,
    // The string to be inserted. For delete operations use an
    // empty string.
    new_text: []const u8,
    // The actual identifier of the change annotation
    annotation_id: ChangeAnnotationIdentifier,
};

// An interactive text edit.
pub const SnippetTextEdit = struct {
    // The range of the text document to be manipulated.
    range: Range,
    // The snippet to be inserted.
    snippet: StringValue,
    // The actual identifier of the snippet edit.
    annotation_id: ?ChangeAnnotationIdentifier = null,
};

// A generic resource operation.
pub const ResourceOperation = struct {
    // The resource operation kind.
    kind: []const u8,
    // An optional annotation identifier describing the operation.
    annotation_id: ?ChangeAnnotationIdentifier = null,
};

// Options to create a file.
pub const CreateFileOptions = struct {
    // Overwrite existing file. Overwrite wins over `ignoreIfExists`
    overwrite: ?bool = null,
    // Ignore if exists.
    ignore_if_exists: ?bool = null,
};

// Rename file options
pub const RenameFileOptions = struct {
    // Overwrite target if existing. Overwrite wins over `ignoreIfExists`
    overwrite: ?bool = null,
    // Ignores if target exists.
    ignore_if_exists: ?bool = null,
};

// Delete file options
pub const DeleteFileOptions = struct {
    // Delete the content recursively if a folder is denoted.
    recursive: ?bool = null,
    // Ignore the operation if the file doesn't exist.
    ignore_if_not_exists: ?bool = null,
};

// A pattern to describe in which file operation requests or notifications
// the server is interested in receiving.
pub const FileOperationPattern = struct {
    // The glob pattern to match. Glob patterns can have the following syntax:
    // - `*` to match zero or more characters in a path segment
    // - `?` to match on one character in a path segment
    glob: []const u8,
    // Whether to match files or folders with this pattern.
    matches: ?[]const u8 = null,
    // Additional options used during matching.
    options: ?FileOperationPatternOptions = null,
};

// A diagnostic report with a full set of problems.
pub const FullDocumentDiagnosticReport = struct {
    // A full document diagnostic report.
    kind: []const u8 = "full",
    // An optional result id. If provided it will
    // be sent on the next diagnostic request for the
    // same document.
    result_id: ?[]const u8 = null,
    // The actual items.
    items: []const Diagnostic,
};

// A diagnostic report indicating that the last returned
// report is still accurate.
pub const UnchangedDocumentDiagnosticReport = struct {
    // A document diagnostic report indicating
    // no changes to the last result. A server can
    // only return `unchanged` if result ids are
    kind: []const u8 = "unchanged",
    // A result id which will be sent on the next
    // diagnostic request for the same document.
    result_id: []const u8,
};

// A full document diagnostic report for a workspace diagnostic result.
pub const WorkspaceFullDocumentDiagnosticReport = struct {
    // A full document diagnostic report.
    kind: []const u8 = "full",
    // An optional result id. If provided it will
    // be sent on the next diagnostic request for the
    // same document.
    result_id: ?[]const u8 = null,
    // The actual items.
    items: []const Diagnostic,
    // The URI for which diagnostic information is reported.
    uri: []const u8,
    // The version number for which the diagnostics are reported.
    // If the document is not marked as open `null` can be provided.
    version: ?i32,
};

// An unchanged document diagnostic report for a workspace diagnostic result.
pub const WorkspaceUnchangedDocumentDiagnosticReport = struct {
    // A document diagnostic report indicating
    // no changes to the last result. A server can
    // only return `unchanged` if result ids are
    kind: []const u8 = "unchanged",
    // A result id which will be sent on the next
    // diagnostic request for the same document.
    result_id: []const u8,
    // The URI for which diagnostic information is reported.
    uri: []const u8,
    // The version number for which the diagnostics are reported.
    // If the document is not marked as open `null` can be provided.
    version: ?i32,
};

// A notebook cell.
pub const NotebookCell = struct {
    // The cell's kind
    kind: NotebookCellKind,
    // The URI of the cell's text document
    // content.
    document: []const u8,
    // Additional metadata stored with the cell.
    metadata: ?json.Value = null,
    // Additional execution summary information
    // if supported by the client.
    execution_summary: ?ExecutionSummary = null,
};

pub const NotebookDocumentFilterWithNotebook = struct {
    // The notebook to be synced If a string
    // value is provided it matches against the
    // notebook type. '*' matches every notebook.
    notebook: NotebookDocumentFilterWithNotebookNotebook,
    // The cells of the matching notebook to be synced.
    cells: ?[]const NotebookCellLanguage = null,
};

pub const NotebookDocumentFilterWithCells = struct {
    // The notebook to be synced If a string
    // value is provided it matches against the
    // notebook type. '*' matches every notebook.
    notebook: ?NotebookDocumentFilterWithCellsNotebook = null,
    // The cells of the matching notebook to be synced.
    cells: []const NotebookCellLanguage,
};

// Cell changes to a notebook document.
pub const NotebookDocumentCellChanges = struct {
    // Changes to the cell structure to add or
    // remove cells.
    structure: ?NotebookDocumentCellChangeStructure = null,
    // Changes to notebook cells properties like its
    // kind, execution summary or metadata.
    data: ?[]const NotebookCell = null,
    // Changes to the text content of notebook cells.
    text_content: ?[]const NotebookDocumentCellContentChanges = null,
};

// Describes the currently selected completion item.
pub const SelectedCompletionInfo = struct {
    // The range that will be replaced if this completion item is accepted.
    range: Range,
    // The text the range will be replaced with if this completion is accepted.
    text: []const u8,
};

// Information about the client
pub const ClientInfo = struct {
    // The name of the client as defined by the client.
    name: []const u8,
    // The client's version as defined by the client.
    version: ?[]const u8 = null,
};

// Defines the capabilities provided by the client.
pub const ClientCapabilities = struct {
    // Workspace specific client capabilities.
    workspace: ?WorkspaceClientCapabilities = null,
    // Text document specific client capabilities.
    text_document: ?TextDocumentClientCapabilities = null,
    // Capabilities specific to the notebook document support.
    notebook_document: ?NotebookDocumentClientCapabilities = null,
    // Window specific client capabilities.
    window: ?WindowClientCapabilities = null,
    // General client capabilities.
    general: ?GeneralClientCapabilities = null,
    // Experimental client capabilities.
    experimental: ?json.Value = null,
};

pub const TextDocumentSyncOptions = struct {
    // Open and close notifications are sent to the server. If omitted open close notification should not
    // be sent.
    open_close: ?bool = null,
    // Change notifications are sent to the server. See TextDocumentSyncKind.None, TextDocumentSyncKind.Full
    // and TextDocumentSyncKind.Incremental. If omitted it defaults to TextDocumentSyncKind.None.
    change: ?TextDocumentSyncKind = null,
    // If present will save notifications are sent to the server. If omitted the notification should not be
    // sent.
    will_save: ?bool = null,
    // If present will save wait until requests are sent to the server. If omitted the request should not be
    // sent.
    will_save_wait_until: ?bool = null,
    // If present save notifications are sent to the server. If omitted the notification should not be
    // sent.
    save: ?TextDocumentSyncOptionsSave = null,
};

// Defines workspace specific capabilities of the server.
pub const WorkspaceOptions = struct {
    // The server supports workspace folder.
    workspace_folders: ?WorkspaceFoldersServerCapabilities = null,
    // The server is interested in notifications/requests for operations on files.
    file_operations: ?FileOperationOptions = null,
    // The server supports the `workspace/textDocumentContent` request.
    text_document_content: ?WorkspaceOptionsTextDocumentContent = null,
};

pub const TextDocumentContentChangePartial = struct {
    // The range of the document that changed.
    range: Range,
    // The optional length of the range that got replaced.
    range_length: ?u32 = null,
    // The new text for the provided range.
    text: []const u8,
};

pub const TextDocumentContentChangeWholeDocument = struct {
    // The new text of the whole document.
    text: []const u8,
};

// Structure to capture a description for an error code.
pub const CodeDescription = struct {
    // An URI to open with more information about the diagnostic error.
    href: []const u8,
};

// Represents a related message and source code location for a diagnostic. This should be
// used to point to code locations that cause or related to a diagnostics, e.g when duplicating
// a symbol in a scope.
pub const DiagnosticRelatedInformation = struct {
    // The location of this related diagnostic information.
    location: Location,
    // The message of this related diagnostic information.
    message: []const u8,
};

// Edit range variant that includes ranges for insert and replace operations.
pub const EditRangeWithInsertReplace = struct {
    insert: Range,
    replace: Range,
};

pub const ServerCompletionItemOptions = struct {
    // The server has support for completion item label
    // details (see also `CompletionItemLabelDetails`) when
    // receiving a completion item in a resolve call.
    label_details_support: ?bool = null,
};

pub const MarkedStringWithLanguage = struct {
    language: []const u8,
    value: []const u8,
};

// Represents a parameter of a callable-signature. A parameter can
// have a label and a doc-comment.
pub const ParameterInformation = struct {
    // The label of this parameter information.
    label: ParameterInformationLabel,
    // The human-readable doc-comment of this parameter. Will be shown
    // in the UI but can be omitted.
    documentation: ?ParameterInformationDocumentation = null,
};

// Documentation for a class of code actions.
pub const CodeActionKindDocumentation = struct {
    // The kind of the code action being documented.
    kind: []const u8,
    // Command that is ued to display the documentation to the user.
    command: Command,
};

// Matching options for the file operation pattern.
pub const FileOperationPatternOptions = struct {
    // The pattern should be matched ignoring casing.
    ignore_case: ?bool = null,
};

pub const ExecutionSummary = struct {
    // A strict monotonically increasing value
    // indicating the execution order of a cell
    // inside a notebook.
    execution_order: u32,
    // Whether the execution was successful or
    // not if known by the client.
    success: ?bool = null,
};

pub const NotebookCellLanguage = struct {
    language: []const u8,
};

// Structural changes to cells in a notebook document.
pub const NotebookDocumentCellChangeStructure = struct {
    // The change to the cell array.
    array: NotebookCellArrayChange,
    // Additional opened cell text documents.
    did_open: ?[]const TextDocumentItem = null,
    // Additional closed cell text documents.
    did_close: ?[]const TextDocumentIdentifier = null,
};

// Content changes to a cell in a notebook document.
pub const NotebookDocumentCellContentChanges = struct {
    document: VersionedTextDocumentIdentifier,
    changes: []const TextDocumentContentChangeEvent,
};

// Workspace specific client capabilities.
pub const WorkspaceClientCapabilities = struct {
    // The client supports applying batch edits
    // to the workspace by supporting the request
    // 'workspace/applyEdit'
    apply_edit: ?bool = null,
    // Capabilities specific to `WorkspaceEdit`s.
    workspace_edit: ?WorkspaceEditClientCapabilities = null,
    // Capabilities specific to the `workspace/didChangeConfiguration` notification.
    did_change_configuration: ?DidChangeConfigurationClientCapabilities = null,
    // Capabilities specific to the `workspace/didChangeWatchedFiles` notification.
    did_change_watched_files: ?DidChangeWatchedFilesClientCapabilities = null,
    // Capabilities specific to the `workspace/symbol` request.
    symbol: ?WorkspaceSymbolClientCapabilities = null,
    // Capabilities specific to the `workspace/executeCommand` request.
    execute_command: ?ExecuteCommandClientCapabilities = null,
    // The client has support for workspace folders.
    workspace_folders: ?bool = null,
    // The client supports `workspace/configuration` requests.
    configuration: ?bool = null,
    // Capabilities specific to the semantic token requests scoped to the
    // workspace.
    semantic_tokens: ?SemanticTokensWorkspaceClientCapabilities = null,
    // Capabilities specific to the code lens requests scoped to the
    // workspace.
    code_lens: ?CodeLensWorkspaceClientCapabilities = null,
    // The client has support for file notifications/requests for user operations on files.
    file_operations: ?FileOperationClientCapabilities = null,
    // Capabilities specific to the inline values requests scoped to the
    // workspace.
    inline_value: ?InlineValueWorkspaceClientCapabilities = null,
    // Capabilities specific to the inlay hint requests scoped to the
    // workspace.
    inlay_hint: ?InlayHintWorkspaceClientCapabilities = null,
    // Capabilities specific to the diagnostic requests scoped to the
    // workspace.
    diagnostics: ?DiagnosticWorkspaceClientCapabilities = null,
    // Capabilities specific to the folding range requests scoped to the workspace.
    folding_range: ?FoldingRangeWorkspaceClientCapabilities = null,
    // Capabilities specific to the `workspace/textDocumentContent` request.
    text_document_content: ?TextDocumentContentClientCapabilities = null,
};

// Text document specific client capabilities.
pub const TextDocumentClientCapabilities = struct {
    // Defines which synchronization capabilities the client supports.
    synchronization: ?TextDocumentSyncClientCapabilities = null,
    // Defines which filters the client supports.
    filters: ?TextDocumentFilterClientCapabilities = null,
    // Capabilities specific to the `textDocument/completion` request.
    completion: ?CompletionClientCapabilities = null,
    // Capabilities specific to the `textDocument/hover` request.
    hover: ?HoverClientCapabilities = null,
    // Capabilities specific to the `textDocument/signatureHelp` request.
    signature_help: ?SignatureHelpClientCapabilities = null,
    // Capabilities specific to the `textDocument/declaration` request.
    declaration: ?DeclarationClientCapabilities = null,
    // Capabilities specific to the `textDocument/definition` request.
    definition: ?DefinitionClientCapabilities = null,
    // Capabilities specific to the `textDocument/typeDefinition` request.
    type_definition: ?TypeDefinitionClientCapabilities = null,
    // Capabilities specific to the `textDocument/implementation` request.
    implementation: ?ImplementationClientCapabilities = null,
    // Capabilities specific to the `textDocument/references` request.
    references: ?ReferenceClientCapabilities = null,
    // Capabilities specific to the `textDocument/documentHighlight` request.
    document_highlight: ?DocumentHighlightClientCapabilities = null,
    // Capabilities specific to the `textDocument/documentSymbol` request.
    document_symbol: ?DocumentSymbolClientCapabilities = null,
    // Capabilities specific to the `textDocument/codeAction` request.
    code_action: ?CodeActionClientCapabilities = null,
    // Capabilities specific to the `textDocument/codeLens` request.
    code_lens: ?CodeLensClientCapabilities = null,
    // Capabilities specific to the `textDocument/documentLink` request.
    document_link: ?DocumentLinkClientCapabilities = null,
    // Capabilities specific to the `textDocument/documentColor` and the
    // `textDocument/colorPresentation` request.
    color_provider: ?DocumentColorClientCapabilities = null,
    // Capabilities specific to the `textDocument/formatting` request.
    formatting: ?DocumentFormattingClientCapabilities = null,
    // Capabilities specific to the `textDocument/rangeFormatting` request.
    range_formatting: ?DocumentRangeFormattingClientCapabilities = null,
    // Capabilities specific to the `textDocument/onTypeFormatting` request.
    on_type_formatting: ?DocumentOnTypeFormattingClientCapabilities = null,
    // Capabilities specific to the `textDocument/rename` request.
    rename: ?RenameClientCapabilities = null,
    // Capabilities specific to the `textDocument/foldingRange` request.
    folding_range: ?FoldingRangeClientCapabilities = null,
    // Capabilities specific to the `textDocument/selectionRange` request.
    selection_range: ?SelectionRangeClientCapabilities = null,
    // Capabilities specific to the `textDocument/publishDiagnostics` notification.
    publish_diagnostics: ?PublishDiagnosticsClientCapabilities = null,
    // Capabilities specific to the various call hierarchy requests.
    call_hierarchy: ?CallHierarchyClientCapabilities = null,
    // Capabilities specific to the various semantic token request.
    semantic_tokens: ?SemanticTokensClientCapabilities = null,
    // Capabilities specific to the `textDocument/linkedEditingRange` request.
    linked_editing_range: ?LinkedEditingRangeClientCapabilities = null,
    // Client capabilities specific to the `textDocument/moniker` request.
    moniker: ?MonikerClientCapabilities = null,
    // Capabilities specific to the various type hierarchy requests.
    type_hierarchy: ?TypeHierarchyClientCapabilities = null,
    // Capabilities specific to the `textDocument/inlineValue` request.
    inline_value: ?InlineValueClientCapabilities = null,
    // Capabilities specific to the `textDocument/inlayHint` request.
    inlay_hint: ?InlayHintClientCapabilities = null,
    // Capabilities specific to the diagnostic pull model.
    diagnostic: ?DiagnosticClientCapabilities = null,
    // Client capabilities specific to inline completions.
    inline_completion: ?InlineCompletionClientCapabilities = null,
};

// Capabilities specific to the notebook document support.
pub const NotebookDocumentClientCapabilities = struct {
    // Capabilities specific to notebook document synchronization
    synchronization: NotebookDocumentSyncClientCapabilities,
};

pub const WindowClientCapabilities = struct {
    // It indicates whether the client supports server initiated
    // progress using the `window/workDoneProgress/create` request.
    work_done_progress: ?bool = null,
    // Capabilities specific to the showMessage request.
    show_message: ?ShowMessageRequestClientCapabilities = null,
    // Capabilities specific to the showDocument request.
    show_document: ?ShowDocumentClientCapabilities = null,
};

// General client capabilities.
pub const GeneralClientCapabilities = struct {
    // Client capability that signals how the client
    // handles stale requests (e.g. a request
    // for which the client will not process the response
    stale_request_support: ?StaleRequestSupportOptions = null,
    // Client capabilities specific to regular expressions.
    regular_expressions: ?RegularExpressionsClientCapabilities = null,
    // Client capabilities specific to the client's markdown parser.
    markdown: ?MarkdownClientCapabilities = null,
    // The position encodings supported by the client. Client and server
    // have to agree on the same position encoding to ensure that offsets
    // (e.g. character position in a line) are interpreted the same on both
    position_encodings: ?[]const []const u8 = null,
};

pub const WorkspaceFoldersServerCapabilities = struct {
    // The server has support for workspace folders
    supported: ?bool = null,
    // Whether the server wants to receive workspace folder
    // change notifications.
    change_notifications: ?WorkspaceFoldersServerCapabilitiesChangeNotifications = null,
};

// Options for notifications/requests for user operations on files.
pub const FileOperationOptions = struct {
    // The server is interested in receiving didCreateFiles notifications.
    did_create: ?FileOperationRegistrationOptions = null,
    // The server is interested in receiving willCreateFiles requests.
    will_create: ?FileOperationRegistrationOptions = null,
    // The server is interested in receiving didRenameFiles notifications.
    did_rename: ?FileOperationRegistrationOptions = null,
    // The server is interested in receiving willRenameFiles requests.
    will_rename: ?FileOperationRegistrationOptions = null,
    // The server is interested in receiving didDeleteFiles file notifications.
    did_delete: ?FileOperationRegistrationOptions = null,
    // The server is interested in receiving willDeleteFiles file requests.
    will_delete: ?FileOperationRegistrationOptions = null,
};

// A notebook cell text document filter denotes a cell text
// document by different properties.
pub const NotebookCellTextDocumentFilter = struct {
    // A filter that matches against the notebook
    // containing the notebook cell. If a string
    // value is provided it matches against the
    notebook: NotebookCellTextDocumentFilterNotebook,
    // A language id like `python`.
    language: ?[]const u8 = null,
};

// A relative pattern is a helper to construct glob patterns that are matched
// relatively to a base URI. The common value for a `baseUri` is a workspace
// folder root, but it can be another absolute URI as well.
pub const RelativePattern = struct {
    // A workspace folder or a base URI to which this pattern will be matched
    // against relatively.
    base_uri: RelativePatternBaseUri,
    // The actual glob pattern;
    pattern: Pattern,
};

// A notebook document filter where `notebookType` is required field.
pub const NotebookDocumentFilterNotebookType = struct {
    // The type of the enclosing notebook.
    notebook_type: []const u8,
    // A Uri {@link Uri.scheme scheme}, like `file` or `untitled`.
    scheme: ?[]const u8 = null,
    // A glob pattern.
    pattern: ?GlobPattern = null,
};

// A notebook document filter where `scheme` is required field.
pub const NotebookDocumentFilterScheme = struct {
    // The type of the enclosing notebook.
    notebook_type: ?[]const u8 = null,
    // A Uri {@link Uri.scheme scheme}, like `file` or `untitled`.
    scheme: []const u8,
    // A glob pattern.
    pattern: ?GlobPattern = null,
};

// A notebook document filter where `pattern` is required field.
pub const NotebookDocumentFilterPattern = struct {
    // The type of the enclosing notebook.
    notebook_type: ?[]const u8 = null,
    // A Uri {@link Uri.scheme scheme}, like `file` or `untitled`.
    scheme: ?[]const u8 = null,
    // A glob pattern.
    pattern: GlobPattern,
};

// A change describing how to move a `NotebookCell`
// array from state S to S'.
pub const NotebookCellArrayChange = struct {
    // The start oftest of the cell that changed.
    start: u32,
    // The deleted cells
    delete_count: u32,
    // The new cells, if any
    cells: ?[]const NotebookCell = null,
};

pub const WorkspaceEditClientCapabilities = struct {
    // The client supports versioned document changes in `WorkspaceEdit`s
    document_changes: ?bool = null,
    // The resource operations the client supports. Clients should at least
    // support 'create', 'rename' and 'delete' files and folders.
    resource_operations: ?[]const []const u8 = null,
    // The failure handling strategy of a client if applying the workspace edit
    // fails.
    failure_handling: ?[]const u8 = null,
    // Whether the client normalizes line endings to the client specific
    // setting.
    // If set to `true` the client will normalize line ending characters
    normalizes_line_endings: ?bool = null,
    // Whether the client in general supports change annotations on text edits,
    // create file, rename file and delete file changes.
    change_annotation_support: ?ChangeAnnotationsSupportOptions = null,
    // Whether the client supports `WorkspaceEditMetadata` in `WorkspaceEdit`s.
    metadata_support: ?bool = null,
    // Whether the client supports snippets as text edits.
    snippet_edit_support: ?bool = null,
};

pub const DidChangeConfigurationClientCapabilities = struct {
    // Did change configuration notification supports dynamic registration.
    dynamic_registration: ?bool = null,
};

pub const DidChangeWatchedFilesClientCapabilities = struct {
    // Did change watched files notification supports dynamic registration. Please note
    // that the current protocol doesn't support static configuration for file changes
    // from the server side.
    dynamic_registration: ?bool = null,
    // Whether the client has support for {@link  RelativePattern relative pattern}
    // or not.
    relative_pattern_support: ?bool = null,
};

// Client capabilities for a {@link WorkspaceSymbolRequest}.
pub const WorkspaceSymbolClientCapabilities = struct {
    // Symbol request supports dynamic registration.
    dynamic_registration: ?bool = null,
    // Specific capabilities for the `SymbolKind` in the `workspace/symbol` request.
    symbol_kind: ?ClientSymbolKindOptions = null,
    // The client supports tags on `SymbolInformation`.
    // Clients supporting tags have to handle unknown tags gracefully.
    tag_support: ?ClientSymbolTagOptions = null,
    // The client support partial workspace symbols. The client will send the
    // request `workspaceSymbol/resolve` to the server to resolve additional
    // properties.
    resolve_support: ?ClientSymbolResolveOptions = null,
};

// The client capabilities of a {@link ExecuteCommandRequest}.
pub const ExecuteCommandClientCapabilities = struct {
    // Execute command supports dynamic registration.
    dynamic_registration: ?bool = null,
};

pub const SemanticTokensWorkspaceClientCapabilities = struct {
    // Whether the client implementation supports a refresh request sent from
    // the server to the client.
    refresh_support: ?bool = null,
};

pub const CodeLensWorkspaceClientCapabilities = struct {
    // Whether the client implementation supports a refresh request sent from the
    // server to the client.
    refresh_support: ?bool = null,
};

// Capabilities relating to events from file operations by the user in the client.
pub const FileOperationClientCapabilities = struct {
    // Whether the client supports dynamic registration for file requests/notifications.
    dynamic_registration: ?bool = null,
    // The client has support for sending didCreateFiles notifications.
    did_create: ?bool = null,
    // The client has support for sending willCreateFiles requests.
    will_create: ?bool = null,
    // The client has support for sending didRenameFiles notifications.
    did_rename: ?bool = null,
    // The client has support for sending willRenameFiles requests.
    will_rename: ?bool = null,
    // The client has support for sending didDeleteFiles notifications.
    did_delete: ?bool = null,
    // The client has support for sending willDeleteFiles requests.
    will_delete: ?bool = null,
};

// Client workspace capabilities specific to inline values.
pub const InlineValueWorkspaceClientCapabilities = struct {
    // Whether the client implementation supports a refresh request sent from the
    // server to the client.
    refresh_support: ?bool = null,
};

// Client workspace capabilities specific to inlay hints.
pub const InlayHintWorkspaceClientCapabilities = struct {
    // Whether the client implementation supports a refresh request sent from
    // the server to the client.
    refresh_support: ?bool = null,
};

// Workspace client capabilities specific to diagnostic pull requests.
pub const DiagnosticWorkspaceClientCapabilities = struct {
    // Whether the client implementation supports a refresh request sent from
    // the server to the client.
    refresh_support: ?bool = null,
};

// Client workspace capabilities specific to folding ranges
pub const FoldingRangeWorkspaceClientCapabilities = struct {
    // Whether the client implementation supports a refresh request sent from the
    // server to the client.
    refresh_support: ?bool = null,
};

// Client capabilities for a text document content provider.
pub const TextDocumentContentClientCapabilities = struct {
    // Text document content provider supports dynamic registration.
    dynamic_registration: ?bool = null,
};

pub const TextDocumentSyncClientCapabilities = struct {
    // Whether text document synchronization supports dynamic registration.
    dynamic_registration: ?bool = null,
    // The client supports sending will save notifications.
    will_save: ?bool = null,
    // The client supports sending a will save request and
    // waits for a response providing text edits which will
    // be applied to the document before it is saved.
    will_save_wait_until: ?bool = null,
    // The client supports did save notifications.
    did_save: ?bool = null,
};

pub const TextDocumentFilterClientCapabilities = struct {
    // The client supports Relative Patterns.
    relative_pattern_support: ?bool = null,
};

// Completion client capabilities
pub const CompletionClientCapabilities = struct {
    // Whether completion supports dynamic registration.
    dynamic_registration: ?bool = null,
    // The client supports the following `CompletionItem` specific
    // capabilities.
    completion_item: ?ClientCompletionItemOptions = null,
    // The client supports the following completion item kinds.
    completion_item_kind: ?ClientCompletionItemOptionsKind = null,
    // Defines how the client handles whitespace and indentation
    // when accepting a completion item that uses multi line
    // text in either `insertText` or `textEdit`.
    insert_text_mode: ?InsertTextMode = null,
    // The client supports to send additional context information for a
    // `textDocument/completion` request.
    context_support: ?bool = null,
    // The client supports the following `CompletionList` specific
    // capabilities.
    completion_list: ?CompletionListCapabilities = null,
};

pub const HoverClientCapabilities = struct {
    // Whether hover supports dynamic registration.
    dynamic_registration: ?bool = null,
    // Client supports the following content formats for the content
    // property. The order describes the preferred format of the client.
    content_format: ?[]const []const u8 = null,
};

// Client Capabilities for a {@link SignatureHelpRequest}.
pub const SignatureHelpClientCapabilities = struct {
    // Whether signature help supports dynamic registration.
    dynamic_registration: ?bool = null,
    // The client supports the following `SignatureInformation`
    // specific properties.
    signature_information: ?ClientSignatureInformationOptions = null,
    // The client supports to send additional context information for a
    // `textDocument/signatureHelp` request. A client that opts into
    // contextSupport will also support the `retriggerCharacters` on
    context_support: ?bool = null,
};

pub const DeclarationClientCapabilities = struct {
    // Whether declaration supports dynamic registration. If this is set to `true`
    // the client supports the new `DeclarationRegistrationOptions` return value
    // for the corresponding server capability as well.
    dynamic_registration: ?bool = null,
    // The client supports additional metadata in the form of declaration links.
    link_support: ?bool = null,
};

// Client Capabilities for a {@link DefinitionRequest}.
pub const DefinitionClientCapabilities = struct {
    // Whether definition supports dynamic registration.
    dynamic_registration: ?bool = null,
    // The client supports additional metadata in the form of definition links.
    link_support: ?bool = null,
};

// Since 3.6.0
pub const TypeDefinitionClientCapabilities = struct {
    // Whether implementation supports dynamic registration. If this is set to `true`
    // the client supports the new `TypeDefinitionRegistrationOptions` return value
    // for the corresponding server capability as well.
    dynamic_registration: ?bool = null,
    // The client supports additional metadata in the form of definition links.
    link_support: ?bool = null,
};

pub const ImplementationClientCapabilities = struct {
    // Whether implementation supports dynamic registration. If this is set to `true`
    // the client supports the new `ImplementationRegistrationOptions` return value
    // for the corresponding server capability as well.
    dynamic_registration: ?bool = null,
    // The client supports additional metadata in the form of definition links.
    link_support: ?bool = null,
};

// Client Capabilities for a {@link ReferencesRequest}.
pub const ReferenceClientCapabilities = struct {
    // Whether references supports dynamic registration.
    dynamic_registration: ?bool = null,
};

// Client Capabilities for a {@link DocumentHighlightRequest}.
pub const DocumentHighlightClientCapabilities = struct {
    // Whether document highlight supports dynamic registration.
    dynamic_registration: ?bool = null,
};

// Client Capabilities for a {@link DocumentSymbolRequest}.
pub const DocumentSymbolClientCapabilities = struct {
    // Whether document symbol supports dynamic registration.
    dynamic_registration: ?bool = null,
    // Specific capabilities for the `SymbolKind` in the
    // `textDocument/documentSymbol` request.
    symbol_kind: ?ClientSymbolKindOptions = null,
    // The client supports hierarchical document symbols.
    hierarchical_document_symbol_support: ?bool = null,
    // The client supports tags on `SymbolInformation`. Tags are supported on
    // `DocumentSymbol` if `hierarchicalDocumentSymbolSupport` is set to true.
    // Clients supporting tags have to handle unknown tags gracefully.
    tag_support: ?ClientSymbolTagOptions = null,
    // The client supports an additional label presented in the UI when
    // registering a document symbol provider.
    label_support: ?bool = null,
};

// The Client Capabilities of a {@link CodeActionRequest}.
pub const CodeActionClientCapabilities = struct {
    // Whether code action supports dynamic registration.
    dynamic_registration: ?bool = null,
    // The client support code action literals of type `CodeAction` as a valid
    // response of the `textDocument/codeAction` request. If the property is not
    // set the request can only return `Command` literals.
    code_action_literal_support: ?ClientCodeActionLiteralOptions = null,
    // Whether code action supports the `isPreferred` property.
    is_preferred_support: ?bool = null,
    // Whether code action supports the `disabled` property.
    disabled_support: ?bool = null,
    // Whether code action supports the `data` property which is
    // preserved between a `textDocument/codeAction` and a
    // `codeAction/resolve` request.
    data_support: ?bool = null,
    // Whether the client supports resolving additional code action
    // properties via a separate `codeAction/resolve` request.
    resolve_support: ?ClientCodeActionResolveOptions = null,
    // Whether the client honors the change annotations in
    // text edits and resource operations returned via the
    // `CodeAction#edit` property by for example presenting
    honors_change_annotations: ?bool = null,
    // Whether the client supports documentation for a class of
    // code actions.
    documentation_support: ?bool = null,
    // Client supports the tag property on a code action. Clients
    // supporting tags have to handle unknown tags gracefully.
    tag_support: ?CodeActionTagOptions = null,
};

// The client capabilities  of a {@link CodeLensRequest}.
pub const CodeLensClientCapabilities = struct {
    // Whether code lens supports dynamic registration.
    dynamic_registration: ?bool = null,
    // Whether the client supports resolving additional code lens
    // properties via a separate `codeLens/resolve` request.
    resolve_support: ?ClientCodeLensResolveOptions = null,
};

// The client capabilities of a {@link DocumentLinkRequest}.
pub const DocumentLinkClientCapabilities = struct {
    // Whether document link supports dynamic registration.
    dynamic_registration: ?bool = null,
    // Whether the client supports the `tooltip` property on `DocumentLink`.
    tooltip_support: ?bool = null,
};

pub const DocumentColorClientCapabilities = struct {
    // Whether implementation supports dynamic registration. If this is set to `true`
    // the client supports the new `DocumentColorRegistrationOptions` return value
    // for the corresponding server capability as well.
    dynamic_registration: ?bool = null,
};

// Client capabilities of a {@link DocumentFormattingRequest}.
pub const DocumentFormattingClientCapabilities = struct {
    // Whether formatting supports dynamic registration.
    dynamic_registration: ?bool = null,
};

// Client capabilities of a {@link DocumentRangeFormattingRequest}.
pub const DocumentRangeFormattingClientCapabilities = struct {
    // Whether range formatting supports dynamic registration.
    dynamic_registration: ?bool = null,
    // Whether the client supports formatting multiple ranges at once.
    ranges_support: ?bool = null,
};

// Client capabilities of a {@link DocumentOnTypeFormattingRequest}.
pub const DocumentOnTypeFormattingClientCapabilities = struct {
    // Whether on type formatting supports dynamic registration.
    dynamic_registration: ?bool = null,
};

pub const RenameClientCapabilities = struct {
    // Whether rename supports dynamic registration.
    dynamic_registration: ?bool = null,
    // Client supports testing for validity of rename operations
    // before execution.
    prepare_support: ?bool = null,
    // Client supports the default behavior result.
    prepare_support_default_behavior: ?PrepareSupportDefaultBehavior = null,
    // Whether the client honors the change annotations in
    // text edits and resource operations returned via the
    // rename request's workspace edit by for example presenting
    honors_change_annotations: ?bool = null,
};

pub const FoldingRangeClientCapabilities = struct {
    // Whether implementation supports dynamic registration for folding range
    // providers. If this is set to `true` the client supports the new
    // `FoldingRangeRegistrationOptions` return value for the corresponding
    dynamic_registration: ?bool = null,
    // The maximum number of folding ranges that the client prefers to receive
    // per document. The value serves as a hint, servers are free to follow the
    // limit.
    range_limit: ?u32 = null,
    // If set, the client signals that it only supports folding complete lines.
    // If set, client will ignore specified `startCharacter` and `endCharacter`
    // properties in a FoldingRange.
    line_folding_only: ?bool = null,
    // Specific options for the folding range kind.
    folding_range_kind: ?ClientFoldingRangeKindOptions = null,
    // Specific options for the folding range.
    folding_range: ?ClientFoldingRangeOptions = null,
};

pub const SelectionRangeClientCapabilities = struct {
    // Whether implementation supports dynamic registration for selection range providers. If this is set to `true`
    // the client supports the new `SelectionRangeRegistrationOptions` return value for the corresponding server
    // capability as well.
    dynamic_registration: ?bool = null,
};

// The publish diagnostic client capabilities.
pub const PublishDiagnosticsClientCapabilities = struct {
    // Whether the clients accepts diagnostics with related information.
    related_information: ?bool = null,
    // Client supports the tag property to provide meta data about a diagnostic.
    // Clients supporting tags have to handle unknown tags gracefully.
    tag_support: ?ClientDiagnosticsTagOptions = null,
    // Client supports a codeDescription property
    code_description_support: ?bool = null,
    // Whether code action supports the `data` property which is
    // preserved between a `textDocument/publishDiagnostics` and
    // `textDocument/codeAction` request.
    data_support: ?bool = null,
    // Whether the client interprets the version property of the
    // `textDocument/publishDiagnostics` notification's parameter.
    version_support: ?bool = null,
};

pub const CallHierarchyClientCapabilities = struct {
    // Whether implementation supports dynamic registration. If this is set to `true`
    // the client supports the new `(TextDocumentRegistrationOptions & StaticRegistrationOptions)`
    // return value for the corresponding server capability as well.
    dynamic_registration: ?bool = null,
};

pub const SemanticTokensClientCapabilities = struct {
    // Whether implementation supports dynamic registration. If this is set to `true`
    // the client supports the new `(TextDocumentRegistrationOptions & StaticRegistrationOptions)`
    // return value for the corresponding server capability as well.
    dynamic_registration: ?bool = null,
    // Which requests the client supports and might send to the server
    // depending on the server's capability. Please note that clients might not
    // show semantic tokens or degrade some of the user experience if a range
    requests: ClientSemanticTokensRequestOptions,
    // The token types that the client supports.
    token_types: []const []const u8,
    // The token modifiers that the client supports.
    token_modifiers: []const []const u8,
    // The token formats the clients supports.
    formats: []const []const u8,
    // Whether the client supports tokens that can overlap each other.
    overlapping_token_support: ?bool = null,
    // Whether the client supports tokens that can span multiple lines.
    multiline_token_support: ?bool = null,
    // Whether the client allows the server to actively cancel a
    // semantic token request, e.g. supports returning
    // LSPErrorCodes.ServerCancelled. If a server does the client
    server_cancel_support: ?bool = null,
    // Whether the client uses semantic tokens to augment existing
    // syntax tokens. If set to `true` client side created syntax
    // tokens and semantic tokens are both used for colorization. If
    augments_syntax_tokens: ?bool = null,
};

// Client capabilities for the linked editing range request.
pub const LinkedEditingRangeClientCapabilities = struct {
    // Whether implementation supports dynamic registration. If this is set to `true`
    // the client supports the new `(TextDocumentRegistrationOptions & StaticRegistrationOptions)`
    // return value for the corresponding server capability as well.
    dynamic_registration: ?bool = null,
};

// Client capabilities specific to the moniker request.
pub const MonikerClientCapabilities = struct {
    // Whether moniker supports dynamic registration. If this is set to `true`
    // the client supports the new `MonikerRegistrationOptions` return value
    // for the corresponding server capability as well.
    dynamic_registration: ?bool = null,
};

pub const TypeHierarchyClientCapabilities = struct {
    // Whether implementation supports dynamic registration. If this is set to `true`
    // the client supports the new `(TextDocumentRegistrationOptions & StaticRegistrationOptions)`
    // return value for the corresponding server capability as well.
    dynamic_registration: ?bool = null,
};

// Client capabilities specific to inline values.
pub const InlineValueClientCapabilities = struct {
    // Whether implementation supports dynamic registration for inline value providers.
    dynamic_registration: ?bool = null,
};

// Inlay hint client capabilities.
pub const InlayHintClientCapabilities = struct {
    // Whether inlay hints support dynamic registration.
    dynamic_registration: ?bool = null,
    // Indicates which properties a client can resolve lazily on an inlay
    // hint.
    resolve_support: ?ClientInlayHintResolveOptions = null,
};

// Client capabilities specific to diagnostic pull requests.
pub const DiagnosticClientCapabilities = struct {
    // Whether the clients accepts diagnostics with related information.
    related_information: ?bool = null,
    // Client supports the tag property to provide meta data about a diagnostic.
    // Clients supporting tags have to handle unknown tags gracefully.
    tag_support: ?ClientDiagnosticsTagOptions = null,
    // Client supports a codeDescription property
    code_description_support: ?bool = null,
    // Whether code action supports the `data` property which is
    // preserved between a `textDocument/publishDiagnostics` and
    // `textDocument/codeAction` request.
    data_support: ?bool = null,
    // Whether implementation supports dynamic registration. If this is set to `true`
    // the client supports the new `(TextDocumentRegistrationOptions & StaticRegistrationOptions)`
    // return value for the corresponding server capability as well.
    dynamic_registration: ?bool = null,
    // Whether the clients supports related documents for document diagnostic pulls.
    related_document_support: ?bool = null,
    // Whether the client supports `MarkupContent` in diagnostic messages.
    markup_message_support: ?bool = null,
};

// Client capabilities specific to inline completions.
pub const InlineCompletionClientCapabilities = struct {
    // Whether implementation supports dynamic registration for inline completion providers.
    dynamic_registration: ?bool = null,
};

// Notebook specific client capabilities.
pub const NotebookDocumentSyncClientCapabilities = struct {
    // Whether implementation supports dynamic registration. If this is
    // set to `true` the client supports the new
    // `(TextDocumentRegistrationOptions & StaticRegistrationOptions)`
    dynamic_registration: ?bool = null,
    // The client supports sending execution summary data per cell.
    execution_summary_support: ?bool = null,
};

// Show message request client capabilities
pub const ShowMessageRequestClientCapabilities = struct {
    // Capabilities specific to the `MessageActionItem` type.
    message_action_item: ?ClientShowMessageActionItemOptions = null,
};

// Client capabilities for the showDocument request.
pub const ShowDocumentClientCapabilities = struct {
    // The client has support for the showDocument
    // request.
    support: bool,
};

pub const StaleRequestSupportOptions = struct {
    // The client will actively cancel the request.
    cancel: bool,
    // The list of requests for which the client
    // will retry the request if it receives a
    // response with error code `ContentModified`
    retry_on_content_modified: []const []const u8,
};

// Client capabilities specific to regular expressions.
pub const RegularExpressionsClientCapabilities = struct {
    // The engine's name.
    engine: RegularExpressionEngineKind,
    // The engine's version.
    version: ?[]const u8 = null,
};

// Client capabilities specific to the used markdown parser.
pub const MarkdownClientCapabilities = struct {
    // The name of the parser.
    parser: []const u8,
    // The version of the parser.
    version: ?[]const u8 = null,
    // A list of HTML tags that the client allows / supports in
    // Markdown.
    allowed_tags: ?[]const []const u8 = null,
};

// A document filter where `language` is required field.
pub const TextDocumentFilterLanguage = struct {
    // A language id, like `typescript`.
    language: []const u8,
    // A Uri {@link Uri.scheme scheme}, like `file` or `untitled`.
    scheme: ?[]const u8 = null,
    // A glob pattern, like **​/*.{ts,js}. See TextDocumentFilter for examples.
    pattern: ?GlobPattern = null,
};

// A document filter where `scheme` is required field.
pub const TextDocumentFilterScheme = struct {
    // A language id, like `typescript`.
    language: ?[]const u8 = null,
    // A Uri {@link Uri.scheme scheme}, like `file` or `untitled`.
    scheme: []const u8,
    // A glob pattern, like **​/*.{ts,js}. See TextDocumentFilter for examples.
    pattern: ?GlobPattern = null,
};

// A document filter where `pattern` is required field.
pub const TextDocumentFilterPattern = struct {
    // A language id, like `typescript`.
    language: ?[]const u8 = null,
    // A Uri {@link Uri.scheme scheme}, like `file` or `untitled`.
    scheme: ?[]const u8 = null,
    // A glob pattern, like **​/*.{ts,js}. See TextDocumentFilter for examples.
    pattern: GlobPattern,
};

pub const ChangeAnnotationsSupportOptions = struct {
    // Whether the client groups edits with equal labels into tree nodes,
    // for instance all edits labelled with "Changes in Strings" would
    // be a tree node.
    groups_on_label: ?bool = null,
};

pub const ClientSymbolKindOptions = struct {
    // The symbol kind values the client supports. When this
    // property exists the client also guarantees that it will
    // handle values outside its set gracefully and falls back
    value_set: ?[]const SymbolKind = null,
};

pub const ClientSymbolTagOptions = struct {
    // The tags supported by the client.
    value_set: []const SymbolTag,
};

pub const ClientSymbolResolveOptions = struct {
    // The properties that a client can resolve lazily. Usually
    // `location.range`
    properties: []const []const u8,
};

pub const ClientCompletionItemOptions = struct {
    // Client supports snippets as insert text.
    snippet_support: ?bool = null,
    // Client supports commit characters on a completion item.
    commit_characters_support: ?bool = null,
    // Client supports the following content formats for the documentation
    // property. The order describes the preferred format of the client.
    documentation_format: ?[]const []const u8 = null,
    // Client supports the deprecated property on a completion item.
    deprecated_support: ?bool = null,
    // Client supports the preselect property on a completion item.
    preselect_support: ?bool = null,
    // Client supports the tag property on a completion item. Clients supporting
    // tags have to handle unknown tags gracefully. Clients especially need to
    // preserve unknown tags when sending a completion item back to the server in
    tag_support: ?CompletionItemTagOptions = null,
    // Client support insert replace edit to control different behavior if a
    // completion item is inserted in the text or should replace text.
    insert_replace_support: ?bool = null,
    // Indicates which properties a client can resolve lazily on a completion
    // item. Before version 3.16.0 only the predefined properties `documentation`
    // and `details` could be resolved lazily.
    resolve_support: ?ClientCompletionItemResolveOptions = null,
    // The client supports the `insertTextMode` property on
    // a completion item to override the whitespace handling mode
    // as defined by the client (see `insertTextMode`).
    insert_text_mode_support: ?ClientCompletionItemInsertTextModeOptions = null,
    // The client has support for completion item label
    // details (see also `CompletionItemLabelDetails`).
    label_details_support: ?bool = null,
};

pub const ClientCompletionItemOptionsKind = struct {
    // The completion item kind values the client supports. When this
    // property exists the client also guarantees that it will
    // handle values outside its set gracefully and falls back
    value_set: ?[]const CompletionItemKind = null,
};

// The client supports the following `CompletionList` specific
// capabilities.
pub const CompletionListCapabilities = struct {
    // The client supports the following itemDefaults on
    // a completion list.
    item_defaults: ?[]const []const u8 = null,
    // Specifies whether the client supports `CompletionList.applyKind` to
    // indicate how supported values from `completionList.itemDefaults`
    // and `completion` will be combined.
    apply_kind_support: ?bool = null,
};

pub const ClientSignatureInformationOptions = struct {
    // Client supports the following content formats for the documentation
    // property. The order describes the preferred format of the client.
    documentation_format: ?[]const []const u8 = null,
    // Client capabilities specific to parameter information.
    parameter_information: ?ClientSignatureParameterInformationOptions = null,
    // The client supports the `activeParameter` property on `SignatureInformation`
    // literal.
    active_parameter_support: ?bool = null,
    // The client supports the `activeParameter` property on
    // `SignatureHelp`/`SignatureInformation` being set to `null` to
    // indicate that no parameter should be active.
    no_active_parameter_support: ?bool = null,
};

pub const ClientCodeActionLiteralOptions = struct {
    // The code action kind is support with the following value
    // set.
    code_action_kind: ClientCodeActionKindOptions,
};

pub const ClientCodeActionResolveOptions = struct {
    // The properties that a client can resolve lazily.
    properties: []const []const u8,
};

pub const CodeActionTagOptions = struct {
    // The tags supported by the client.
    value_set: []const CodeActionTag,
};

pub const ClientCodeLensResolveOptions = struct {
    // The properties that a client can resolve lazily.
    properties: []const []const u8,
};

pub const ClientFoldingRangeKindOptions = struct {
    // The folding range kind values the client supports. When this
    // property exists the client also guarantees that it will
    // handle values outside its set gracefully and falls back
    value_set: ?[]const []const u8 = null,
};

pub const ClientFoldingRangeOptions = struct {
    // If set, the client signals that it supports setting collapsedText on
    // folding ranges to display custom labels instead of the default text.
    collapsed_text: ?bool = null,
};

// General diagnostics capabilities for pull and push model.
pub const DiagnosticsCapabilities = struct {
    // Whether the clients accepts diagnostics with related information.
    related_information: ?bool = null,
    // Client supports the tag property to provide meta data about a diagnostic.
    // Clients supporting tags have to handle unknown tags gracefully.
    tag_support: ?ClientDiagnosticsTagOptions = null,
    // Client supports a codeDescription property
    code_description_support: ?bool = null,
    // Whether code action supports the `data` property which is
    // preserved between a `textDocument/publishDiagnostics` and
    // `textDocument/codeAction` request.
    data_support: ?bool = null,
};

pub const ClientSemanticTokensRequestOptions = struct {
    // The client will send the `textDocument/semanticTokens/range` request if
    // the server provides a corresponding handler.
    range: ?ClientSemanticTokensRequestOptionsRange = null,
    // The client will send the `textDocument/semanticTokens/full` request if
    // the server provides a corresponding handler.
    full: ?ClientSemanticTokensRequestOptionsFull = null,
};

pub const ClientInlayHintResolveOptions = struct {
    // The properties that a client can resolve lazily.
    properties: []const []const u8,
};

pub const ClientShowMessageActionItemOptions = struct {
    // Whether the client supports additional attributes which
    // are preserved and send back to the server in the
    // request's response.
    additional_properties_support: ?bool = null,
};

pub const CompletionItemTagOptions = struct {
    // The tags supported by the client.
    value_set: []const CompletionItemTag,
};

pub const ClientCompletionItemResolveOptions = struct {
    // The properties that a client can resolve lazily.
    properties: []const []const u8,
};

pub const ClientCompletionItemInsertTextModeOptions = struct {
    value_set: []const InsertTextMode,
};

pub const ClientSignatureParameterInformationOptions = struct {
    // The client supports processing label offsets instead of a
    // simple label string.
    label_offset_support: ?bool = null,
};

pub const ClientCodeActionKindOptions = struct {
    // The code action kind values the client supports. When this
    // property exists the client also guarantees that it will
    // handle values outside its set gracefully and falls back
    value_set: []const []const u8,
};

pub const ClientDiagnosticsTagOptions = struct {
    // The tags supported by the client.
    value_set: []const DiagnosticTag,
};

pub const ClientSemanticTokensRequestFullDelta = struct {
    // The client will send the `textDocument/semanticTokens/full/delta` request if
    // the server provides a corresponding handler.
    delta: ?bool = null,
};

pub const Definition = union(enum) {
    location: Location,
    location_array: []const Location,

    pub fn json_parse(p: *json.Parser) !Definition {
        const m = p.mark();
        if (p.read(Location)) |v| return Definition{ .location = v } else |_| p.reset(m);
        return Definition{ .location_array = try p.read([]const Location) };
    }
};

pub const Declaration = union(enum) {
    location: Location,
    location_array: []const Location,

    pub fn json_parse(p: *json.Parser) !Declaration {
        const m = p.mark();
        if (p.read(Location)) |v| return Declaration{ .location = v } else |_| p.reset(m);
        return Declaration{ .location_array = try p.read([]const Location) };
    }
};

pub const InlineValue = union(enum) {
    inline_value_text: InlineValueText,
    inline_value_variable_lookup: InlineValueVariableLookup,
    inline_value_evaluatable_expression: InlineValueEvaluatableExpression,

    pub fn json_parse(p: *json.Parser) !InlineValue {
        const m = p.mark();
        if (p.read(InlineValueText)) |v| return InlineValue{ .inline_value_text = v } else |_| p.reset(m);
        if (p.read(InlineValueVariableLookup)) |v| return InlineValue{ .inline_value_variable_lookup = v }
        else |_| p.reset(m);
        return InlineValue{ .inline_value_evaluatable_expression = try p.read(InlineValueEvaluatableExpression) };
    }
};

pub const DocumentDiagnosticReport = union(enum) {
    related_full_document_diagnostic_report: RelatedFullDocumentDiagnosticReport,
    related_unchanged_document_diagnostic_report: RelatedUnchangedDocumentDiagnosticReport,

    pub fn json_parse(p: *json.Parser) !DocumentDiagnosticReport {
        const m = p.mark();
        if (p.read(RelatedFullDocumentDiagnosticReport)) |v|
            return DocumentDiagnosticReport{ .related_full_document_diagnostic_report = v }
        else |_| p.reset(m);
        return DocumentDiagnosticReport{
            .related_unchanged_document_diagnostic_report = try p.read(RelatedUnchangedDocumentDiagnosticReport)
        };
    }
};

pub const DocumentDiagnosticReportProgress = union(enum) {
    document_diagnostic_report: DocumentDiagnosticReport,
    document_diagnostic_report_partial_result: DocumentDiagnosticReportPartialResult,

    pub fn json_parse(p: *json.Parser) !DocumentDiagnosticReportProgress {
        const m = p.mark();
        if (p.read(DocumentDiagnosticReport)) |v|
            return DocumentDiagnosticReportProgress{ .document_diagnostic_report = v }
        else |_| p.reset(m);
        return DocumentDiagnosticReportProgress{
            .document_diagnostic_report_partial_result = try p.read(DocumentDiagnosticReportPartialResult)
        };
    }
};

pub const PrepareRenameResult = union(enum) {
    range: Range,
    prepare_rename_placeholder: PrepareRenamePlaceholder,
    prepare_rename_default_behavior: PrepareRenameDefaultBehavior,

    pub fn json_parse(p: *json.Parser) !PrepareRenameResult {
        const m = p.mark();
        if (p.read(Range)) |v| return PrepareRenameResult{ .range = v } else |_| p.reset(m);
        if (p.read(PrepareRenamePlaceholder)) |v| return PrepareRenameResult{ .prepare_rename_placeholder = v }
        else |_| p.reset(m);
        return PrepareRenameResult{ .prepare_rename_default_behavior = try p.read(PrepareRenameDefaultBehavior) };
    }
};

pub const ProgressToken = union(enum) {
    integer: i32,
    string: []const u8,

    pub fn json_parse(p: *json.Parser) !ProgressToken {
        const m = p.mark();
        if (p.read(i32)) |v| return ProgressToken{ .integer = v } else |_| p.reset(m);
        return ProgressToken{ .string = try p.read([]const u8) };
    }
};

pub const WorkspaceDocumentDiagnosticReport = union(enum) {
    workspace_full_document_diagnostic_report: WorkspaceFullDocumentDiagnosticReport,
    workspace_unchanged_document_diagnostic_report: WorkspaceUnchangedDocumentDiagnosticReport,

    pub fn json_parse(p: *json.Parser) !WorkspaceDocumentDiagnosticReport {
        const m = p.mark();
        if (p.read(WorkspaceFullDocumentDiagnosticReport)) |v|
            return WorkspaceDocumentDiagnosticReport{ .workspace_full_document_diagnostic_report = v }
        else |_| p.reset(m);
        return WorkspaceDocumentDiagnosticReport{
            .workspace_unchanged_document_diagnostic_report = try p.read(WorkspaceUnchangedDocumentDiagnosticReport)
        };
    }
};

pub const TextDocumentContentChangeEvent = union(enum) {
    text_document_content_change_partial: TextDocumentContentChangePartial,
    text_document_content_change_whole_document: TextDocumentContentChangeWholeDocument,

    pub fn json_parse(p: *json.Parser) !TextDocumentContentChangeEvent {
        const m = p.mark();
        if (p.read(TextDocumentContentChangePartial)) |v|
            return TextDocumentContentChangeEvent{ .text_document_content_change_partial = v }
        else |_| p.reset(m);
        return TextDocumentContentChangeEvent{
            .text_document_content_change_whole_document = try p.read(TextDocumentContentChangeWholeDocument)
        };
    }
};

pub const MarkedString = union(enum) {
    string: []const u8,
    marked_string_with_language: MarkedStringWithLanguage,

    pub fn json_parse(p: *json.Parser) !MarkedString {
        const m = p.mark();
        if (p.read([]const u8)) |v| return MarkedString{ .string = v } else |_| p.reset(m);
        return MarkedString{ .marked_string_with_language = try p.read(MarkedStringWithLanguage) };
    }
};

pub const DocumentFilter = union(enum) {
    text_document_filter: TextDocumentFilter,
    notebook_cell_text_document_filter: NotebookCellTextDocumentFilter,

    pub fn json_parse(p: *json.Parser) !DocumentFilter {
        const m = p.mark();
        if (p.read(TextDocumentFilter)) |v| return DocumentFilter{ .text_document_filter = v } else |_| p.reset(m);
        return DocumentFilter{ .notebook_cell_text_document_filter = try p.read(NotebookCellTextDocumentFilter) };
    }
};

pub const GlobPattern = union(enum) {
    pattern: Pattern,
    relative_pattern: RelativePattern,

    pub fn json_parse(p: *json.Parser) !GlobPattern {
        const m = p.mark();
        if (p.read(Pattern)) |v| return GlobPattern{ .pattern = v } else |_| p.reset(m);
        return GlobPattern{ .relative_pattern = try p.read(RelativePattern) };
    }
};

pub const NotebookDocumentFilter = union(enum) {
    notebook_document_filter_notebook_type: NotebookDocumentFilterNotebookType,
    notebook_document_filter_scheme: NotebookDocumentFilterScheme,
    notebook_document_filter_pattern: NotebookDocumentFilterPattern,

    pub fn json_parse(p: *json.Parser) !NotebookDocumentFilter {
        const m = p.mark();
        if (p.read(NotebookDocumentFilterNotebookType)) |v|
            return NotebookDocumentFilter{ .notebook_document_filter_notebook_type = v }
        else |_| p.reset(m);
        if (p.read(NotebookDocumentFilterScheme)) |v|
            return NotebookDocumentFilter{ .notebook_document_filter_scheme = v }
        else |_| p.reset(m);
        return NotebookDocumentFilter{ .notebook_document_filter_pattern = try p.read(NotebookDocumentFilterPattern) };
    }
};

pub const TextDocumentFilter = union(enum) {
    text_document_filter_language: TextDocumentFilterLanguage,
    text_document_filter_scheme: TextDocumentFilterScheme,
    text_document_filter_pattern: TextDocumentFilterPattern,

    pub fn json_parse(p: *json.Parser) !TextDocumentFilter {
        const m = p.mark();
        if (p.read(TextDocumentFilterLanguage)) |v| return TextDocumentFilter{ .text_document_filter_language = v }
        else |_| p.reset(m);
        if (p.read(TextDocumentFilterScheme)) |v| return TextDocumentFilter{ .text_document_filter_scheme = v }
        else |_| p.reset(m);
        return TextDocumentFilter{ .text_document_filter_pattern = try p.read(TextDocumentFilterPattern) };
    }
};

pub const SemanticTokensRegistrationOptionsRangeV1 = struct {
};

pub const SemanticTokensRegistrationOptionsRange = union(enum) {
    boolean: bool,
    object1: SemanticTokensRegistrationOptionsRangeV1,

    pub fn json_parse(p: *json.Parser) !SemanticTokensRegistrationOptionsRange {
        const m = p.mark();
        if (p.read(bool)) |v| return SemanticTokensRegistrationOptionsRange{ .boolean = v } else |_| p.reset(m);
        return SemanticTokensRegistrationOptionsRange{
            .object1 = try p.read(SemanticTokensRegistrationOptionsRangeV1)
        };
    }
};

pub const SemanticTokensRegistrationOptionsFull = union(enum) {
    boolean: bool,
    semantic_tokens_full_delta: SemanticTokensFullDelta,

    pub fn json_parse(p: *json.Parser) !SemanticTokensRegistrationOptionsFull {
        const m = p.mark();
        if (p.read(bool)) |v| return SemanticTokensRegistrationOptionsFull{ .boolean = v } else |_| p.reset(m);
        return SemanticTokensRegistrationOptionsFull{
            .semantic_tokens_full_delta = try p.read(SemanticTokensFullDelta)
        };
    }
};

pub const WorkspaceEditDocumentChangesItem = union(enum) {
    text_document_edit: TextDocumentEdit,
    create_file: CreateFile,
    rename_file: RenameFile,
    delete_file: DeleteFile,

    pub fn json_parse(p: *json.Parser) !WorkspaceEditDocumentChangesItem {
        const m = p.mark();
        if (p.read(TextDocumentEdit)) |v| return WorkspaceEditDocumentChangesItem{ .text_document_edit = v }
        else |_| p.reset(m);
        if (p.read(CreateFile)) |v| return WorkspaceEditDocumentChangesItem{ .create_file = v } else |_| p.reset(m);
        if (p.read(RenameFile)) |v| return WorkspaceEditDocumentChangesItem{ .rename_file = v } else |_| p.reset(m);
        return WorkspaceEditDocumentChangesItem{ .delete_file = try p.read(DeleteFile) };
    }
};

pub const InlayHintLabel = union(enum) {
    string: []const u8,
    inlay_hint_label_part_array: []const InlayHintLabelPart,

    pub fn json_parse(p: *json.Parser) !InlayHintLabel {
        const m = p.mark();
        if (p.read([]const u8)) |v| return InlayHintLabel{ .string = v } else |_| p.reset(m);
        return InlayHintLabel{ .inlay_hint_label_part_array = try p.read([]const InlayHintLabelPart) };
    }
};

pub const InlayHintTooltip = union(enum) {
    string: []const u8,
    markup_content: MarkupContent,

    pub fn json_parse(p: *json.Parser) !InlayHintTooltip {
        const m = p.mark();
        if (p.read([]const u8)) |v| return InlayHintTooltip{ .string = v } else |_| p.reset(m);
        return InlayHintTooltip{ .markup_content = try p.read(MarkupContent) };
    }
};

pub const NotebookDocumentSyncRegistrationOptionsNotebookSelectorItem = union(enum) {
    notebook_document_filter_with_notebook: NotebookDocumentFilterWithNotebook,
    notebook_document_filter_with_cells: NotebookDocumentFilterWithCells,

    pub fn json_parse(p: *json.Parser) !NotebookDocumentSyncRegistrationOptionsNotebookSelectorItem {
        const m = p.mark();
        if (p.read(NotebookDocumentFilterWithNotebook)) |v|
            return NotebookDocumentSyncRegistrationOptionsNotebookSelectorItem{
                .notebook_document_filter_with_notebook = v
            }
        else |_| p.reset(m);
        return NotebookDocumentSyncRegistrationOptionsNotebookSelectorItem{
            .notebook_document_filter_with_cells = try p.read(NotebookDocumentFilterWithCells)
        };
    }
};

pub const InlineCompletionItemInsertText = union(enum) {
    string: []const u8,
    string_value: StringValue,

    pub fn json_parse(p: *json.Parser) !InlineCompletionItemInsertText {
        const m = p.mark();
        if (p.read([]const u8)) |v| return InlineCompletionItemInsertText{ .string = v } else |_| p.reset(m);
        return InlineCompletionItemInsertText{ .string_value = try p.read(StringValue) };
    }
};

pub const DidChangeConfigurationRegistrationOptionsSection = union(enum) {
    string: []const u8,
    string_array: []const []const u8,

    pub fn json_parse(p: *json.Parser) !DidChangeConfigurationRegistrationOptionsSection {
        const m = p.mark();
        if (p.read([]const u8)) |v| return DidChangeConfigurationRegistrationOptionsSection{ .string = v }
        else |_| p.reset(m);
        return DidChangeConfigurationRegistrationOptionsSection{ .string_array = try p.read([]const []const u8) };
    }
};

pub const CompletionItemDocumentation = union(enum) {
    string: []const u8,
    markup_content: MarkupContent,

    pub fn json_parse(p: *json.Parser) !CompletionItemDocumentation {
        const m = p.mark();
        if (p.read([]const u8)) |v| return CompletionItemDocumentation{ .string = v } else |_| p.reset(m);
        return CompletionItemDocumentation{ .markup_content = try p.read(MarkupContent) };
    }
};

pub const CompletionItemTextEdit = union(enum) {
    text_edit: TextEdit,
    insert_replace_edit: InsertReplaceEdit,

    pub fn json_parse(p: *json.Parser) !CompletionItemTextEdit {
        const m = p.mark();
        if (p.read(TextEdit)) |v| return CompletionItemTextEdit{ .text_edit = v } else |_| p.reset(m);
        return CompletionItemTextEdit{ .insert_replace_edit = try p.read(InsertReplaceEdit) };
    }
};

pub const HoverContents = union(enum) {
    markup_content: MarkupContent,
    marked_string: MarkedString,
    marked_string_array: []const MarkedString,

    pub fn json_parse(p: *json.Parser) !HoverContents {
        const m = p.mark();
        if (p.read(MarkupContent)) |v| return HoverContents{ .markup_content = v } else |_| p.reset(m);
        if (p.read(MarkedString)) |v| return HoverContents{ .marked_string = v } else |_| p.reset(m);
        return HoverContents{ .marked_string_array = try p.read([]const MarkedString) };
    }
};

pub const WorkspaceSymbolLocation = union(enum) {
    location: Location,
    location_uri_only: LocationUriOnly,

    pub fn json_parse(p: *json.Parser) !WorkspaceSymbolLocation {
        const m = p.mark();
        if (p.read(Location)) |v| return WorkspaceSymbolLocation{ .location = v } else |_| p.reset(m);
        return WorkspaceSymbolLocation{ .location_uri_only = try p.read(LocationUriOnly) };
    }
};

pub const CancelParamsId = union(enum) {
    integer: i32,
    string: []const u8,

    pub fn json_parse(p: *json.Parser) !CancelParamsId {
        const m = p.mark();
        if (p.read(i32)) |v| return CancelParamsId{ .integer = v } else |_| p.reset(m);
        return CancelParamsId{ .string = try p.read([]const u8) };
    }
};

pub const SemanticTokensOptionsRangeV1 = struct {
};

pub const SemanticTokensOptionsRange = union(enum) {
    boolean: bool,
    object1: SemanticTokensOptionsRangeV1,

    pub fn json_parse(p: *json.Parser) !SemanticTokensOptionsRange {
        const m = p.mark();
        if (p.read(bool)) |v| return SemanticTokensOptionsRange{ .boolean = v } else |_| p.reset(m);
        return SemanticTokensOptionsRange{ .object1 = try p.read(SemanticTokensOptionsRangeV1) };
    }
};

pub const SemanticTokensOptionsFull = union(enum) {
    boolean: bool,
    semantic_tokens_full_delta: SemanticTokensFullDelta,

    pub fn json_parse(p: *json.Parser) !SemanticTokensOptionsFull {
        const m = p.mark();
        if (p.read(bool)) |v| return SemanticTokensOptionsFull{ .boolean = v } else |_| p.reset(m);
        return SemanticTokensOptionsFull{ .semantic_tokens_full_delta = try p.read(SemanticTokensFullDelta) };
    }
};

pub const TextDocumentEditEditsItem = union(enum) {
    text_edit: TextEdit,
    annotated_text_edit: AnnotatedTextEdit,
    snippet_text_edit: SnippetTextEdit,

    pub fn json_parse(p: *json.Parser) !TextDocumentEditEditsItem {
        const m = p.mark();
        if (p.read(TextEdit)) |v| return TextDocumentEditEditsItem{ .text_edit = v } else |_| p.reset(m);
        if (p.read(AnnotatedTextEdit)) |v| return TextDocumentEditEditsItem{ .annotated_text_edit = v }
        else |_| p.reset(m);
        return TextDocumentEditEditsItem{ .snippet_text_edit = try p.read(SnippetTextEdit) };
    }
};

pub const InlayHintLabelPartTooltip = union(enum) {
    string: []const u8,
    markup_content: MarkupContent,

    pub fn json_parse(p: *json.Parser) !InlayHintLabelPartTooltip {
        const m = p.mark();
        if (p.read([]const u8)) |v| return InlayHintLabelPartTooltip{ .string = v } else |_| p.reset(m);
        return InlayHintLabelPartTooltip{ .markup_content = try p.read(MarkupContent) };
    }
};

pub const RelatedFullDocumentDiagnosticReportRelatedDocumentsValue = union(enum) {
    full_document_diagnostic_report: FullDocumentDiagnosticReport,
    unchanged_document_diagnostic_report: UnchangedDocumentDiagnosticReport,

    pub fn json_parse(p: *json.Parser) !RelatedFullDocumentDiagnosticReportRelatedDocumentsValue {
        const m = p.mark();
        if (p.read(FullDocumentDiagnosticReport)) |v|
            return RelatedFullDocumentDiagnosticReportRelatedDocumentsValue{ .full_document_diagnostic_report = v }
        else |_| p.reset(m);
        return RelatedFullDocumentDiagnosticReportRelatedDocumentsValue{
            .unchanged_document_diagnostic_report = try p.read(UnchangedDocumentDiagnosticReport)
        };
    }
};

pub const RelatedUnchangedDocumentDiagnosticReportRelatedDocumentsValue = union(enum) {
    full_document_diagnostic_report: FullDocumentDiagnosticReport,
    unchanged_document_diagnostic_report: UnchangedDocumentDiagnosticReport,

    pub fn json_parse(p: *json.Parser) !RelatedUnchangedDocumentDiagnosticReportRelatedDocumentsValue {
        const m = p.mark();
        if (p.read(FullDocumentDiagnosticReport)) |v|
            return RelatedUnchangedDocumentDiagnosticReportRelatedDocumentsValue{ .full_document_diagnostic_report = v }
        else |_| p.reset(m);
        return RelatedUnchangedDocumentDiagnosticReportRelatedDocumentsValue{
            .unchanged_document_diagnostic_report = try p.read(UnchangedDocumentDiagnosticReport)
        };
    }
};

pub const DocumentDiagnosticReportPartialResultRelatedDocumentsValue = union(enum) {
    full_document_diagnostic_report: FullDocumentDiagnosticReport,
    unchanged_document_diagnostic_report: UnchangedDocumentDiagnosticReport,

    pub fn json_parse(p: *json.Parser) !DocumentDiagnosticReportPartialResultRelatedDocumentsValue {
        const m = p.mark();
        if (p.read(FullDocumentDiagnosticReport)) |v|
            return DocumentDiagnosticReportPartialResultRelatedDocumentsValue{ .full_document_diagnostic_report = v }
        else |_| p.reset(m);
        return DocumentDiagnosticReportPartialResultRelatedDocumentsValue{
            .unchanged_document_diagnostic_report = try p.read(UnchangedDocumentDiagnosticReport)
        };
    }
};

pub const NotebookDocumentSyncOptionsNotebookSelectorItem = union(enum) {
    notebook_document_filter_with_notebook: NotebookDocumentFilterWithNotebook,
    notebook_document_filter_with_cells: NotebookDocumentFilterWithCells,

    pub fn json_parse(p: *json.Parser) !NotebookDocumentSyncOptionsNotebookSelectorItem {
        const m = p.mark();
        if (p.read(NotebookDocumentFilterWithNotebook)) |v|
            return NotebookDocumentSyncOptionsNotebookSelectorItem{ .notebook_document_filter_with_notebook = v }
        else |_| p.reset(m);
        return NotebookDocumentSyncOptionsNotebookSelectorItem{
            .notebook_document_filter_with_cells = try p.read(NotebookDocumentFilterWithCells)
        };
    }
};

pub const ServerCapabilitiesTextDocumentSync = union(enum) {
    text_document_sync_options: TextDocumentSyncOptions,
    text_document_sync_kind: TextDocumentSyncKind,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesTextDocumentSync {
        const m = p.mark();
        if (p.read(TextDocumentSyncOptions)) |v|
            return ServerCapabilitiesTextDocumentSync{ .text_document_sync_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesTextDocumentSync{ .text_document_sync_kind = try p.read(TextDocumentSyncKind) };
    }
};

pub const ServerCapabilitiesNotebookDocumentSync = union(enum) {
    notebook_document_sync_options: NotebookDocumentSyncOptions,
    notebook_document_sync_registration_options: NotebookDocumentSyncRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesNotebookDocumentSync {
        const m = p.mark();
        if (p.read(NotebookDocumentSyncOptions)) |v|
            return ServerCapabilitiesNotebookDocumentSync{ .notebook_document_sync_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesNotebookDocumentSync{
            .notebook_document_sync_registration_options = try p.read(NotebookDocumentSyncRegistrationOptions)
        };
    }
};

pub const ServerCapabilitiesHoverProvider = union(enum) {
    boolean: bool,
    hover_options: HoverOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesHoverProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesHoverProvider{ .boolean = v } else |_| p.reset(m);
        return ServerCapabilitiesHoverProvider{ .hover_options = try p.read(HoverOptions) };
    }
};

pub const ServerCapabilitiesDeclarationProvider = union(enum) {
    boolean: bool,
    declaration_options: DeclarationOptions,
    declaration_registration_options: DeclarationRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesDeclarationProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesDeclarationProvider{ .boolean = v } else |_| p.reset(m);
        if (p.read(DeclarationOptions)) |v| return ServerCapabilitiesDeclarationProvider{ .declaration_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesDeclarationProvider{
            .declaration_registration_options = try p.read(DeclarationRegistrationOptions)
        };
    }
};

pub const ServerCapabilitiesDefinitionProvider = union(enum) {
    boolean: bool,
    definition_options: DefinitionOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesDefinitionProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesDefinitionProvider{ .boolean = v } else |_| p.reset(m);
        return ServerCapabilitiesDefinitionProvider{ .definition_options = try p.read(DefinitionOptions) };
    }
};

pub const ServerCapabilitiesTypeDefinitionProvider = union(enum) {
    boolean: bool,
    type_definition_options: TypeDefinitionOptions,
    type_definition_registration_options: TypeDefinitionRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesTypeDefinitionProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesTypeDefinitionProvider{ .boolean = v } else |_| p.reset(m);
        if (p.read(TypeDefinitionOptions)) |v|
            return ServerCapabilitiesTypeDefinitionProvider{ .type_definition_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesTypeDefinitionProvider{
            .type_definition_registration_options = try p.read(TypeDefinitionRegistrationOptions)
        };
    }
};

pub const ServerCapabilitiesImplementationProvider = union(enum) {
    boolean: bool,
    implementation_options: ImplementationOptions,
    implementation_registration_options: ImplementationRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesImplementationProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesImplementationProvider{ .boolean = v } else |_| p.reset(m);
        if (p.read(ImplementationOptions)) |v|
            return ServerCapabilitiesImplementationProvider{ .implementation_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesImplementationProvider{
            .implementation_registration_options = try p.read(ImplementationRegistrationOptions)
        };
    }
};

pub const ServerCapabilitiesReferencesProvider = union(enum) {
    boolean: bool,
    reference_options: ReferenceOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesReferencesProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesReferencesProvider{ .boolean = v } else |_| p.reset(m);
        return ServerCapabilitiesReferencesProvider{ .reference_options = try p.read(ReferenceOptions) };
    }
};

pub const ServerCapabilitiesDocumentHighlightProvider = union(enum) {
    boolean: bool,
    document_highlight_options: DocumentHighlightOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesDocumentHighlightProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesDocumentHighlightProvider{ .boolean = v } else |_| p.reset(m);
        return ServerCapabilitiesDocumentHighlightProvider{
            .document_highlight_options = try p.read(DocumentHighlightOptions)
        };
    }
};

pub const ServerCapabilitiesDocumentSymbolProvider = union(enum) {
    boolean: bool,
    document_symbol_options: DocumentSymbolOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesDocumentSymbolProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesDocumentSymbolProvider{ .boolean = v } else |_| p.reset(m);
        return ServerCapabilitiesDocumentSymbolProvider{ .document_symbol_options = try p.read(DocumentSymbolOptions) };
    }
};

pub const ServerCapabilitiesCodeActionProvider = union(enum) {
    boolean: bool,
    code_action_options: CodeActionOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesCodeActionProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesCodeActionProvider{ .boolean = v } else |_| p.reset(m);
        return ServerCapabilitiesCodeActionProvider{ .code_action_options = try p.read(CodeActionOptions) };
    }
};

pub const ServerCapabilitiesColorProvider = union(enum) {
    boolean: bool,
    document_color_options: DocumentColorOptions,
    document_color_registration_options: DocumentColorRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesColorProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesColorProvider{ .boolean = v } else |_| p.reset(m);
        if (p.read(DocumentColorOptions)) |v| return ServerCapabilitiesColorProvider{ .document_color_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesColorProvider{
            .document_color_registration_options = try p.read(DocumentColorRegistrationOptions)
        };
    }
};

pub const ServerCapabilitiesWorkspaceSymbolProvider = union(enum) {
    boolean: bool,
    workspace_symbol_options: WorkspaceSymbolOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesWorkspaceSymbolProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesWorkspaceSymbolProvider{ .boolean = v } else |_| p.reset(m);
        return ServerCapabilitiesWorkspaceSymbolProvider{
            .workspace_symbol_options = try p.read(WorkspaceSymbolOptions)
        };
    }
};

pub const ServerCapabilitiesDocumentFormattingProvider = union(enum) {
    boolean: bool,
    document_formatting_options: DocumentFormattingOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesDocumentFormattingProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesDocumentFormattingProvider{ .boolean = v } else |_| p.reset(m);
        return ServerCapabilitiesDocumentFormattingProvider{
            .document_formatting_options = try p.read(DocumentFormattingOptions)
        };
    }
};

pub const ServerCapabilitiesDocumentRangeFormattingProvider = union(enum) {
    boolean: bool,
    document_range_formatting_options: DocumentRangeFormattingOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesDocumentRangeFormattingProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesDocumentRangeFormattingProvider{ .boolean = v }
        else |_| p.reset(m);
        return ServerCapabilitiesDocumentRangeFormattingProvider{
            .document_range_formatting_options = try p.read(DocumentRangeFormattingOptions)
        };
    }
};

pub const ServerCapabilitiesRenameProvider = union(enum) {
    boolean: bool,
    rename_options: RenameOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesRenameProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesRenameProvider{ .boolean = v } else |_| p.reset(m);
        return ServerCapabilitiesRenameProvider{ .rename_options = try p.read(RenameOptions) };
    }
};

pub const ServerCapabilitiesFoldingRangeProvider = union(enum) {
    boolean: bool,
    folding_range_options: FoldingRangeOptions,
    folding_range_registration_options: FoldingRangeRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesFoldingRangeProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesFoldingRangeProvider{ .boolean = v } else |_| p.reset(m);
        if (p.read(FoldingRangeOptions)) |v| return ServerCapabilitiesFoldingRangeProvider{ .folding_range_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesFoldingRangeProvider{
            .folding_range_registration_options = try p.read(FoldingRangeRegistrationOptions)
        };
    }
};

pub const ServerCapabilitiesSelectionRangeProvider = union(enum) {
    boolean: bool,
    selection_range_options: SelectionRangeOptions,
    selection_range_registration_options: SelectionRangeRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesSelectionRangeProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesSelectionRangeProvider{ .boolean = v } else |_| p.reset(m);
        if (p.read(SelectionRangeOptions)) |v|
            return ServerCapabilitiesSelectionRangeProvider{ .selection_range_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesSelectionRangeProvider{
            .selection_range_registration_options = try p.read(SelectionRangeRegistrationOptions)
        };
    }
};

pub const ServerCapabilitiesCallHierarchyProvider = union(enum) {
    boolean: bool,
    call_hierarchy_options: CallHierarchyOptions,
    call_hierarchy_registration_options: CallHierarchyRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesCallHierarchyProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesCallHierarchyProvider{ .boolean = v } else |_| p.reset(m);
        if (p.read(CallHierarchyOptions)) |v|
            return ServerCapabilitiesCallHierarchyProvider{ .call_hierarchy_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesCallHierarchyProvider{
            .call_hierarchy_registration_options = try p.read(CallHierarchyRegistrationOptions)
        };
    }
};

pub const ServerCapabilitiesLinkedEditingRangeProvider = union(enum) {
    boolean: bool,
    linked_editing_range_options: LinkedEditingRangeOptions,
    linked_editing_range_registration_options: LinkedEditingRangeRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesLinkedEditingRangeProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesLinkedEditingRangeProvider{ .boolean = v } else |_| p.reset(m);
        if (p.read(LinkedEditingRangeOptions)) |v|
            return ServerCapabilitiesLinkedEditingRangeProvider{ .linked_editing_range_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesLinkedEditingRangeProvider{
            .linked_editing_range_registration_options = try p.read(LinkedEditingRangeRegistrationOptions)
        };
    }
};

pub const ServerCapabilitiesSemanticTokensProvider = union(enum) {
    semantic_tokens_options: SemanticTokensOptions,
    semantic_tokens_registration_options: SemanticTokensRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesSemanticTokensProvider {
        const m = p.mark();
        if (p.read(SemanticTokensOptions)) |v|
            return ServerCapabilitiesSemanticTokensProvider{ .semantic_tokens_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesSemanticTokensProvider{
            .semantic_tokens_registration_options = try p.read(SemanticTokensRegistrationOptions)
        };
    }
};

pub const ServerCapabilitiesMonikerProvider = union(enum) {
    boolean: bool,
    moniker_options: MonikerOptions,
    moniker_registration_options: MonikerRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesMonikerProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesMonikerProvider{ .boolean = v } else |_| p.reset(m);
        if (p.read(MonikerOptions)) |v| return ServerCapabilitiesMonikerProvider{ .moniker_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesMonikerProvider{
            .moniker_registration_options = try p.read(MonikerRegistrationOptions)
        };
    }
};

pub const ServerCapabilitiesTypeHierarchyProvider = union(enum) {
    boolean: bool,
    type_hierarchy_options: TypeHierarchyOptions,
    type_hierarchy_registration_options: TypeHierarchyRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesTypeHierarchyProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesTypeHierarchyProvider{ .boolean = v } else |_| p.reset(m);
        if (p.read(TypeHierarchyOptions)) |v|
            return ServerCapabilitiesTypeHierarchyProvider{ .type_hierarchy_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesTypeHierarchyProvider{
            .type_hierarchy_registration_options = try p.read(TypeHierarchyRegistrationOptions)
        };
    }
};

pub const ServerCapabilitiesInlineValueProvider = union(enum) {
    boolean: bool,
    inline_value_options: InlineValueOptions,
    inline_value_registration_options: InlineValueRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesInlineValueProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesInlineValueProvider{ .boolean = v } else |_| p.reset(m);
        if (p.read(InlineValueOptions)) |v| return ServerCapabilitiesInlineValueProvider{ .inline_value_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesInlineValueProvider{
            .inline_value_registration_options = try p.read(InlineValueRegistrationOptions)
        };
    }
};

pub const ServerCapabilitiesInlayHintProvider = union(enum) {
    boolean: bool,
    inlay_hint_options: InlayHintOptions,
    inlay_hint_registration_options: InlayHintRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesInlayHintProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesInlayHintProvider{ .boolean = v } else |_| p.reset(m);
        if (p.read(InlayHintOptions)) |v| return ServerCapabilitiesInlayHintProvider{ .inlay_hint_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesInlayHintProvider{
            .inlay_hint_registration_options = try p.read(InlayHintRegistrationOptions)
        };
    }
};

pub const ServerCapabilitiesDiagnosticProvider = union(enum) {
    diagnostic_options: DiagnosticOptions,
    diagnostic_registration_options: DiagnosticRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesDiagnosticProvider {
        const m = p.mark();
        if (p.read(DiagnosticOptions)) |v| return ServerCapabilitiesDiagnosticProvider{ .diagnostic_options = v }
        else |_| p.reset(m);
        return ServerCapabilitiesDiagnosticProvider{
            .diagnostic_registration_options = try p.read(DiagnosticRegistrationOptions)
        };
    }
};

pub const ServerCapabilitiesInlineCompletionProvider = union(enum) {
    boolean: bool,
    inline_completion_options: InlineCompletionOptions,

    pub fn json_parse(p: *json.Parser) !ServerCapabilitiesInlineCompletionProvider {
        const m = p.mark();
        if (p.read(bool)) |v| return ServerCapabilitiesInlineCompletionProvider{ .boolean = v } else |_| p.reset(m);
        return ServerCapabilitiesInlineCompletionProvider{
            .inline_completion_options = try p.read(InlineCompletionOptions)
        };
    }
};

pub const DiagnosticCode = union(enum) {
    integer: i32,
    string: []const u8,

    pub fn json_parse(p: *json.Parser) !DiagnosticCode {
        const m = p.mark();
        if (p.read(i32)) |v| return DiagnosticCode{ .integer = v } else |_| p.reset(m);
        return DiagnosticCode{ .string = try p.read([]const u8) };
    }
};

pub const DiagnosticMessage = union(enum) {
    string: []const u8,
    markup_content: MarkupContent,

    pub fn json_parse(p: *json.Parser) !DiagnosticMessage {
        const m = p.mark();
        if (p.read([]const u8)) |v| return DiagnosticMessage{ .string = v } else |_| p.reset(m);
        return DiagnosticMessage{ .markup_content = try p.read(MarkupContent) };
    }
};

pub const CompletionItemDefaultsEditRange = union(enum) {
    range: Range,
    edit_range_with_insert_replace: EditRangeWithInsertReplace,

    pub fn json_parse(p: *json.Parser) !CompletionItemDefaultsEditRange {
        const m = p.mark();
        if (p.read(Range)) |v| return CompletionItemDefaultsEditRange{ .range = v } else |_| p.reset(m);
        return CompletionItemDefaultsEditRange{
            .edit_range_with_insert_replace = try p.read(EditRangeWithInsertReplace)
        };
    }
};

pub const SignatureInformationDocumentation = union(enum) {
    string: []const u8,
    markup_content: MarkupContent,

    pub fn json_parse(p: *json.Parser) !SignatureInformationDocumentation {
        const m = p.mark();
        if (p.read([]const u8)) |v| return SignatureInformationDocumentation{ .string = v } else |_| p.reset(m);
        return SignatureInformationDocumentation{ .markup_content = try p.read(MarkupContent) };
    }
};

pub const NotebookDocumentFilterWithNotebookNotebook = union(enum) {
    string: []const u8,
    notebook_document_filter: NotebookDocumentFilter,

    pub fn json_parse(p: *json.Parser) !NotebookDocumentFilterWithNotebookNotebook {
        const m = p.mark();
        if (p.read([]const u8)) |v| return NotebookDocumentFilterWithNotebookNotebook{ .string = v }
        else |_| p.reset(m);
        return NotebookDocumentFilterWithNotebookNotebook{
            .notebook_document_filter = try p.read(NotebookDocumentFilter)
        };
    }
};

pub const NotebookDocumentFilterWithCellsNotebook = union(enum) {
    string: []const u8,
    notebook_document_filter: NotebookDocumentFilter,

    pub fn json_parse(p: *json.Parser) !NotebookDocumentFilterWithCellsNotebook {
        const m = p.mark();
        if (p.read([]const u8)) |v| return NotebookDocumentFilterWithCellsNotebook{ .string = v } else |_| p.reset(m);
        return NotebookDocumentFilterWithCellsNotebook{
            .notebook_document_filter = try p.read(NotebookDocumentFilter)
        };
    }
};

pub const TextDocumentSyncOptionsSave = union(enum) {
    boolean: bool,
    save_options: SaveOptions,

    pub fn json_parse(p: *json.Parser) !TextDocumentSyncOptionsSave {
        const m = p.mark();
        if (p.read(bool)) |v| return TextDocumentSyncOptionsSave{ .boolean = v } else |_| p.reset(m);
        return TextDocumentSyncOptionsSave{ .save_options = try p.read(SaveOptions) };
    }
};

pub const WorkspaceOptionsTextDocumentContent = union(enum) {
    text_document_content_options: TextDocumentContentOptions,
    text_document_content_registration_options: TextDocumentContentRegistrationOptions,

    pub fn json_parse(p: *json.Parser) !WorkspaceOptionsTextDocumentContent {
        const m = p.mark();
        if (p.read(TextDocumentContentOptions)) |v|
            return WorkspaceOptionsTextDocumentContent{ .text_document_content_options = v }
        else |_| p.reset(m);
        return WorkspaceOptionsTextDocumentContent{
            .text_document_content_registration_options = try p.read(TextDocumentContentRegistrationOptions)
        };
    }
};

pub const ParameterInformationLabel = union(enum) {
    string: []const u8,
    value1: [2]u32,

    pub fn json_parse(p: *json.Parser) !ParameterInformationLabel {
        const m = p.mark();
        if (p.read([]const u8)) |v| return ParameterInformationLabel{ .string = v } else |_| p.reset(m);
        return ParameterInformationLabel{ .value1 = try p.read([2]u32) };
    }
};

pub const ParameterInformationDocumentation = union(enum) {
    string: []const u8,
    markup_content: MarkupContent,

    pub fn json_parse(p: *json.Parser) !ParameterInformationDocumentation {
        const m = p.mark();
        if (p.read([]const u8)) |v| return ParameterInformationDocumentation{ .string = v } else |_| p.reset(m);
        return ParameterInformationDocumentation{ .markup_content = try p.read(MarkupContent) };
    }
};

pub const WorkspaceFoldersServerCapabilitiesChangeNotifications = union(enum) {
    string: []const u8,
    boolean: bool,

    pub fn json_parse(p: *json.Parser) !WorkspaceFoldersServerCapabilitiesChangeNotifications {
        const m = p.mark();
        if (p.read([]const u8)) |v| return WorkspaceFoldersServerCapabilitiesChangeNotifications{ .string = v }
        else |_| p.reset(m);
        return WorkspaceFoldersServerCapabilitiesChangeNotifications{ .boolean = try p.read(bool) };
    }
};

pub const NotebookCellTextDocumentFilterNotebook = union(enum) {
    string: []const u8,
    notebook_document_filter: NotebookDocumentFilter,

    pub fn json_parse(p: *json.Parser) !NotebookCellTextDocumentFilterNotebook {
        const m = p.mark();
        if (p.read([]const u8)) |v| return NotebookCellTextDocumentFilterNotebook{ .string = v } else |_| p.reset(m);
        return NotebookCellTextDocumentFilterNotebook{ .notebook_document_filter = try p.read(NotebookDocumentFilter) };
    }
};

pub const RelativePatternBaseUri = union(enum) {
    workspace_folder: WorkspaceFolder,
    uri: []const u8,

    pub fn json_parse(p: *json.Parser) !RelativePatternBaseUri {
        const m = p.mark();
        if (p.read(WorkspaceFolder)) |v| return RelativePatternBaseUri{ .workspace_folder = v } else |_| p.reset(m);
        return RelativePatternBaseUri{ .uri = try p.read([]const u8) };
    }
};

pub const ClientSemanticTokensRequestOptionsRangeV1 = struct {
};

pub const ClientSemanticTokensRequestOptionsRange = union(enum) {
    boolean: bool,
    object1: ClientSemanticTokensRequestOptionsRangeV1,

    pub fn json_parse(p: *json.Parser) !ClientSemanticTokensRequestOptionsRange {
        const m = p.mark();
        if (p.read(bool)) |v| return ClientSemanticTokensRequestOptionsRange{ .boolean = v } else |_| p.reset(m);
        return ClientSemanticTokensRequestOptionsRange{
            .object1 = try p.read(ClientSemanticTokensRequestOptionsRangeV1)
        };
    }
};

pub const ClientSemanticTokensRequestOptionsFull = union(enum) {
    boolean: bool,
    client_semantic_tokens_request_full_delta: ClientSemanticTokensRequestFullDelta,

    pub fn json_parse(p: *json.Parser) !ClientSemanticTokensRequestOptionsFull {
        const m = p.mark();
        if (p.read(bool)) |v| return ClientSemanticTokensRequestOptionsFull{ .boolean = v } else |_| p.reset(m);
        return ClientSemanticTokensRequestOptionsFull{
            .client_semantic_tokens_request_full_delta = try p.read(ClientSemanticTokensRequestFullDelta)
        };
    }
};

pub const ImplementationRequestResult = union(enum) {
    definition: Definition,
    definition_link_array: []const DefinitionLink,

    pub fn json_parse(p: *json.Parser) !ImplementationRequestResult {
        const m = p.mark();
        if (p.read(Definition)) |v| return ImplementationRequestResult{ .definition = v } else |_| p.reset(m);
        return ImplementationRequestResult{ .definition_link_array = try p.read([]const DefinitionLink) };
    }
};

pub const TypeDefinitionRequestResult = union(enum) {
    definition: Definition,
    definition_link_array: []const DefinitionLink,

    pub fn json_parse(p: *json.Parser) !TypeDefinitionRequestResult {
        const m = p.mark();
        if (p.read(Definition)) |v| return TypeDefinitionRequestResult{ .definition = v } else |_| p.reset(m);
        return TypeDefinitionRequestResult{ .definition_link_array = try p.read([]const DefinitionLink) };
    }
};

pub const DeclarationRequestResult = union(enum) {
    declaration: Declaration,
    declaration_link_array: []const DeclarationLink,

    pub fn json_parse(p: *json.Parser) !DeclarationRequestResult {
        const m = p.mark();
        if (p.read(Declaration)) |v| return DeclarationRequestResult{ .declaration = v } else |_| p.reset(m);
        return DeclarationRequestResult{ .declaration_link_array = try p.read([]const DeclarationLink) };
    }
};

pub const SemanticTokensDeltaRequestResult = union(enum) {
    semantic_tokens: SemanticTokens,
    semantic_tokens_delta: SemanticTokensDelta,

    pub fn json_parse(p: *json.Parser) !SemanticTokensDeltaRequestResult {
        const m = p.mark();
        if (p.read(SemanticTokens)) |v| return SemanticTokensDeltaRequestResult{ .semantic_tokens = v }
        else |_| p.reset(m);
        return SemanticTokensDeltaRequestResult{ .semantic_tokens_delta = try p.read(SemanticTokensDelta) };
    }
};

pub const InlineCompletionRequestResult = union(enum) {
    inline_completion_list: InlineCompletionList,
    inline_completion_item_array: []const InlineCompletionItem,

    pub fn json_parse(p: *json.Parser) !InlineCompletionRequestResult {
        const m = p.mark();
        if (p.read(InlineCompletionList)) |v| return InlineCompletionRequestResult{ .inline_completion_list = v }
        else |_| p.reset(m);
        return InlineCompletionRequestResult{
            .inline_completion_item_array = try p.read([]const InlineCompletionItem)
        };
    }
};

pub const CompletionRequestResult = union(enum) {
    completion_item_array: []const CompletionItem,
    completion_list: CompletionList,

    pub fn json_parse(p: *json.Parser) !CompletionRequestResult {
        const m = p.mark();
        if (p.read([]const CompletionItem)) |v| return CompletionRequestResult{ .completion_item_array = v }
        else |_| p.reset(m);
        return CompletionRequestResult{ .completion_list = try p.read(CompletionList) };
    }
};

pub const DefinitionRequestResult = union(enum) {
    definition: Definition,
    definition_link_array: []const DefinitionLink,

    pub fn json_parse(p: *json.Parser) !DefinitionRequestResult {
        const m = p.mark();
        if (p.read(Definition)) |v| return DefinitionRequestResult{ .definition = v } else |_| p.reset(m);
        return DefinitionRequestResult{ .definition_link_array = try p.read([]const DefinitionLink) };
    }
};

pub const DocumentSymbolRequestResult = union(enum) {
    symbol_information_array: []const SymbolInformation,
    document_symbol_array: []const DocumentSymbol,

    pub fn json_parse(p: *json.Parser) !DocumentSymbolRequestResult {
        const m = p.mark();
        if (p.read([]const SymbolInformation)) |v| return DocumentSymbolRequestResult{ .symbol_information_array = v }
        else |_| p.reset(m);
        return DocumentSymbolRequestResult{ .document_symbol_array = try p.read([]const DocumentSymbol) };
    }
};

pub const CodeActionRequestResultItem = union(enum) {
    command: Command,
    code_action: CodeAction,

    pub fn json_parse(p: *json.Parser) !CodeActionRequestResultItem {
        const m = p.mark();
        if (p.read(Command)) |v| return CodeActionRequestResultItem{ .command = v } else |_| p.reset(m);
        return CodeActionRequestResultItem{ .code_action = try p.read(CodeAction) };
    }
};

pub const WorkspaceSymbolRequestResult = union(enum) {
    symbol_information_array: []const SymbolInformation,
    workspace_symbol_array: []const WorkspaceSymbol,

    pub fn json_parse(p: *json.Parser) !WorkspaceSymbolRequestResult {
        const m = p.mark();
        if (p.read([]const SymbolInformation)) |v| return WorkspaceSymbolRequestResult{ .symbol_information_array = v }
        else |_| p.reset(m);
        return WorkspaceSymbolRequestResult{ .workspace_symbol_array = try p.read([]const WorkspaceSymbol) };
    }
};

// A request to resolve the implementation locations of a symbol at a given text
// document position. The request's parameter is of type {@link TextDocumentPositionParams}
// the response is of type {@link Definition} or a Thenable that resolves to such.
// textDocument/implementation (client → server)
pub const ImplementationRequest = struct {
    pub const method = "textDocument/implementation";
    pub const Params = ImplementationParams;
    pub const Result = ?ImplementationRequestResult;
};

// A request to resolve the type definition locations of a symbol at a given text
// document position. The request's parameter is of type {@link TextDocumentPositionParams}
// the response is of type {@link Definition} or a Thenable that resolves to such.
// textDocument/typeDefinition (client → server)
pub const TypeDefinitionRequest = struct {
    pub const method = "textDocument/typeDefinition";
    pub const Params = TypeDefinitionParams;
    pub const Result = ?TypeDefinitionRequestResult;
};

// The `workspace/workspaceFolders` is sent from the server to the client to fetch the open workspace folders.
// workspace/workspaceFolders (server → client)
pub const WorkspaceFoldersRequest = struct {
    pub const method = "workspace/workspaceFolders";
    pub const Params = void;
    pub const Result = ?[]const WorkspaceFolder;
};

// The 'workspace/configuration' request is sent from the server to the client to fetch a certain
// configuration setting.
// workspace/configuration (server → client)
pub const ConfigurationRequest = struct {
    pub const method = "workspace/configuration";
    pub const Params = ConfigurationParams;
    pub const Result = []const json.Value;
};

// A request to list all color symbols found in a given text document. The request's
// parameter is of type {@link DocumentColorParams} the
// response is of type {@link ColorInformation ColorInformation[]} or a Thenable
// textDocument/documentColor (client → server)
pub const DocumentColorRequest = struct {
    pub const method = "textDocument/documentColor";
    pub const Params = DocumentColorParams;
    pub const Result = []const ColorInformation;
};

// A request to list all presentation for a color. The request's
// parameter is of type {@link ColorPresentationParams} the
// response is of type {@link ColorPresentation ColorPresentation[]} or a Thenable
// textDocument/colorPresentation (client → server)
pub const ColorPresentationRequest = struct {
    pub const method = "textDocument/colorPresentation";
    pub const Params = ColorPresentationParams;
    pub const Result = []const ColorPresentation;
};

// A request to provide folding ranges in a document. The request's
// parameter is of type {@link FoldingRangeParams}, the
// response is of type {@link FoldingRangeList} or a Thenable
// textDocument/foldingRange (client → server)
pub const FoldingRangeRequest = struct {
    pub const method = "textDocument/foldingRange";
    pub const Params = FoldingRangeParams;
    pub const Result = ?[]const FoldingRange;
};

// A request to refresh the folding ranges in a document.
// workspace/foldingRange/refresh (server → client)
pub const FoldingRangeRefreshRequest = struct {
    pub const method = "workspace/foldingRange/refresh";
    pub const Params = void;
    pub const Result = void;
};

// A request to resolve the type definition locations of a symbol at a given text
// document position. The request's parameter is of type {@link TextDocumentPositionParams}
// the response is of type {@link Declaration} or a typed array of {@link DeclarationLink}
// textDocument/declaration (client → server)
pub const DeclarationRequest = struct {
    pub const method = "textDocument/declaration";
    pub const Params = DeclarationParams;
    pub const Result = ?DeclarationRequestResult;
};

// A request to provide selection ranges in a document. The request's
// parameter is of type {@link SelectionRangeParams}, the
// response is of type {@link SelectionRange SelectionRange[]} or a Thenable
// textDocument/selectionRange (client → server)
pub const SelectionRangeRequest = struct {
    pub const method = "textDocument/selectionRange";
    pub const Params = SelectionRangeParams;
    pub const Result = ?[]const SelectionRange;
};

// The `window/workDoneProgress/create` request is sent from the server to the client to initiate progress
// reporting from the server.
// window/workDoneProgress/create (server → client)
pub const WorkDoneProgressCreateRequest = struct {
    pub const method = "window/workDoneProgress/create";
    pub const Params = WorkDoneProgressCreateParams;
    pub const Result = void;
};

// A request to result a `CallHierarchyItem` in a document at a given position.
// Can be used as an input to an incoming or outgoing call hierarchy.
// textDocument/prepareCallHierarchy (client → server)
pub const CallHierarchyPrepareRequest = struct {
    pub const method = "textDocument/prepareCallHierarchy";
    pub const Params = CallHierarchyPrepareParams;
    pub const Result = ?[]const CallHierarchyItem;
};

// A request to resolve the incoming calls for a given `CallHierarchyItem`.
// callHierarchy/incomingCalls (client → server)
pub const CallHierarchyIncomingCallsRequest = struct {
    pub const method = "callHierarchy/incomingCalls";
    pub const Params = CallHierarchyIncomingCallsParams;
    pub const Result = ?[]const CallHierarchyIncomingCall;
};

// A request to resolve the outgoing calls for a given `CallHierarchyItem`.
// callHierarchy/outgoingCalls (client → server)
pub const CallHierarchyOutgoingCallsRequest = struct {
    pub const method = "callHierarchy/outgoingCalls";
    pub const Params = CallHierarchyOutgoingCallsParams;
    pub const Result = ?[]const CallHierarchyOutgoingCall;
};

// textDocument/semanticTokens/full (client → server)
pub const SemanticTokensRequest = struct {
    pub const method = "textDocument/semanticTokens/full";
    pub const Params = SemanticTokensParams;
    pub const Result = ?SemanticTokens;
};

// textDocument/semanticTokens/full/delta (client → server)
pub const SemanticTokensDeltaRequest = struct {
    pub const method = "textDocument/semanticTokens/full/delta";
    pub const Params = SemanticTokensDeltaParams;
    pub const Result = ?SemanticTokensDeltaRequestResult;
};

// textDocument/semanticTokens/range (client → server)
pub const SemanticTokensRangeRequest = struct {
    pub const method = "textDocument/semanticTokens/range";
    pub const Params = SemanticTokensRangeParams;
    pub const Result = ?SemanticTokens;
};

// workspace/semanticTokens/refresh (server → client)
pub const SemanticTokensRefreshRequest = struct {
    pub const method = "workspace/semanticTokens/refresh";
    pub const Params = void;
    pub const Result = void;
};

// A request to show a document. This request might open an
// external program depending on the value of the URI to open.
// For example a request to open `https://code.visualstudio.com/`
// window/showDocument (server → client)
pub const ShowDocumentRequest = struct {
    pub const method = "window/showDocument";
    pub const Params = ShowDocumentParams;
    pub const Result = ShowDocumentResult;
};

// A request to provide ranges that can be edited together.
// textDocument/linkedEditingRange (client → server)
pub const LinkedEditingRangeRequest = struct {
    pub const method = "textDocument/linkedEditingRange";
    pub const Params = LinkedEditingRangeParams;
    pub const Result = ?LinkedEditingRanges;
};

// The will create files request is sent from the client to the server before files are actually
// created as long as the creation is triggered from within the client.
// workspace/willCreateFiles (client → server)
pub const WillCreateFilesRequest = struct {
    pub const method = "workspace/willCreateFiles";
    pub const Params = CreateFilesParams;
    pub const Result = ?WorkspaceEdit;
};

// The will rename files request is sent from the client to the server before files are actually
// renamed as long as the rename is triggered from within the client.
// workspace/willRenameFiles (client → server)
pub const WillRenameFilesRequest = struct {
    pub const method = "workspace/willRenameFiles";
    pub const Params = RenameFilesParams;
    pub const Result = ?WorkspaceEdit;
};

// The did delete files notification is sent from the client to the server when
// files were deleted from within the client.
// workspace/willDeleteFiles (client → server)
pub const WillDeleteFilesRequest = struct {
    pub const method = "workspace/willDeleteFiles";
    pub const Params = DeleteFilesParams;
    pub const Result = ?WorkspaceEdit;
};

// A request to get the moniker of a symbol at a given text document position.
// The request parameter is of type {@link TextDocumentPositionParams}.
// The response is of type {@link Moniker Moniker[]} or `null`.
// textDocument/moniker (client → server)
pub const MonikerRequest = struct {
    pub const method = "textDocument/moniker";
    pub const Params = MonikerParams;
    pub const Result = ?[]const Moniker;
};

// A request to result a `TypeHierarchyItem` in a document at a given position.
// Can be used as an input to a subtypes or supertypes type hierarchy.
// textDocument/prepareTypeHierarchy (client → server)
pub const TypeHierarchyPrepareRequest = struct {
    pub const method = "textDocument/prepareTypeHierarchy";
    pub const Params = TypeHierarchyPrepareParams;
    pub const Result = ?[]const TypeHierarchyItem;
};

// A request to resolve the supertypes for a given `TypeHierarchyItem`.
// typeHierarchy/supertypes (client → server)
pub const TypeHierarchySupertypesRequest = struct {
    pub const method = "typeHierarchy/supertypes";
    pub const Params = TypeHierarchySupertypesParams;
    pub const Result = ?[]const TypeHierarchyItem;
};

// A request to resolve the subtypes for a given `TypeHierarchyItem`.
// typeHierarchy/subtypes (client → server)
pub const TypeHierarchySubtypesRequest = struct {
    pub const method = "typeHierarchy/subtypes";
    pub const Params = TypeHierarchySubtypesParams;
    pub const Result = ?[]const TypeHierarchyItem;
};

// A request to provide inline values in a document. The request's parameter is of
// type {@link InlineValueParams}, the response is of type
// {@link InlineValue InlineValue[]} or a Thenable that resolves to such.
// textDocument/inlineValue (client → server)
pub const InlineValueRequest = struct {
    pub const method = "textDocument/inlineValue";
    pub const Params = InlineValueParams;
    pub const Result = ?[]const InlineValue;
};

// workspace/inlineValue/refresh (server → client)
pub const InlineValueRefreshRequest = struct {
    pub const method = "workspace/inlineValue/refresh";
    pub const Params = void;
    pub const Result = void;
};

// A request to provide inlay hints in a document. The request's parameter is of
// type {@link InlayHintsParams}, the response is of type
// {@link InlayHint InlayHint[]} or a Thenable that resolves to such.
// textDocument/inlayHint (client → server)
pub const InlayHintRequest = struct {
    pub const method = "textDocument/inlayHint";
    pub const Params = InlayHintParams;
    pub const Result = ?[]const InlayHint;
};

// A request to resolve additional properties for an inlay hint.
// The request's parameter is of type {@link InlayHint}, the response is
// of type {@link InlayHint} or a Thenable that resolves to such.
// inlayHint/resolve (client → server)
pub const InlayHintResolveRequest = struct {
    pub const method = "inlayHint/resolve";
    pub const Params = InlayHint;
    pub const Result = InlayHint;
};

// workspace/inlayHint/refresh (server → client)
pub const InlayHintRefreshRequest = struct {
    pub const method = "workspace/inlayHint/refresh";
    pub const Params = void;
    pub const Result = void;
};

// The document diagnostic request definition.
// textDocument/diagnostic (client → server)
pub const DocumentDiagnosticRequest = struct {
    pub const method = "textDocument/diagnostic";
    pub const Params = DocumentDiagnosticParams;
    pub const Result = DocumentDiagnosticReport;
};

// The workspace diagnostic request definition.
// workspace/diagnostic (client → server)
pub const WorkspaceDiagnosticRequest = struct {
    pub const method = "workspace/diagnostic";
    pub const Params = WorkspaceDiagnosticParams;
    pub const Result = WorkspaceDiagnosticReport;
};

// The diagnostic refresh request definition.
// workspace/diagnostic/refresh (server → client)
pub const DiagnosticRefreshRequest = struct {
    pub const method = "workspace/diagnostic/refresh";
    pub const Params = void;
    pub const Result = void;
};

// A request to provide inline completions in a document. The request's parameter is of
// type {@link InlineCompletionParams}, the response is of type
// {@link InlineCompletion InlineCompletion[]} or a Thenable that resolves to such.
// textDocument/inlineCompletion (client → server)
pub const InlineCompletionRequest = struct {
    pub const method = "textDocument/inlineCompletion";
    pub const Params = InlineCompletionParams;
    pub const Result = ?InlineCompletionRequestResult;
};

// The `workspace/textDocumentContent` request is sent from the client to the
// server to request the content of a text document.
// workspace/textDocumentContent (client → server)
pub const TextDocumentContentRequest = struct {
    pub const method = "workspace/textDocumentContent";
    pub const Params = TextDocumentContentParams;
    pub const Result = TextDocumentContentResult;
};

// The `workspace/textDocumentContent` request is sent from the server to the client to refresh
// the content of a specific text document.
// workspace/textDocumentContent/refresh (server → client)
pub const TextDocumentContentRefreshRequest = struct {
    pub const method = "workspace/textDocumentContent/refresh";
    pub const Params = TextDocumentContentRefreshParams;
    pub const Result = void;
};

// The `client/registerCapability` request is sent from the server to the client to register a new capability
// handler on the client side.
// client/registerCapability (server → client)
pub const RegistrationRequest = struct {
    pub const method = "client/registerCapability";
    pub const Params = RegistrationParams;
    pub const Result = void;
};

// The `client/unregisterCapability` request is sent from the server to the client to unregister a previously registered capability
// handler on the client side.
// client/unregisterCapability (server → client)
pub const UnregistrationRequest = struct {
    pub const method = "client/unregisterCapability";
    pub const Params = UnregistrationParams;
    pub const Result = void;
};

// The initialize request is sent from the client to the server.
// It is sent once as the request after starting up the server.
// The requests parameter is of type {@link InitializeParams}
// initialize (client → server)
pub const InitializeRequest = struct {
    pub const method = "initialize";
    pub const Params = InitializeParams;
    pub const Result = InitializeResult;
};

// A shutdown request is sent from the client to the server.
// It is sent once when the client decides to shutdown the
// server. The only notification that is sent after a shutdown request
// shutdown (client → server)
pub const ShutdownRequest = struct {
    pub const method = "shutdown";
    pub const Params = void;
    pub const Result = void;
};

// The show message request is sent from the server to the client to show a message
// and a set of options actions to the user.
// window/showMessageRequest (server → client)
pub const ShowMessageRequest = struct {
    pub const method = "window/showMessageRequest";
    pub const Params = ShowMessageRequestParams;
    pub const Result = ?MessageActionItem;
};

// A document will save request is sent from the client to the server before
// the document is actually saved. The request can return an array of TextEdits
// which will be applied to the text document before it is saved. Please note that
// textDocument/willSaveWaitUntil (client → server)
pub const WillSaveTextDocumentWaitUntilRequest = struct {
    pub const method = "textDocument/willSaveWaitUntil";
    pub const Params = WillSaveTextDocumentParams;
    pub const Result = ?[]const TextEdit;
};

// Request to request completion at a given text document position. The request's
// parameter is of type {@link TextDocumentPosition} the response
// is of type {@link CompletionItem CompletionItem[]} or {@link CompletionList}
// textDocument/completion (client → server)
pub const CompletionRequest = struct {
    pub const method = "textDocument/completion";
    pub const Params = CompletionParams;
    pub const Result = ?CompletionRequestResult;
};

// Request to resolve additional information for a given completion item.The request's
// parameter is of type {@link CompletionItem} the response
// is of type {@link CompletionItem} or a Thenable that resolves to such.
// completionItem/resolve (client → server)
pub const CompletionResolveRequest = struct {
    pub const method = "completionItem/resolve";
    pub const Params = CompletionItem;
    pub const Result = CompletionItem;
};

// Request to request hover information at a given text document position. The request's
// parameter is of type {@link TextDocumentPosition} the response is of
// type {@link Hover} or a Thenable that resolves to such.
// textDocument/hover (client → server)
pub const HoverRequest = struct {
    pub const method = "textDocument/hover";
    pub const Params = HoverParams;
    pub const Result = ?Hover;
};

// textDocument/signatureHelp (client → server)
pub const SignatureHelpRequest = struct {
    pub const method = "textDocument/signatureHelp";
    pub const Params = SignatureHelpParams;
    pub const Result = ?SignatureHelp;
};

// A request to resolve the definition location of a symbol at a given text
// document position. The request's parameter is of type {@link TextDocumentPosition}
// the response is of either type {@link Definition} or a typed array of
// textDocument/definition (client → server)
pub const DefinitionRequest = struct {
    pub const method = "textDocument/definition";
    pub const Params = DefinitionParams;
    pub const Result = ?DefinitionRequestResult;
};

// A request to resolve project-wide references for the symbol denoted
// by the given text document position. The request's parameter is of
// type {@link ReferenceParams} the response is of type
// textDocument/references (client → server)
pub const ReferencesRequest = struct {
    pub const method = "textDocument/references";
    pub const Params = ReferenceParams;
    pub const Result = ?[]const Location;
};

// Request to resolve a {@link DocumentHighlight} for a given
// text document position. The request's parameter is of type {@link TextDocumentPosition}
// the request response is an array of type {@link DocumentHighlight}
// textDocument/documentHighlight (client → server)
pub const DocumentHighlightRequest = struct {
    pub const method = "textDocument/documentHighlight";
    pub const Params = DocumentHighlightParams;
    pub const Result = ?[]const DocumentHighlight;
};

// A request to list all symbols found in a given text document. The request's
// parameter is of type {@link TextDocumentIdentifier} the
// response is of type {@link SymbolInformation SymbolInformation[]} or a Thenable
// textDocument/documentSymbol (client → server)
pub const DocumentSymbolRequest = struct {
    pub const method = "textDocument/documentSymbol";
    pub const Params = DocumentSymbolParams;
    pub const Result = ?DocumentSymbolRequestResult;
};

// A request to provide commands for the given text document and range.
// textDocument/codeAction (client → server)
pub const CodeActionRequest = struct {
    pub const method = "textDocument/codeAction";
    pub const Params = CodeActionParams;
    pub const Result = ?[]const CodeActionRequestResultItem;
};

// Request to resolve additional information for a given code action.The request's
// parameter is of type {@link CodeAction} the response
// is of type {@link CodeAction} or a Thenable that resolves to such.
// codeAction/resolve (client → server)
pub const CodeActionResolveRequest = struct {
    pub const method = "codeAction/resolve";
    pub const Params = CodeAction;
    pub const Result = CodeAction;
};

// A request to list project-wide symbols matching the query string given
// by the {@link WorkspaceSymbolParams}. The response is
// of type {@link SymbolInformation SymbolInformation[]} or a Thenable that
// workspace/symbol (client → server)
pub const WorkspaceSymbolRequest = struct {
    pub const method = "workspace/symbol";
    pub const Params = WorkspaceSymbolParams;
    pub const Result = ?WorkspaceSymbolRequestResult;
};

// A request to resolve the range inside the workspace
// symbol's location.
// workspaceSymbol/resolve (client → server)
pub const WorkspaceSymbolResolveRequest = struct {
    pub const method = "workspaceSymbol/resolve";
    pub const Params = WorkspaceSymbol;
    pub const Result = WorkspaceSymbol;
};

// A request to provide code lens for the given text document.
// textDocument/codeLens (client → server)
pub const CodeLensRequest = struct {
    pub const method = "textDocument/codeLens";
    pub const Params = CodeLensParams;
    pub const Result = ?[]const CodeLens;
};

// A request to resolve a command for a given code lens.
// codeLens/resolve (client → server)
pub const CodeLensResolveRequest = struct {
    pub const method = "codeLens/resolve";
    pub const Params = CodeLens;
    pub const Result = CodeLens;
};

// A request to refresh all code actions
// workspace/codeLens/refresh (server → client)
pub const CodeLensRefreshRequest = struct {
    pub const method = "workspace/codeLens/refresh";
    pub const Params = void;
    pub const Result = void;
};

// A request to provide document links
// textDocument/documentLink (client → server)
pub const DocumentLinkRequest = struct {
    pub const method = "textDocument/documentLink";
    pub const Params = DocumentLinkParams;
    pub const Result = ?[]const DocumentLink;
};

// Request to resolve additional information for a given document link. The request's
// parameter is of type {@link DocumentLink} the response
// is of type {@link DocumentLink} or a Thenable that resolves to such.
// documentLink/resolve (client → server)
pub const DocumentLinkResolveRequest = struct {
    pub const method = "documentLink/resolve";
    pub const Params = DocumentLink;
    pub const Result = DocumentLink;
};

// A request to format a whole document.
// textDocument/formatting (client → server)
pub const DocumentFormattingRequest = struct {
    pub const method = "textDocument/formatting";
    pub const Params = DocumentFormattingParams;
    pub const Result = ?[]const TextEdit;
};

// A request to format a range in a document.
// textDocument/rangeFormatting (client → server)
pub const DocumentRangeFormattingRequest = struct {
    pub const method = "textDocument/rangeFormatting";
    pub const Params = DocumentRangeFormattingParams;
    pub const Result = ?[]const TextEdit;
};

// A request to format ranges in a document.
// textDocument/rangesFormatting (client → server)
pub const DocumentRangesFormattingRequest = struct {
    pub const method = "textDocument/rangesFormatting";
    pub const Params = DocumentRangesFormattingParams;
    pub const Result = ?[]const TextEdit;
};

// A request to format a document on type.
// textDocument/onTypeFormatting (client → server)
pub const DocumentOnTypeFormattingRequest = struct {
    pub const method = "textDocument/onTypeFormatting";
    pub const Params = DocumentOnTypeFormattingParams;
    pub const Result = ?[]const TextEdit;
};

// A request to rename a symbol.
// textDocument/rename (client → server)
pub const RenameRequest = struct {
    pub const method = "textDocument/rename";
    pub const Params = RenameParams;
    pub const Result = ?WorkspaceEdit;
};

// A request to test and perform the setup necessary for a rename.
// textDocument/prepareRename (client → server)
pub const PrepareRenameRequest = struct {
    pub const method = "textDocument/prepareRename";
    pub const Params = PrepareRenameParams;
    pub const Result = ?PrepareRenameResult;
};

// A request send from the client to the server to execute a command. The request might return
// a workspace edit which the client will apply to the workspace.
// workspace/executeCommand (client → server)
pub const ExecuteCommandRequest = struct {
    pub const method = "workspace/executeCommand";
    pub const Params = ExecuteCommandParams;
    pub const Result = ?json.Value;
};

// A request sent from the server to the client to modified certain resources.
// workspace/applyEdit (server → client)
pub const ApplyWorkspaceEditRequest = struct {
    pub const method = "workspace/applyEdit";
    pub const Params = ApplyWorkspaceEditParams;
    pub const Result = ApplyWorkspaceEditResult;
};

// The `workspace/didChangeWorkspaceFolders` notification is sent from the client to the server when the workspace
// folder configuration changes.
// workspace/didChangeWorkspaceFolders (client → server)
pub const DidChangeWorkspaceFoldersNotification = struct {
    pub const method = "workspace/didChangeWorkspaceFolders";
    pub const Params = DidChangeWorkspaceFoldersParams;
};

// The `window/workDoneProgress/cancel` notification is sent from  the client to the server to cancel a progress
// initiated on the server side.
// window/workDoneProgress/cancel (client → server)
pub const WorkDoneProgressCancelNotification = struct {
    pub const method = "window/workDoneProgress/cancel";
    pub const Params = WorkDoneProgressCancelParams;
};

// The did create files notification is sent from the client to the server when
// files were created from within the client.
// workspace/didCreateFiles (client → server)
pub const DidCreateFilesNotification = struct {
    pub const method = "workspace/didCreateFiles";
    pub const Params = CreateFilesParams;
};

// The did rename files notification is sent from the client to the server when
// files were renamed from within the client.
// workspace/didRenameFiles (client → server)
pub const DidRenameFilesNotification = struct {
    pub const method = "workspace/didRenameFiles";
    pub const Params = RenameFilesParams;
};

// The will delete files request is sent from the client to the server before files are actually
// deleted as long as the deletion is triggered from within the client.
// workspace/didDeleteFiles (client → server)
pub const DidDeleteFilesNotification = struct {
    pub const method = "workspace/didDeleteFiles";
    pub const Params = DeleteFilesParams;
};

// A notification sent when a notebook opens.
// notebookDocument/didOpen (client → server)
pub const DidOpenNotebookDocumentNotification = struct {
    pub const method = "notebookDocument/didOpen";
    pub const Params = DidOpenNotebookDocumentParams;
};

// notebookDocument/didChange (client → server)
pub const DidChangeNotebookDocumentNotification = struct {
    pub const method = "notebookDocument/didChange";
    pub const Params = DidChangeNotebookDocumentParams;
};

// A notification sent when a notebook document is saved.
// notebookDocument/didSave (client → server)
pub const DidSaveNotebookDocumentNotification = struct {
    pub const method = "notebookDocument/didSave";
    pub const Params = DidSaveNotebookDocumentParams;
};

// A notification sent when a notebook closes.
// notebookDocument/didClose (client → server)
pub const DidCloseNotebookDocumentNotification = struct {
    pub const method = "notebookDocument/didClose";
    pub const Params = DidCloseNotebookDocumentParams;
};

// The initialized notification is sent from the client to the
// server after the client is fully initialized and the server
// is allowed to send requests from the server to the client.
// initialized (client → server)
pub const InitializedNotification = struct {
    pub const method = "initialized";
    pub const Params = InitializedParams;
};

// The exit event is sent from the client to the server to
// ask the server to exit its process.
// exit (client → server)
pub const ExitNotification = struct {
    pub const method = "exit";
    pub const Params = void;
};

// The configuration change notification is sent from the client to the server
// when the client's configuration has changed. The notification contains
// the changed configuration as defined by the language client.
// workspace/didChangeConfiguration (client → server)
pub const DidChangeConfigurationNotification = struct {
    pub const method = "workspace/didChangeConfiguration";
    pub const Params = DidChangeConfigurationParams;
};

// The show message notification is sent from a server to a client to ask
// the client to display a particular message in the user interface.
// window/showMessage (server → client)
pub const ShowMessageNotification = struct {
    pub const method = "window/showMessage";
    pub const Params = ShowMessageParams;
};

// The log message notification is sent from the server to the client to ask
// the client to log a particular message.
// window/logMessage (server → client)
pub const LogMessageNotification = struct {
    pub const method = "window/logMessage";
    pub const Params = LogMessageParams;
};

// The telemetry event notification is sent from the server to the client to ask
// the client to log telemetry data.
// telemetry/event (server → client)
pub const TelemetryEventNotification = struct {
    pub const method = "telemetry/event";
    pub const Params = json.Value;
};

// The document open notification is sent from the client to the server to signal
// newly opened text documents. The document's truth is now managed by the client
// and the server must not try to read the document's truth using the document's
// textDocument/didOpen (client → server)
pub const DidOpenTextDocumentNotification = struct {
    pub const method = "textDocument/didOpen";
    pub const Params = DidOpenTextDocumentParams;
};

// The document change notification is sent from the client to the server to signal
// changes to a text document.
// textDocument/didChange (client → server)
pub const DidChangeTextDocumentNotification = struct {
    pub const method = "textDocument/didChange";
    pub const Params = DidChangeTextDocumentParams;
};

// The document close notification is sent from the client to the server when
// the document got closed in the client. The document's truth now exists where
// the document's uri points to (e.g. if the document's uri is a file uri the
// textDocument/didClose (client → server)
pub const DidCloseTextDocumentNotification = struct {
    pub const method = "textDocument/didClose";
    pub const Params = DidCloseTextDocumentParams;
};

// The document save notification is sent from the client to the server when
// the document got saved in the client.
// textDocument/didSave (client → server)
pub const DidSaveTextDocumentNotification = struct {
    pub const method = "textDocument/didSave";
    pub const Params = DidSaveTextDocumentParams;
};

// A document will save notification is sent from the client to the server before
// the document is actually saved.
// textDocument/willSave (client → server)
pub const WillSaveTextDocumentNotification = struct {
    pub const method = "textDocument/willSave";
    pub const Params = WillSaveTextDocumentParams;
};

// The watched files notification is sent from the client to the server when
// the client detects changes to file watched by the language client.
// workspace/didChangeWatchedFiles (client → server)
pub const DidChangeWatchedFilesNotification = struct {
    pub const method = "workspace/didChangeWatchedFiles";
    pub const Params = DidChangeWatchedFilesParams;
};

// Diagnostics notification are sent from the server to the client to signal
// results of validation runs.
// textDocument/publishDiagnostics (server → client)
pub const PublishDiagnosticsNotification = struct {
    pub const method = "textDocument/publishDiagnostics";
    pub const Params = PublishDiagnosticsParams;
};

// $/setTrace (client → server)
pub const SetTraceNotification = struct {
    pub const method = "$/setTrace";
    pub const Params = SetTraceParams;
};

// $/logTrace (server → client)
pub const LogTraceNotification = struct {
    pub const method = "$/logTrace";
    pub const Params = LogTraceParams;
};

// $/cancelRequest (both ways)
pub const CancelNotification = struct {
    pub const method = "$/cancelRequest";
    pub const Params = CancelParams;
};

// $/progress (both ways)
pub const ProgressNotification = struct {
    pub const method = "$/progress";
    pub const Params = ProgressParams;
};
