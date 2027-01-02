//*
用 basalt 写的 basalt 语言服务器：std.lsp 管生命周期和文档表，分析（analysis.bsl）、查询（queries.bsl）、补全（completion.bsl）
都是 basalt 写的检查器做的。
- 打开、改了文档：把文字交给会话（没存盘的那份），把它当入口重新查一遍，发诊断（有诊断的文件发；没有的只在以前发过时发一次空的清掉，
  分析里有整个 std，不能每个都发）；存盘、磁盘上的 .bsl / package.jsonc 变了（客户端支持就在 initialized 时注册监视）：
  开着的文档都重查（没开的文件、别的工具改的照磁盘上的）
- 悬停、跳转、引用、大纲、语义着色、类型提示、代码动作、改名：查这个文档最近一次的分析（改不了名回 RequestFailed 带上为什么）；
  参数提示按文档现在的文字找调用、拿最近一次的分析找函数；补全当场再查；格式化整篇换（format.bsl）
- 打开、存盘时在后台收优化备注（按 release 档编一遍，向量化了的、没做成的优化记成提示，和分析的诊断合起来发）
- 打开文档时有同一代、装着它的分析就共用（最近的几份分析文件都关了也留着，keepAnalyses）；没有的在读的循环里当场查，
  parallelAnalyses 大于 1 时放到别的线程查（读的循环接着收别的文档的请求，几份分析同时查；这个文档的请求等它查完），
  开着的、在查的同一个入口的世界常常装着后来打开的文件：等一份查完先试试能不能共用再自己查（同 typescript-go 的
  RefCountCache.AcquireOrError：同一份东西的并发未命中排在一起）；改动先记下，后台的一个线程等安静了 debounce_ms（默认 150 ms）再查最新的那份
  （连着打字时不每个键都整个重查；debounce_ms 是 0 时都当场做）；备注排在查之后、一次一个；请求在别的任务里并发查：会话一把锁（没存盘的文件），分析表一把锁（只管换和拿），
  分析的时候请求照样查旧的那份；旧的按引用计数放（换下来时还有请求在查的，最后一个查完的放）
*//

import std.io;
import std.diag.log;
import std.thread.sync;
import std.thread;
import std.core.time;
import std.core.mem;
import std.heap;
import std.core.json;
import std.core.collections.{List, HashMap, RawList, Set};
import std.core.fmt;
import std.jsonrpc;
import std.lsp;
import basalt.syntax.format as formatter;
import ..analysis;
import basalt.front.checker.{Span};
import ..dependents.{Around, Dependents, Target};
import ..queries;
import ..structure;
import ..completion;

// 请求的记录写进的文件（lsp.Server.trace_to 的 Writer）；打不开就不记
const TraceFile = struct {
    file: ?io.File = null,

    // 每个服务一个文件（名字是起的时刻），目录里只留最新的 8 个
    fn open(dir: []const u8) TraceFile {
        io.blocking().make_path(dir) catch {};
        var arena = mem.Arena.init(heap.gpa());
        defer arena.deinit();
        const al = arena.allocator();
        if (io.fs.read_dir_path(al, dir)) |entries| {
            var old = List(io.Stat).init(al);
            var paths = List([]const u8).init(al);
            for e in entries {
                const p = io.path.join(al, dir, e.name);
                if (io.fs.stat_path(p)) |st| {
                    old.push(st);
                    paths.push(p);
                } else |_| {}
            }
            while (paths.items.len >= 8) { // 删最旧的
                var k: usize = 0;
                for st, i in old.items, [0..) {
                    if (st.modified_ns < old.items[k].modified_ns) k = i;
                }
                io.blocking().delete(paths.items[k]) catch {};
                old.swap_remove(k);
                paths.swap_remove(k);
            }
            paths.deinit();
            old.deinit();
        } else |_| {}
        const path = fmt.alloc_print(al, $"{dir}/{time.Instant.now().ns}.log");
        const f = io.blocking()
            .open(path, .{ .write = true, .read = false, .create = true, .truncate = true }) catch return .{};
        return .{ .file = f };
    }

    pub fn write(self: *TraceFile, bytes: []const u8) !void {
        if (self.file) |f| f.write_all(io.blocking(), bytes) catch return error.write_failed;
    }

    fn close(self: *TraceFile) void {
        if (self.file) |f| f.close(io.blocking());
        self.file = null;
    }
};

const max_dependents = 24; // 找引用最多再查几个用到它的包（一个几秒）

pub const Server = struct {
    a: mem.Allocator,
    fs: io.Io,
    session: analysis.Session,
    session_lock: io.Mutex = .{}, // session（没存盘的文件：分析、补全读它）
    table_lock: io.Mutex = .{}, // analyses
    around: Around, // 找引用、改名去别的包里看
    analyses: HashMap([]const u8, *Entry) = .{}, // 文档的路径 → 最近一次分析（Entry 单独分配：表长了也不挪，查着的请求拿得住）
    diags: Diagnostics,
    debounce_ms: u64 = 150,
    remarks: bool = true, // 打开、存盘时收优化备注（测试里用不着的关掉：要按 release 档编整个程序）
    // 后台的线程：改了还没查的文档（URI，等安静了再查）、要收备注的文档（排在查之后）
    queue_lock: io.Mutex = .{},
    dirty: RawList([]u8) = .{},
    unverified: RawList([]u8) = .{}, // 增量改过、停手以后要整个查一遍的
    verify_ms: u64 = 1500,
    in_place: u32 = 0, // 走了几次增量
    // 收优化备注的线程：要按 release 档编整个程序（大文件一分钟），所以不和重新检查排在一起——那样一打字，检查就排在它后面，跳转、补全、
    // 着色都落空（2026-12-22 用户的 CLion 里碰到的）。停手 remarks_ms 以后、检查都做完了才开始；又改了就停
    remarks_due: RawList([]u8) = .{},
    remarks_ms: u64 = 3000,
    remark_wake: sync.Event = .{ .auto_reset = true },
    remark_busy: u32 = 0,
    remark_cancel: bool = false,
    remarker: ?thread.Thread(void) = null,
    @align(8) last_change: u64 = 0, // 最后一次改动的时刻（单调时钟的纳秒）
    wake: sync.Event = .{ .auto_reset = true },
    stopping: bool = false,
    busy: u32 = 0, // 后台的线程正在做（拿走队列里的时在同一把锁里设上）
    worker: ?thread.Thread(void) = null,
    srv: ?*lsp.Server = null,
    snippets: bool = false, // 客户端认补全里的片段（$1、${1:名字}）
    creates: bool = false, // 客户端的改动里能新建文件
    watch: bool = false, // 客户端能动态注册 workspace/didChangeWatchedFiles
    // 文件都关了也留着的最近几份分析（table_lock 管；新的在后）：同一代里再打开它装着的文件直接用（关掉再打开、换着看文件、LSP 扫描）。
    // initializationOptions.keepAnalyses 改（0 是不留）；一份整个 std 的分析几百 MB 到 1 GB
    kept: RawList(*analysis.Analysis) = .{},
    keep_max: usize = 1,
    idle_ms: u64 = 5 * 60_000, // 这么久没人查的分析放掉（一份几百 MB，编辑器常常开着几个窗口），再有请求时重查；0 是不放
    idle: Set([]const u8) = .{}, // 因为闲着放掉的、还开着的文件（键从 self.a 分配；拿着 table_lock）
    // 打开文件时同时查几份（initializationOptions.parallelAnalyses）：1 是在读的循环里当场查（默认）
    parallel_max: u32 = 1,
    // 真的服务（main）设上：打开的在别的线程查，并且先只查这一个文件装上（着色、悬停马上能答），整个包的那份查完再换掉它。
    // 只查一个文件比整个包快几倍（12-23 量的，basalt-query 240 个测试：8.8 秒 → 1.4～3.8 秒），这一个文件的索引一行不差
    glance_max: u32 = 0, // 同时先查几个；0 是不先查
    glancing: u32 = 0, // 正在先查的（原子）
    opening: RawList([]u8) = .{}, // 在别的线程查着的打开的文档（URI；queue_lock 管）
    running: RawList(Running) = .{}, // 正在查的分析和它的取消标记（queue_lock 管）：同一个文档又改了、关了就置上
    analyzing: u32 = 0, // 正在查的打开（原子）
    openers: u32 = 0, // 还活着的查打开的线程（原子；stop 等它们）

    const Running = struct { uri: []u8, flag: *bool };

    // 比这还大的程序不在后台收优化备注：要把整个程序按 release 编一遍。ORM 的一个测试文件（一万两千个函数）收一次要一分半钟的处理器、
    // 多占 2 GB（12-23 用 basalt stacks 看到的），换来几条向量化的提示不值
    const remark_max_functions = 6000;

    const Entry = struct {
        path: []u8,
        an: *analysis.Analysis,
        version: i32 = 0, // 查的是文档的哪一版（编辑器给的版本号；磁盘上的、没打开的是 0）
        refs: u32 = 1, // 表里算一个、正在查的请求各算一个：减到 0 才放
        @align(8) used: u64 = 0, // 上次有请求查它（或装上）的时刻（单调时钟，纳秒）
    };

    pub fn init(fs: io.Io, a: mem.Allocator) Server {
        var s = analysis.Session.init(a);
        s.share_parses(); // 会话比它的分析活得长（deinit 先放掉表里的分析再放会话）：几份分析共用解析结果
        return .{ .a, .fs, .session = s, .diags = .{ .a, .fs }, .around = .init(a) };
    }

    pub fn deinit(self: *Server) void {
        self.stop();
        for an in self.kept.items { an.release(); }
        self.kept.deinit(self.a);
        for u in self.opening.items { mem.free(self.a, u); }
        self.opening.deinit(self.a);
        self.running.deinit(self.a); // 线程都停了：都摘掉了
        for u in self.dirty.items { mem.free(self.a, u); }
        self.dirty.deinit(self.a);
        for u in self.unverified.items { mem.free(self.a, u); }
        self.unverified.deinit(self.a);
        for u in self.remarks_due.items { mem.free(self.a, u); }
        self.remarks_due.deinit(self.a);
        self.diags.deinit();
        self.around.deinit();
        var it = self.analyses.iter();
        while (it.next()) |e| self.free_entry(e.value);
        self.analyses.deinit(self.a);
        var idle = self.idle.iter();
        while (idle.next()) |k| mem.free(self.a, k);
        self.idle.deinit(self.a);
        self.session.deinit();
    }

    // 跑到 exit；回来以前停掉后台的线程（它往 srv 里发诊断：srv 要比它活得长）。没做完的改动、备注不等
    pub fn serve(self: *Server, srv: *lsp.Server) !u8 {
        // 每个请求、通知记一行到 basalt-out/lsp-trace/<进程号>.log（起服务的目录下：CLion、VS Code 都在项目的根上起）——查编辑器发了什么、
        // 哪个慢；几个服务同时跑各写各的，一天以前的删掉（2026-12-14 加的：用户的 CLion 里语义着色不出来、沙箱里好好的，要看真实的请求）
        defer self.stop();
        var trace = TraceFile.open("basalt-out/lsp-trace");
        defer trace.close();
        if (trace.file != null) srv.trace_to(&trace as io.Writer);
        return srv.run(self as lsp.Handler);
    }

    // 停掉后台的线程（正在做的那一件做完；再调没事）；查打开的线程等它们查完
    fn stop(self: *Server) void {
        #atomic_store(&self.stopping, true, .release);
        while (#atomic_load(&self.openers, .acquire) != 0) thread.sleep(time.Duration.from_ms(2));
        if (self.worker) |*w| {
            #atomic_store(&self.stopping, true, .release);
            self.wake.set();
            w.join();
            self.worker = null;
        }
        if (self.remarker) |*r| { // 编着的那个模块编完就停
            #atomic_store(&self.remark_cancel, true, .release);
            self.remark_wake.set();
            r.join();
            self.remarker = null;
        }
    }

    // ------------------------------------------------------------ lsp.Handler

    pub fn capabilities(self: *Server, p: *const lsp.protocol.InitializeParams) lsp.protocol.ServerCapabilities {
        if (p.capabilities.workspace) |w| {
            if (w.did_change_watched_files) |f| self.watch = f.dynamic_registration ?? false;
            if (w.workspace_edit) |e| if (e.document_changes ?? false) {
                for x in e.resource_operations ?? &.{} { if (x == "create") self.creates = true; }
            };
        }
        if (p.capabilities.text_document) |t| if (t.completion) |k| if (k.completion_item) |i| {
            self.snippets = i.snippet_support ?? false;
        };
        if (p.initialization_options) |o| { // 扫描工具这样的批量客户端要多留几份、同时查几份
            if (o.get("keepAnalyses")) |v| {
                if (v == .integer and v.integer >= 0) self.keep_max = v.integer as usize;
            }
            if (o.get("parallelAnalyses")) |v| {
                if (v == .integer and v.integer >= 1) self.parallel_max = v.integer as u32;
            }
        }
        const legend = queries.semantic_legend();
        return .{
            .semantic_tokens_provider = .{ .semantic_tokens_options = .{ .legend, .full = .{ .boolean = true } } },
            .signature_help_provider = .{ .trigger_characters = &.{ "(", "," }, .retrigger_characters = &.{","} },
            .code_action_provider = .{ .code_action_options = .{ .code_action_kinds = &.{
                "quickfix", "refactor.extract", "refactor.rewrite", "source.organizeImports"
            } } },
            .rename_provider = .{ .rename_options = .{ .prepare_provider = true } },
            .inlay_hint_provider = .{ .boolean = true },
            .hover_provider = .{ .boolean = true },
            .definition_provider = .{ .boolean = true },
            .references_provider = .{ .boolean = true },
            .document_symbol_provider = .{ .boolean = true },
            .document_formatting_provider = .{ .boolean = true },
            .document_range_formatting_provider = .{ .boolean = true },
            .completion_provider = .{ .trigger_characters = &.{ ".", "@", "#", "\"", "/" } },
            // 2026-12-14 对照成熟的语言插件补的（structure.bsl、queries.bsl）
            .folding_range_provider = .{ .boolean = true },
            .selection_range_provider = .{ .boolean = true },
            .document_highlight_provider = .{ .boolean = true },
            .workspace_symbol_provider = .{ .boolean = true },
            .type_definition_provider = .{ .boolean = true },
            .implementation_provider = .{ .boolean = true },
            .document_link_provider = .{},
            .call_hierarchy_provider = .{ .boolean = true },
            .inline_value_provider = .{ .boolean = true }, // 调试时行尾显示局部变量的值（queries.inline_values）
            // 编辑器里给 .bsl 文件、文件夹改名或者拖到别处：先来问别的文件里的 import 要怎么跟着改（relocate.bsl）
            .workspace = .{ .file_operations = .{ .will_rename = .{ .filters = &.{
                .{ .scheme = "file", .pattern = .{ .glob = "**/*.bsl", .matches = "file" } },
                .{ .scheme = "file", .pattern = .{ .glob = "**/*", .matches = "folder" } }
            } } } },
        };
    }

    pub fn notification(self: *Server, srv: *lsp.Server, msg: *const jsonrpc.Message) void {
        const m = msg.method;
        if (m == "initialized") {
            if (self.watch) srv.call_detached("client/registerCapability", watch_registration) catch {};
        } else if (m == "textDocument/didOpen") {
            const id = msg.params(UriOnly) catch return;
            if (!self.reuse_on_open(srv, msg.a, id.text_document.uri))
                self.open_fresh(srv, msg.a, id.text_document.uri);
            self.want_remarks(srv, msg.a, id.text_document.uri);
        } else if (m == "textDocument/didChange") {
            const id = msg.params(UriOnly) catch return;
            self.changed(srv, msg.a, id.text_document.uri);
        } else if (m == "textDocument/didSave") { // 别的文件可能跟着变了（没打开的从磁盘读）；备注按存下的重收
            const id = msg.params(UriOnly) catch return;
            if (self.watch and self.debounce_ms != 0) { // 别的文件变没变有监听说：手上的照用，停手以后在后台整个查一遍兜底
                self.enqueue(&self.unverified, id.text_document.uri, false);
            } else {
                self.invalidate();
                self.changed(srv, msg.a, id.text_document.uri);
            }
            self.want_remarks(srv, msg.a, id.text_document.uri);
        } else if (m == "workspace/didChangeWatchedFiles") {
            const p = msg.params(lsp.protocol.DidChangeWatchedFilesParams) catch return;
            self.disk_changed(srv, msg.a, p.changes);
        } else if (m == "textDocument/didClose") {
            const id = msg.params(UriOnly) catch return;
            self.cancel_running(id.text_document.uri);
            const path = lsp.uri_to_path(msg.a, id.text_document.uri);
            var g = self.session_lock.lock(self.fs);
            self.session.set_file(path, null);
            g.deinit();
            self.replace(path, null); // 拿掉不分配
            self.diags.closed(srv, msg.a, path);
        }
    }

    pub fn request(self: *Server, srv: *lsp.Server, req: *jsonrpc.Request) void {
        const m = req.method();
        const a = req.arena.allocator();
        const enc = srv.docs.encoding;
        // 后台都查完了、诊断都推出去了没有：检查的脚本问到是为止（没有毛病的文件不推空的，光等通知等不到头）
        if (m == "basalt/settled") { req.reply(self.settled()) catch {}; return; }
        if (m == "basalt/openDocuments") { // 编译器重编了，夹在中间的 basalt 要换上新的：没存盘的也在这里（driver/daemon/relay.bsl）
            var all = RawList(lsp.protocol.TextDocumentItem){};
            defer all.deinit(a);
            for u in srv.docs.uris(a) {
                const d = srv.docs.get(a, u) ?? continue;
                all.push(a, .{
                    .uri = d.uri,
                    .language_id = d.language_id,
                    .version = d.version,
                    .text = d.text.bytes
                });
            }
            req.reply(all.items) catch {};
            return;
        }
        if (m == "textDocument/completion") { // 按文档现在的文字，当场再查
            const p = req.params_or_fail(lsp.protocol.CompletionParams) ?? return;
            const path = lsp.uri_to_path(a, p.text_document.uri);
            const doc = (srv.docs.get(a, p.text_document.uri));
            if (doc == null) {
                req.reply(json.Raw{ .text = "null" }) catch {};
                return;
            }
            const at = doc.text.offset_of(p.position, enc) as u32;
            const by = if (p.context) |x| x.trigger_character ?? "" else "";
            if (completion.files(a, doc.text, path, at, enc)) |list| { // #embed_file("图/…：只看文件夹
                req.reply(list) catch {};
                return;
            }
            // 引号、斜杠是给字符串里的名字和路径开的：别处（除号、平常的字符串）打它不弹
            if (by == "/" or by == "\"" and !completion.in_member_text(a, doc.text.bytes, at)) {
                req.reply(json.Raw{ .text = "null" }) catch {};
                return;
            }
            if (completion.symbols(a, doc.text, at, enc)) |list| { // \otimes → ⊗：只看文字，不用分析
                req.reply(list) catch {};
                return;
            }
            self.revive(srv, a, p.text_document.uri, path);
            // 在现成的分析上换上现在的文字、只重查光标所在的函数：刚打的字不用等后台（防抖 150 ms 再加重查，打一个字母等一次）。
            // 一份能用的都没有（刚打开、别的文件变过）时才等；等来的也用不了就整个查一遍
            var e = self.current(path);
            if (e == null and self.glance_max > 0) {
                self.wait_fresh(srv, a, p.text_document.uri, path, false);
                e = self.current(path);
            }
            if (e) |x| x.an.lock.write_raw();
            var g = self.session_lock.lock(self.fs);
            const out = completion.completion(
                &self.session,
                a,
                path,
                doc.text.bytes,
                at,
                if (e) |x| x.an else null,
                .{ .enc, .snippets = self.snippets }
            );
            g.deinit();
            if (e) |x| {
                x.an.lock.unlock_write();
                self.release_only(x);
            }
            req.reply(out) catch {};
            return;
        }
        if (m == "textDocument/formatting") {
            const p = req.params_or_fail(lsp.protocol.DocumentFormattingParams) ?? return;
            format_document(srv, req, p.text_document.uri, null);
            return;
        }
        if (m == "textDocument/rangeFormatting") { // 只排选中的那几行
            const p = req.params_or_fail(lsp.protocol.DocumentRangeFormattingParams) ?? return;
            // 选到下一行开头的：那一行不算
            const last = if (p.range.end.character == 0) #max(p.range.end.line -| 1, p.range.start.line)
                else p.range.end.line;
            format_document(srv, req, p.text_document.uri, .{ p.range.start.line as usize, last as usize });
            return;
        }
        if (m == "workspace/willRenameFiles") { // 文件要改名、要挪到别的文件夹了：别处 import 它的地方、它自己的 import 跟着改
            const p = req.params_or_fail(lsp.protocol.RenameFilesParams) ?? return;
            for f in p.files {
                const moving = lsp.uri_to_path(a, f.old_uri);
                const to = lsp.uri_to_path(a, f.new_uri);
                const folder = io.is_dir(io.blocking(), moving);
                if (!folder and (!moving.ends_with(".bsl") or !to.ends_with(".bsl"))) continue;
                const from = if (folder) queries.source_in(a, moving) ?? continue else moving; // 整个文件夹：拿里面一个文件找包
                self.revive(srv, a, lsp.path_to_uri(a, from) catch continue, from);
                self.wait_all_whole(srv, a); // 要改名的文件多半没开着：等开着的文档都有整个包的分析，再找包含它的那份
                const e = self.reading(self.acquire(from) ?? self.acquire_including(a, from)) ?? continue;
                defer self.release(e);
                const unit = e.an.unit_of(a, from) ?? continue;
                if (folder) {
                    const found = queries.relocate_folder_edits(e.an, a, moving, to);
                    if (found.why.len != 0) req.fail(lsp.protocol.LspErrorCodes.request_failed, found.why) catch {}
                    else req.reply(queries.workspace_edit(e.an, a, found.edits, enc, found.loose)) catch {};
                    return;
                }
                switch (queries.relocate_edits(e.an, a, unit, to)) {
                    .why => |w| req.fail(lsp.protocol.LspErrorCodes.request_failed, w) catch {},
                    .edits => |edits| req.reply(queries.workspace_edit(e.an, a, edits, enc)) catch {},
                }
                return; // 一次改一个文件（编辑器里一次也只改一个）
            }
            req.reply(json.Raw{ .text = "null" }) catch {};
            return;
        }
        if (m == "workspace/symbol") { // 没有文档：用开着的哪个的分析都行（读进来的是整个包和它 import 的）
            const p = req.params_or_fail(lsp.protocol.WorkspaceSymbolParams) ?? return;
            const e = self.reading(self.any_analysis());
            if (e == null) {
                req.reply(json.Raw{ .text = "[]" }) catch {};
                return;
            }
            req.reply(queries.workspace_symbols(e.an, a, p.query, enc)) catch {};
            self.release(e);
            return;
        }
        if (m == "callHierarchy/incomingCalls" or m == "callHierarchy/outgoingCalls") { // 参数是上一步给的那一项：按它的文件和名字的位置找回来
            const p = req.params_or_fail(CallParams) ?? return;
            const e = self.reading(self.acquire(lsp.uri_to_path(a, p.item.uri)));
            if (e == null) {
                req.reply(json.Raw{ .text = "[]" }) catch {};
                return;
            }
            const unit = e.an.unit_of(a, lsp.uri_to_path(a, p.item.uri));
            if (unit == null) {
                req.reply(json.Raw{ .text = "[]" }) catch {};
                self.release(e);
                return;
            }
            const at = e.an.offset(unit, p.item.selection_range.start, enc);
            if (m == "callHierarchy/incomingCalls") req.reply(queries.incoming_calls(e.an, a, unit, at, enc)) catch {}
            else req.reply(queries.outgoing_calls(e.an, a, unit, at, enc)) catch {};
            self.release(e);
            return;
        }
        const id = req.params_or_fail(UriOnly) ?? return;
        const path = lsp.uri_to_path(a, id.text_document.uri);
        self.revive(srv, a, id.text_document.uri, path);
        const whole = m == "textDocument/references"
            or m == "textDocument/rename"
            or m == "textDocument/prepareCallHierarchy"; // 要看整个包
        // 参数提示照文档现在的文字找调用，分析旧一版也行（里面有那个函数就够）
        const old_will_do = m == "textDocument/signatureHelp" and self.analyzed(path);
        if (!old_will_do) self.wait_fresh(srv, a, id.text_document.uri, path, whole);
        if (m == "textDocument/hover" and path.ends_with("syntax.md")) { // 悬停里点开了 #StructField 这些：去处是文档
            const p = req.params_or_fail(lsp.protocol.TextDocumentPositionParams) ?? return;
            const any = self.reading(self.any_analysis());
            const h = if (any) |x| queries.hover_in_docs(x.an, a, p.position, enc) else null;
            if (h) |x| req.reply(x) catch {} else req.reply(json.Raw{ .text = "null" }) catch {};
            if (any) |x| self.release(x);
            return;
        }
        const e = self.reading(self.acquire(path) ?? self.acquire_including(a, path));
        if (e == null) {
            req.reply(json.Raw{ .text = "null" }) catch {};
            return;
        }
        defer self.release(e);
        const an = e.an;
        const unit = an.unit_of(a, path);
        if (unit == null) {
            req.reply(json.Raw{ .text = "null" }) catch {};
            return;
        }
        if (m == "textDocument/hover" or m == "textDocument/definition") {
            const p = req.params_or_fail(lsp.protocol.TextDocumentPositionParams) ?? return;
            const at = an.offset(unit, p.position, enc);
            if (m == "textDocument/hover") req.reply(queries.hover(an, a, unit, at, enc)) catch {}
            else req.reply(queries.definition(an, a, unit, at, enc)) catch {};
        } else if (m == "textDocument/references") {
            const p = req.params_or_fail(lsp.protocol.ReferenceParams) ?? return;
            const at = an.offset(unit, p.position, enc);
            const found = queries.references(an, a, unit, at, p.context.include_declaration, enc);
            const decl = queries.decl_at(an, unit, at);
            req.reply(if (decl) |d| self.references_around(req, a, an, d, found, enc) else found) catch {};
        } else if (m == "textDocument/documentSymbol") {
            req.reply(queries.document_symbols(an, a, unit, enc)) catch {};
        } else if (m == "textDocument/foldingRange") {
            req.reply(structure.folding_ranges(an, a, unit)) catch {};
        } else if (m == "textDocument/selectionRange") {
            const p = req.params_or_fail(lsp.protocol.SelectionRangeParams) ?? return;
            const offs = mem.alloc(a, u32, p.positions.len);
            for pos, i in p.positions, [0..) { offs[i] = an.offset(unit, pos, enc); }
            req.reply(structure.selection_ranges(an, a, unit, offs, enc)) catch {};
        } else if (m == "textDocument/documentLink") {
            req.reply(structure.document_links(an, a, unit, enc)) catch {};
        } else if (m == "textDocument/documentHighlight"
                or m == "textDocument/typeDefinition"
                or m == "textDocument/implementation"
                or m == "textDocument/prepareCallHierarchy") {
            const p = req.params_or_fail(lsp.protocol.TextDocumentPositionParams) ?? return;
            const at = an.offset(unit, p.position, enc);
            if (m == "textDocument/documentHighlight") {
                req.reply(queries.highlights(an, a, unit, at, enc)) catch {};
            } else if (m == "textDocument/typeDefinition") {
                req.reply(queries.type_definition(an, a, unit, at, enc)) catch {};
            } else if (m == "textDocument/implementation") {
                req.reply(queries.implementations(an, a, unit, at, enc)) catch {};
            } else {
                req.reply(queries.prepare_calls(an, a, unit, at, enc)) catch {};
            }
        } else if (m == "textDocument/inlineValue") {
            const p = req.params_or_fail(lsp.protocol.InlineValueParams) ?? return;
            req.reply(queries.inline_values(
                an, a, unit, an.offset(unit, p.range.start, enc), an.offset(unit, p.range.end, enc),
                an.offset(unit, p.context.stopped_location.start, enc), enc
            )) catch {};
        } else if (m == "textDocument/semanticTokens/full") {
            req.reply(queries.semantic_tokens(an, a, unit, enc)) catch {};
        } else if (m == "textDocument/inlayHint") {
            const p = req.params_or_fail(lsp.protocol.InlayHintParams) ?? return;
            req.reply(queries.inlay_hints(
                an, a, unit, an.offset(unit, p.range.start, enc), an.offset(unit, p.range.end, enc), enc
            )) catch {};
        } else if (m == "textDocument/codeAction") {
            const p = req.params_or_fail(lsp.protocol.CodeActionParams) ?? return;
            var g = self.session_lock.lock(self.fs); // 会话里留着没读进来的文件的名单（加上 import 用）
            const list = queries.code_actions(
                an, a, unit, an.offset(unit, p.range.start, enc), an.offset(unit, p.range.end, enc), enc,
                &self.session.outlines, self.creates
            );
            g.deinit();
            req.reply(list) catch {};
        } else if (m == "textDocument/signatureHelp") { // 按文档现在的文字找调用（可能比分析新）
            const p = req.params_or_fail(lsp.protocol.TextDocumentPositionParams) ?? return;
            const doc = srv.docs.get(a, id.text_document.uri);
            const text = if (doc) |d| d.text else an.text_of(unit);
            req.reply(queries.signature_help(
                an, a, unit, text.bytes, text.offset_of(p.position, enc) as u32, enc
            )) catch {};
        } else if (m == "textDocument/prepareRename") {
            const p = req.params_or_fail(lsp.protocol.TextDocumentPositionParams) ?? return;
            switch (queries.prepare_rename(an, a, unit, an.offset(unit, p.position, enc), enc)) {
                .why => |w| req.fail(lsp.protocol.LspErrorCodes.request_failed, w) catch {},
                .ok => |o| req.reply(o) catch {},
            }
        } else if (m == "textDocument/rename") {
            const p = req.params_or_fail(lsp.protocol.RenameParams) ?? return;
            const at = an.offset(unit, p.position, enc);
            switch (queries.rename_edits(an, a, unit, at, p.new_name)) {
                .why => |w| req.fail(lsp.protocol.LspErrorCodes.request_failed, w) catch {},
                .edits => |edits| {
                    const all = self.rename_around(req, a, an, unit, at, p.new_name, edits, enc);
                    if (!req.canceled) req.reply(all) catch {};
                },
            }
        } else {
            req.fail(jsonrpc.method_not_found, "method not found") catch {};
        }
    }

    // ------------------------------------------------------------ 后台：改动等安静了再查，优化备注排在后面

    // 文档要重查：防抖时记下、后台的线程等安静了再查；debounce_ms 是 0（或者起不了线程）时当场查
    fn changed(self: *Server, srv: *lsp.Server, a: mem.Allocator, uri: []const u8) void {
        self.cancel_running(uri); // 正在查的旧一版不用查完了（同 rust-analyzer：改了就取消）
        if (self.debounce_ms == 0 or !self.ensure_worker(srv)) {
            self.reanalyze(srv, a, uri, true) catch |e| log.warn($"analyzing {uri} failed: {#error_name(e)}");
            return;
        }
        self.enqueue(&self.dirty, uri, true);
    }

    // 收这个文档的优化备注（打开、存盘时）：由自己的线程收；当场查的模式下当场收
    fn want_remarks(self: *Server, srv: *lsp.Server, a: mem.Allocator, uri: []const u8) void {
        if (!self.remarks) return;
        if (self.debounce_ms == 0 or !self.ensure_worker(srv)) {
            self.collect_remarks(srv, a, uri);
            return;
        }
        if (self.remarker == null) {
            self.remarker = thread.spawn(self.a, .{ .name = "lsp-remarks" }, Server.remark_work, .{self}) catch return; // 起不了：没有备注，别的照常
        }
        self.enqueue(&self.remarks_due, uri, false);
        self.remark_wake.set();
    }

    fn remark_work(self: *Server) void {
        while (true) {
            self.remark_wake.wait();
            while (!#atomic_load(&self.stopping, .acquire)) {
                if (self.take_remark()) |uri| {
                    var arena = mem.Arena.init(self.a);
                    self.collect_remarks(self.srv.!, arena.allocator(), uri);
                    arena.deinit();
                    mem.free(self.a, uri);
                    #atomic_store(&self.remark_busy, 0, .release);
                } else if (self.has_remarks()) {
                    thread.sleep(.from_ms(20)); // 还没停手，或者检查还没做完
                } else {
                    break;
                }
            }
            if (#atomic_load(&self.stopping, .acquire)) return;
        }
    }

    fn has_remarks(self: *Server) bool {
        var g = self.queue_lock.lock(self.fs);
        defer g.deinit();
        return self.remarks_due.items.len != 0;
    }

    // 记进队列（同一个只记一次）；touch：算一次改动（等安静从现在算起）
    fn enqueue(self: *Server, q: *RawList([]u8), uri: []const u8, touch: bool) void {
        var g = self.queue_lock.lock(self.fs);
        var have = false;
        for u in q.items {
            if (u == uri) have = true;
        }
        if (!have) {
            const copy = mem.dupe(self.a, u8, uri);
            q.push(self.a, copy);
        }
        if (touch) {
            #atomic_store(&self.last_change, time.Instant.now().ns, .release);
            #atomic_store(&self.remark_cancel, true, .release); // 正在收的备注是旧文字的
        }
        g.deinit();
        self.wake.set();
    }

    // 第一次要用时才起后台的线程（只在读的循环里调：只有这一个线程碰 worker）；起不了就以后都当场做
    fn ensure_worker(self: *Server, srv: *lsp.Server) bool {
        if (self.worker != null) return true;
        self.srv = srv;
        self.worker = thread.spawn(self.a, .{ .name = "lsp-analyze" }, Server.work, .{self}) catch {
            self.debounce_ms = 0;
            return false;
        };
        return true;
    }

    // 后台的线程：先把改了的查完（等安静了一起查），再把增量改过的整个查一遍
    fn work(self: *Server) void {
        while (true) {
            if (self.idle_ms == 0) self.wake.wait()
            else if (!self.wake.wait_timeout(.from_ms(self.idle_ms / 4 + 1))) self.drop_idle();
            while (true) {
                if (#atomic_load(&self.stopping, .acquire)) return;
                if (self.wait_quiet()) |todo| {
                    var list = todo;
                    for uri in list.items {
                        var arena = mem.Arena.init(self.a);
                        self.reanalyze(self.srv.!, arena.allocator(), uri, false)
                            catch |e| log.warn($"analyzing {uri} failed: {#error_name(e)}");
                        mem.free(self.a, uri);
                        arena.deinit();
                    }
                    list.deinit(self.a);
                    #atomic_store(&self.busy, 0, .release);
                } else if (self.take_unverified()) |uri| { // 停手了：增量改过的整个查一遍
                    var arena = mem.Arena.init(self.a);
                    self.reanalyze(self.srv.!, arena.allocator(), uri, true)
                        catch |e| log.warn($"analyzing {uri} failed: {#error_name(e)}");
                    arena.deinit();
                    mem.free(self.a, uri);
                    #atomic_store(&self.busy, 0, .release);
                } else {
                    break;
                }
            }
        }
    }

    // 有改了的：等到最后一次改动以后 debounce_ms 都没有新的，拿走（busy 设上）；没有、要停了是 null
    fn wait_quiet(self: *Server) ?RawList([]u8) {
        while (true) {
            var g = self.queue_lock.lock(self.fs);
            if (self.dirty.items.len == 0) { g.deinit(); return null; };
            g.deinit();
            const quiet = self.debounce_ms * 1000000;
            const since = time.Instant.now().ns -| #atomic_load(&self.last_change, .acquire);
            if (since >= quiet) break;
            thread.sleep(time.Duration.from_ns(quiet - since));
            if (#atomic_load(&self.stopping, .acquire)) return null;
        }
        var g = self.queue_lock.lock(self.fs);
        defer g.deinit();
        #atomic_store(&self.busy, 1, .release);
        return mem.replace(&self.dirty, .{});
    }

    fn settled(self: *Server) bool {
        var g = self.queue_lock.lock(self.fs);
        defer g.deinit();
        return self.dirty.items.len == 0
            and self.opening.items.len == 0
            and self.unverified.items.len == 0
            and #atomic_load(&self.busy, .acquire) == 0;
    }

    const Due = union(enum) { none, later, uri: []u8 };

    // 增量改过、还没整个查过的：没有、或者又有改动等着先查（none）；还没停够 verify_ms（later）；轮到的那个（busy 设上）
    fn due(self: *Server) Due {
        var g = self.queue_lock.lock(self.fs);
        defer g.deinit();
        if (self.unverified.items.len == 0 or self.dirty.items.len != 0) return .none;
        const since = time.Instant.now().ns -| #atomic_load(&self.last_change, .acquire);
        if (since < self.verify_ms * 1000000) return .later;
        #atomic_store(&self.busy, 1, .release);
        return .{ .uri = self.unverified.remove(0) };
    }

    // 等到停手、拿走一个要整个查一遍的
    fn take_unverified(self: *Server) ?[]u8 {
        while (!#atomic_load(&self.stopping, .acquire)) {
            switch (self.due()) {
                .none => return null,
                .later => thread.sleep(time.Duration.from_ms(20)),
                .uri => |u| return u,
            }
        }
        return null;
    }

    // 停手了、检查都做完了：拿走排在最前的一个要收备注的（remark_busy 设上）
    fn take_remark(self: *Server) ?[]u8 {
        var g = self.queue_lock.lock(self.fs);
        defer g.deinit();
        if (self.remarks_due.items.len == 0) return null;
        if (self.dirty.items.len != 0
                or self.unverified.items.len != 0
                or self.opening.items.len != 0
                or #atomic_load(&self.busy, .acquire) != 0)
            return null;
        const since = time.Instant.now().ns -| #atomic_load(&self.last_change, .acquire);
        if (since < self.remarks_ms * 1000000) return null;
        #atomic_store(&self.remark_cancel, false, .release);
        #atomic_store(&self.remark_busy, 1, .release);
        return self.remarks_due.remove(0);
    }

    // 等记下的改动、备注都做完（测试、关之前用）
    pub fn settle(self: *Server) void {
        while (true) {
            var g = self.queue_lock.lock(self.fs);
            if (self.dirty.items.len == 0
                    and self.unverified.items.len == 0
                    and self.remarks_due.items.len == 0
                    and #atomic_load(&self.busy, .acquire) == 0
                    and #atomic_load(&self.remark_busy, .acquire) == 0) {
                g.deinit();
                return;
            };
            g.deinit();
            thread.sleep(time.Duration.from_ms(2));
        }
    }

    // ------------------------------------------------------------ 分析

    // 磁盘上变了几个文件：哪些开着的文档受影响就重查哪些，别的照用。开着的文件看编辑器里的文字，磁盘上怎么变都不管
    //（自己存盘也会报上来）；改了内容的看装着它的分析里的字是不是真不一样；多了少了的看是不是在哪个包的文件夹里
    //（编出来的 basalt-out、. 开头的不算）；package.jsonc 变了都重查
    fn disk_changed(self: *Server, srv: *lsp.Server, a: mem.Allocator, changes: []const lsp.protocol.FileEvent) void {
        const uris = srv.docs.uris(a);
        const open = mem.alloc(a, []const u8, uris.len);
        for *p, u in open, uris { p.* = io.path.absolute(a, lsp.uri_to_path(a, u)) catch u; }
        @allow(.deinit) // 在请求的区里
        var paths: RawList([]const u8) = .{};
        var hit: Set(*Entry) = .{}; // 受影响的
        defer hit.deinit(a);
        for x in changes {
            const path = lsp.uri_to_path(a, x.uri);
            if (!path.ends_with(".bsl")) {
                self.invalidate();
                return self.recheck_open(srv, a, null);
            }
            if (open.contains(io.path.absolute(a, path) catch path)) continue;
            const now = if (x.type_ == .deleted) null else (io.read_file(self.fs, a, path) catch null);
            var g = self.table_lock.lock(self.fs);
            defer g.deinit();
            var used = false;
            var it = self.analyses.iter();
            while (it.next()) |e| {
                if (!affects(e.value.an, a, path, x.type_, now)) continue;
                hit.put(a, e.value);
                used = true;
            }
            for an in self.kept.items { used = used or affects(an, a, path, x.type_, now); }
            if (used) paths.push(a, path);
        }
        if (paths.items.len == 0) return;
        var sg = self.session_lock.lock(self.fs);
        const before = self.session.generation;
        for p in paths.items { self.session.disk_changed(p); }
        const after = self.session.generation;
        sg.deinit();
        var g = self.table_lock.lock(self.fs); // 没受影响的跟到这一代：照用
        var it = self.analyses.iter();
        while (it.next()) |e| {
            if (!hit.contains(e.value) and e.value.an.generation == before) e.value.an.generation = after;
        }
        g.deinit();
        self.recheck_open(srv, a, &hit);
    }

    // 开着的文档重查：hit 是哪些分析受影响（null 是全部）。闲着放掉的不拉起来：有人看它时再查
    fn recheck_open(self: *Server, srv: *lsp.Server, a: mem.Allocator, hit: ?*const Set(*Entry)) void {
        for u in srv.docs.uris(a) {
            const path = lsp.uri_to_path(a, u);
            if (self.is_idle(path)) continue;
            if (hit) |h| {
                var g = self.table_lock.lock(self.fs);
                const e = self.analyses.get(path);
                const skip = e != null and !h.contains(e);
                g.deinit();
                if (skip) continue;
            }
            self.changed(srv, a, u);
        }
    }

    // 磁盘上 path 变成 now（没了的、读不了的是 null）会不会改了 an 的结果
    fn affects(
        an: *analysis.Analysis, a: mem.Allocator, path: []const u8, how: lsp.protocol.FileChangeType, now: ?[]const u8
    ) bool {
        if (an.unit_of(a, path)) |u| return now == null or an.text_of(u).bytes != now;
        if (how == .changed) return false;
        const key = io.path.absolute(a, path) catch return true;
        for pk in an.prog.packages.items {
            if (!io.path.inside(key, pk.dir) or key.len <= pk.dir.len) continue;
            var parts = key[pk.dir.len + 1 ..].split("/");
            var made = false;
            while (parts.next()) |p| made = made or p.starts_with(".") or p == "basalt-out" or p == "node_modules";
            if (!made) return true;
        }
        return false;
    }

    fn invalidate(self: *Server) void {
        var g = self.session_lock.lock(self.fs);
        self.session.invalidate();
        g.deinit();
        var tg = self.table_lock.lock(self.fs); // 留着的都是旧的一代：不会再用上
        for an in self.kept.items { an.release(); }
        self.kept.clear();
        tg.deinit();
    }

    // ------------------------------------------------------------ 打开时的分析

    // 打开的文档没有能共用的分析：parallel_max 是 1 当场查；否则交给一个线程（读的循环接着收消息）
    fn open_fresh(self: *Server, srv: *lsp.Server, a: mem.Allocator, uri: []const u8) void {
        if ((self.parallel_max <= 1 and self.glance_max == 0) or #atomic_load(&self.stopping, .acquire)) {
            self.reanalyze(srv, a, uri, true) catch |e| log.warn($"analyzing {uri} failed: {#error_name(e)}");
            return;
        }
        var g = self.queue_lock.lock(self.fs);
        self.opening.push(self.a, mem.dupe(self.a, u8, uri));
        g.deinit();
        _ = #atomic_rmw(&self.openers, .add, 1, .acq_rel);
        var t = thread.spawn(self.a, .{ .name = "lsp-open" }, Server.open_work, .{
            self, srv, mem.dupe(self.a, u8, uri)
        }) catch {
            _ = #atomic_rmw(&self.openers, .sub, 1, .acq_rel);
            self.done_opening(uri);
            self.reanalyze(srv, a, uri, true) catch |e| log.warn($"analyzing {uri} failed: {#error_name(e)}");
            return;
        };
        t.detach();
    }

    // 查一个打开的文档：同时查的满了先等；等的时候有一份查完了就先试试能不能共用（同一个世界不查两遍）
    fn open_work(self: *Server, srv: *lsp.Server, uri: []u8) void {
        defer _ = #atomic_rmw(&self.openers, .sub, 1, .acq_rel);
        defer mem.free(self.a, uri);
        defer self.done_opening(uri);
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const a = arena.allocator();
        var first = self.start_glance(srv, uri);
        defer self.end_glance(&first);
        var seen = #atomic_load(&self.analyzing, .acquire);
        while (true) {
            if (#atomic_load(&self.stopping, .acquire) or !srv.docs.contains(uri)) return; // 要停了、查之前关掉了
            const now = #atomic_load(&self.analyzing, .acquire);
            if (now < seen and self.reuse_on_open(srv, a, uri)) return; // 有一份查完了：装着它就用
            seen = now;
            if (now < self.parallel_max and #atomic_cmpxchg(&self.analyzing, now, now + 1, .acq_rel, .acquire) == null)
                break;
            thread.sleep(time.Duration.from_ms(5));
        }
        defer _ = #atomic_rmw(&self.analyzing, .sub, 1, .acq_rel);
        self.reanalyze(srv, a, uri, true) catch |e| log.warn($"analyzing {uri} failed: {#error_name(e)}");
        if (!srv.docs.contains(uri)) self.replace(lsp.uri_to_path(a, uri), null); // 查的时候关掉了：不留在表里
    }

    // 先只查一个文件的那份：整个包的查完了（end_glance）就不用它了
    const Glance = struct { worker: thread.Thread(void), stop: *bool };

    // uri 的文字已经交给会话了。起不了线程、不先查的给 null
    fn start_glance(self: *Server, srv: *lsp.Server, uri: []const u8) ?Glance {
        if (self.glance_max == 0) return null;
        const stop = mem.create(self.a, bool);
        stop.* = false;
        const worker = thread.spawn(self.a, .{ .name = "lsp-glance" }, Server.glance, .{
            self, srv, uri, stop as *const bool
        }) catch {
            mem.destroy(self.a, stop);
            return null;
        };
        return .{ .worker, .stop };
    }

    fn end_glance(self: *Server, g: *?Glance) void {
        if (g.*) |*x| {
            #atomic_store(x.stop, true, .release);
            x.worker.join();
            mem.destroy(self.a, x.stop);
        }
        g.* = null;
    }

    fn glance(self: *Server, srv: *lsp.Server, uri: []const u8, stop: *const bool) void {
        while (true) {
            if (#atomic_load(stop, .acquire) or #atomic_load(&self.stopping, .acquire)) return;
            const n = #atomic_load(&self.glancing, .acquire);
            if (n < self.glance_max and #atomic_cmpxchg(&self.glancing, n, n + 1, .acq_rel, .acquire) == null) break;
            thread.sleep(time.Duration.from_ms(5));
        }
        defer _ = #atomic_rmw(&self.glancing, .sub, 1, .acq_rel);
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const a = arena.allocator();
        const path = lsp.uri_to_path(a, uri);
        var started = self.begin_latest(srv, a, uri, path) ?? return;
        defer started.job.deinit();
        const job = &started.job;
        job.entry_only = true;
        job.cancel = stop;
        const an = job.run();
        if (an.cancelled or !an.loaded or !srv.docs.contains(uri)) an.release()
        else self.install(path, an, started.version);
    }

    // 一趟分析和它查的是文档的第几版
    const Started = struct { job: analysis.Job, version: i32 };

    // 取文档现在的文字交给会话、照它开始一趟分析，三步在会话的同一把锁里。原来文字是进 reanalyze 时取的、交给会话和开始分开两次拿锁：
    // 打开时在别的线程查的那一趟手里是旧一版的文字，它“交给会话”的那一下夹在这边“交新的”和“开始”之间的话，这一趟查的就是旧文字、
    // 却按新版本号装上（之后的请求以为分析是新的，一直答旧的）。2026-12-24：转接层重启后回放 didOpen + didChange，文档大纲少了后来
    // 加的函数——GitHub 的 linux-x64 上偶发，WSL 里连跑 20 遍出了 3 遍。文档关了是 null
    fn begin_latest(self: *Server, srv: *lsp.Server, a: mem.Allocator, uri: []const u8, path: []const u8) ?Started {
        var g = self.session_lock.lock(self.fs);
        defer g.deinit();
        const doc = srv.docs.get(a, uri) ?? return null;
        self.session.set_file(path, doc.text.bytes);
        return .{ .job = self.session.begin(path), .version = doc.version };
    }

    // 记下一份正在查的分析，给它一个取消标记
    fn start_running(self: *Server, uri: []const u8) *bool {
        const flag = mem.create(self.a, bool);
        flag.* = false;
        var g = self.queue_lock.lock(self.fs);
        defer g.deinit();
        self.running.push(self.a, .{ .uri = mem.dupe(self.a, u8, uri), .flag });
        return flag;
    }

    fn stop_running(self: *Server, flag: *bool) void {
        var g = self.queue_lock.lock(self.fs);
        defer g.deinit();
        for r, i in self.running.items, [0..) {
            if (r.flag == flag) {
                const x = self.running.swap_remove(i);
                mem.free(self.a, x.uri);
                mem.destroy(self.a, x.flag);
                return;
            }
        }
    }

    // 这个文档正在查的分析都取消（查它的线程看到标记就停、结果丢掉）
    fn cancel_running(self: *Server, uri: []const u8) void {
        var g = self.queue_lock.lock(self.fs);
        defer g.deinit();
        for r in self.running.items {
            if (r.uri == uri) #atomic_store(r.flag, true, .release);
        }
    }

    fn is_opening(self: *Server, uri: []const u8) bool {
        var g = self.queue_lock.lock(self.fs);
        defer g.deinit();
        for u in self.opening.items {
            if (u == uri) return true;
        }
        return false;
    }

    fn done_opening(self: *Server, uri: []const u8) void {
        var g = self.queue_lock.lock(self.fs);
        defer g.deinit();
        for u, i in self.opening.items, [0..) {
            if (u == uri) {
                mem.free(self.a, self.opening.remove(i));
                return;
            }
        }
    }

    // 打开一个文件：文字和会话里的一样（没改过）、已经有一份同一代的分析装着它（同一个包里先打开的文件查出来的），
    // 就共用那份、不再从头查整个程序（打开、切换文件快；LSP 扫描时每个文件不用各查一遍）。用不了的给 false，照常 reanalyze
    fn reuse_on_open(self: *Server, srv: *lsp.Server, a: mem.Allocator, uri: []const u8) bool {
        const path = lsp.uri_to_path(a, uri);
        const doc = (srv.docs.get(a, uri)) ?? return false;
        var sg = self.session_lock.lock(self.fs);
        self.session.set_file(path, doc.text.bytes); // 一样的文字不加代数
        const gen = self.session.generation;
        sg.deinit();
        const an = self.shared_for(a, path, gen) ?? return false;
        const diags = analysis.diagnostics(an, a, srv.docs.encoding) catch {
            an.release();
            return false;
        };
        self.install(path, an, doc.version);
        self.diags.analyzed(srv, a, diags) catch {};
        return true;
    }

    // 同一代里已经装着 path 的分析（开着的别的文件的、留着的）：借一份；没有给 null
    fn shared_for(self: *Server, a: mem.Allocator, path: []const u8, gen: u64) ?*analysis.Analysis {
        var g = self.table_lock.lock(self.fs);
        defer g.deinit();
        var it = self.analyses.iter();
        while (it.next()) |e| {
            if (e.value.an.generation != gen or e.value.an.cancelled or !e.value.an.covers(a, path)) continue;
            e.value.an.retain();
            return e.value.an;
        }
        for an in self.kept.items {
            if (an.generation != gen or !an.covers(a, path)) continue;
            an.retain();
            return an;
        }
        return null;
    }

    // 新查出来的一份也给同一个包里开着的别的文件用，换掉它们各自的旧的：不然每个文件留一份整个包的分析（几百 MB 一份）
    fn share(self: *Server, a: mem.Allocator, path: []const u8, an: *analysis.Analysis) void {
        const Other = struct { path: []const u8, version: i32 };
        var others = List(Other).init(a);
        defer others.deinit();
        var g = self.table_lock.lock(self.fs);
        var it = self.analyses.iter();
        while (it.next()) |e| {
            if (e.value.an == an or e.key == path or !an.covers(a, e.key)) continue;
            an.retain();
            others.push(.{ .path = mem.dupe(a, u8, e.key), .version = e.value.version });
        }
        g.deinit();
        for x in others.items { self.install(x.path, an, x.version); }
    }

    // 放掉闲着的分析；留着的那份（关掉的文件的）没人开着用了也放
    fn drop_idle(self: *Server) void {
        const now = time.Instant.now().ns;
        var g = self.table_lock.lock(self.fs);
        var gone: RawList(*Entry) = .{};
        defer gone.deinit(self.a);
        var it = self.analyses.iter();
        while (it.next()) |e| {
            if (now -| #atomic_load(&e.value.used, .relaxed) >= self.idle_ms * 1_000_000) gone.push(self.a, e.value);
        }
        for e in gone.items {
            self.idle.put(self.a, mem.dupe(self.a, u8, e.path));
            self.analyses.remove(e.path);
            if (#atomic_rmw(&e.refs, .sub, 1, .acq_rel) == 1) self.free_entry(e);
        }
        if (gone.items.len != 0 and self.analyses.len() == 0) {
            for an in self.kept.items { an.release(); }
            self.kept.clear();
        }
        g.deinit();
    }

    fn is_idle(self: *Server, path: []const u8) bool {
        var g = self.table_lock.lock(self.fs);
        defer g.deinit();
        return self.idle.contains(path);
    }

    // path 是闲着放掉的：当场重查（一个包一两秒；同一个包别的文件跟着共用）
    fn revive(self: *Server, srv: *lsp.Server, a: mem.Allocator, uri: []const u8, path: []const u8) void {
        var g = self.table_lock.lock(self.fs);
        const key = self.idle.take(path);
        g.deinit();
        if (key) |k| mem.free(self.a, k) else return;
        if (self.glance_max > 0) { // 问的人接着 wait_fresh
            if (!self.reuse_on_open(srv, a, uri)) self.open_fresh(srv, a, uri);
            return;
        }
        self.reanalyze(srv, a, uri, false) catch |e| log.warn($"analyzing {uri} failed: {#error_name(e)}");
    }

    // path 的分析，别的文件从它查完以后都没变过才给（在它上面增量改才对；path 自己的文字可以比它新）；
    // 引用加一（用完 release_only），没拿锁
    fn current(self: *Server, path: []const u8) ?*Entry {
        var g = self.table_lock.lock(self.fs);
        const e = self.analyses.get(path) ?? { g.deinit(); return null; };
        const since = e.an.generation;
        const usable = !e.an.cancelled;
        _ = #atomic_rmw(&e.refs, .add, 1, .acq_rel);
        g.deinit();
        if (usable and self.others_same(path, since)) return e;
        self.release_only(e);
        return null;
    }

    fn others_same(self: *Server, path: []const u8, since: u64) bool {
        var g = self.session_lock.lock(self.fs);
        defer g.deinit();
        return self.session.others_same(path, since);
    }

    // 文档改了：能在现有的分析上只重查变了的函数时就地改、发诊断，给 true；停手以后再在后台整个查一遍（unverified）
    fn edit_in_place(
        self: *Server, srv: *lsp.Server, a: mem.Allocator, uri: []const u8, path: []const u8, text: []const u8,
        version: i32
    ) bool {
        if (self.debounce_ms == 0) return false; // 没有后台的线程兜底
        const e = self.current(path) ?? return false;
        defer self.release_only(e);
        const flag = self.start_running(uri);
        const done = e.an.edit(path, text, flag);
        self.stop_running(flag);
        if (!done) return false;
        if (e.an.cancelled) return true; // 查的时候又改了（关了）：这份不能用了，新的一版排着队，那时整个重查
        var sg = self.session_lock.lock(self.fs);
        const same = self.session.others_same(path, e.an.generation); // 查的这一会儿别的文件又变了：这份不算新的
        self.session.set_file(path, text);
        const gen = self.session.generation;
        sg.deinit();
        var g = self.table_lock.lock(self.fs);
        if (same) e.an.generation = gen;
        e.version = version;
        g.deinit();
        if (!e.an.entry_only) { // 只查了一个文件的诊断不全：等整个查完再发
            e.an.lock.read_raw();
            const diags = analysis.diagnostics(e.an, a, srv.docs.encoding) catch null;
            e.an.lock.unlock_read();
            if (diags) |d| self.diags.analyzed(srv, a, d) catch {};
        }
        self.enqueue(&self.unverified, uri, false);
        _ = #atomic_rmw(&self.in_place, .add, 1, .relaxed);
        return true;
    }

    // 文档的最新文字交给会话、重新查、换上新的分析、发诊断；whole：不走增量，整个查
    fn reanalyze(self: *Server, srv: *lsp.Server, a: mem.Allocator, uri: []const u8, whole: bool) !void {
        const path = lsp.uri_to_path(a, uri);
        const doc = (srv.docs.get(a, uri)) ?? return;
        if (!whole and self.edit_in_place(srv, a, uri, path, doc.text.bytes, doc.version)) return;
        var g = self.session_lock.lock(self.fs);
        const now = srv.docs.get(a, uri) ?? { // 拿着锁再取一次：交给会话的总是现在的文字（见 begin_latest）
            g.deinit();
            return;
        };
        self.session.set_file(path, now.text.bytes);
        const gen = self.session.generation;
        g.deinit();
        if (!whole) if (self.shared_for(a, path, gen)) |an| { // 同一个包的别的文件刚查过（磁盘上变了，开着的一个个重查）：那份里有它
            const diags = analysis.diagnostics(an, a, srv.docs.encoding) catch |err| {
                an.release();
                return err;
            };
            self.install(path, an, now.version);
            return self.diags.analyzed(srv, a, diags);
        };
        var first: ?Glance = if (whole) null else self.start_glance(srv, uri); // 要从头查（加了 import、改了声明）：先出这一个文件的
        defer self.end_glance(&first);
        var started = self.begin_latest(srv, a, uri, path) ?? return; // 查的时候不占着会话：别的文档的分析、补全照样做
        defer started.job.deinit();
        const job = &started.job;
        const flag = self.start_running(uri);
        job.cancel = flag;
        const an = job.run();
        self.stop_running(flag);
        if (an.cancelled) { // 查的时候文档又改了（关了）：结果不全，新的一版排着队
            an.release();
            return;
        }

        const diags = analysis.diagnostics(an, a, srv.docs.encoding) catch |err| {
            an.release();
            return err;
        };
        g = self.session_lock.lock(self.fs);
        const newest = self.session.generation == an.generation;
        g.deinit();
        an.retain(); // install 可能不要它（有更新的一版先装上了）
        defer an.release();
        self.install(path, an, started.version);
        if (newest) self.share(a, path, an);
        try self.diags.analyzed(srv, a, diags);
    }

    // 收一个文档的优化备注（磁盘上的，按 release 档编一遍：慢），换掉它上次的
    fn collect_remarks(self: *Server, srv: *lsp.Server, a: mem.Allocator, uri: []const u8) void {
        const path = lsp.uri_to_path(a, uri);
        const what = self.remark_target(a, path) ?? return;
        const found = analysis.remark_diagnostics(a, what.path, what.tests, srv.docs.encoding, &self.remark_cancel);
        if (#atomic_load(&self.remark_cancel, .acquire)) return; // 又改了：上次的先留着，存盘时再收
        if (!srv.docs.contains(uri)) return; // 收的时候关掉了
        self.diags.remarked(srv, a, path, found)
            catch |e| log.warn($"publishing remarks for {uri} failed: {#error_name(e)}");
    }

    // 收 path 的备注编什么：它的程序，没有程序的（库）编它的测试；太大的不收，是 null
    fn remark_target(self: *Server, a: mem.Allocator, path: []const u8) ?struct { path: []const u8, tests: bool } {
        var g = self.table_lock.lock(self.fs);
        defer g.deinit();
        const e = self.analyses.get(path) ?? return .{ .path, .tests = true };
        if (e.an.w.functions.items.len > remark_max_functions) return null;
        const main = analysis.program_of(e.an, a);
        return .{ .path = main ?? path, .tests = main == null };
    }

    // an 放进表里、换掉 path 原来的（an 交给表：失败时这里放掉）；version 是查的那一版文档
    fn install(self: *Server, path: []const u8, an: *analysis.Analysis, version: i32) void {
        // 查旧的和换上在同一把锁里：原来中间放开过，先只查一个文件的那份和整个包的同时进来、都看到表里还没有，
        // 晚一步的那份（只查了一个文件的）把整个包的换掉，之后找引用少了别的文件里的（2026-12-23 全测在机器忙时碰到一次）
        var g = self.table_lock.lock(self.fs);
        defer g.deinit();
        if (self.analyses.get(path)) |old| {
            // 别的线程查的新一版先装上了（打开时在别的线程查、中途改了）、整个包的已经查完了：这份作废
            if (old.version > version
                    or (an.entry_only
                        and !old.an.entry_only
                        and old.version == version
                        and old.an.generation == an.generation)) {
                an.release();
                return;
            }
        }
        if (self.keep_max > 0 and !an.entry_only) { // 留着：文件关了同一代里还能用
            var have = false;
            for k in self.kept.items { have = have or k == an; }
            if (!have) {
                an.retain();
                self.kept.push(self.a, an);
                while (self.kept.items.len > self.keep_max) self.kept.remove(0).release();
            }
        }
        const e = mem.create(self.a, Entry);
        e.* = .{ .path = mem.dupe(self.a, u8, path), .an, .version, .used = time.Instant.now().ns };
        self.swap_in(path, e);
    }

    // 找引用要看别的包：活着的分析（开着的文档的、留着的）里同一个声明的用处，再加上工作区里用到它的包——没开着的现查一份
    // （2026-12-30：以前只看活着的，在 ui.dom 里问，ui.kit 没打开就一处都没有）。按位置去重
    fn references_around(
        self: *Server, req: *const jsonrpc.Request, @arena a: mem.Allocator, an: *analysis.Analysis, decl: Span,
        found: []lsp.protocol.Location, enc: lsp.Encoding
    ) []lsp.protocol.Location {
        var out = List(lsp.protocol.Location).init(a);
        var seen: Set([]const u8) = .{};
        const add: Fn([]const lsp.protocol.Location) void = |list| => {
            for l in list {
                const s = l.range.start;
                if (seen.put(a, fmt.alloc_print(a, $"{l.uri}#{s.line}:{s.character}"))) out.push(l);
            }
        };
        add(found);
        const who = Target.of(a, an, decl);
        for x in self.other_analyses(a, an) {
            x.lock.read_raw();
            add(queries.references_elsewhere(an, x, a, decl, enc));
            x.lock.unlock_read();
            x.release();
        }
        an.lock.unlock_read(); // 往后只看抄的那份：别的包要查几秒，这会儿打字要在它上面改
        defer an.lock.read_raw();
        var deps = Dependents.of(self.fs, a, &who, max_dependents, &self.around.book);
        defer deps.deinit();
        self.around.each(&deps, || => req.canceled, |path| => self.borrow(path), |x| => self.give_back(x), |d| => {
            const uses = d.uses(a, &who);
            const there = mem.alloc(a, lsp.protocol.Location, uses.len);
            for *l, u in there, uses { l.* = d.an.location(a, u, enc).!; }
            add(there);
        });
        return out.to_owned_slice();
    }

    // 改名：同上，每个包都要改全，不设上限
    fn rename_around(
        self: *Server, req: *const jsonrpc.Request, @arena a: mem.Allocator, an: *analysis.Analysis, unit: u32, at: u32,
        name: []const u8, edits: []const queries.RenameEdit, enc: lsp.Encoding
    ) lsp.protocol.WorkspaceEdit {
        var all = queries.EditSet.init(a, enc);
        all.add(an, edits);
        const decl = queries.decl_at(an, unit, at) ?? return all.done();
        const who = Target.of(a, an, decl);
        for x in self.other_analyses(a, an) {
            x.lock.read_raw();
            all.add(x, queries.rename_elsewhere(an, x, a, unit, at, name));
            x.lock.unlock_read();
            x.release();
        }
        an.lock.unlock_read();
        defer an.lock.read_raw();
        var deps = Dependents.of(self.fs, a, &who, 1 << 30);
        defer deps.deinit();
        self.around.each(
            &deps, || => req.canceled, |path| => self.borrow(path), |x| => self.give_back(x),
            |d| => all.add(d.an, d.renames(a, &who, name))
        );
        return all.done();
    }

    // 以 path 所在的包为根的一份：活着的里有就用它，没有就现查（照没存盘的文字）；拿着读锁给出去，用完 give_back。
    // 几个线程一起叫
    fn borrow(self: *Server, path: []const u8) *analysis.Analysis {
        var tmp = mem.Arena.init(self.a);
        defer tmp.deinit();
        const an = self.live_covering(tmp.allocator(), path) ?? self.look_into(path);
        an.lock.read_raw();
        return an;
    }

    fn look_into(self: *Server, path: []const u8) *analysis.Analysis {
        var g = self.session_lock.lock(self.fs);
        var job = self.session.begin(path);
        g.deinit();
        defer job.deinit();
        return job.run();
    }

    fn live_covering(self: *Server, a: mem.Allocator, path: []const u8) ?*analysis.Analysis {
        var g = self.table_lock.lock(self.fs);
        defer g.deinit();
        var it = self.analyses.iter();
        while (it.next()) |e| {
            if (!e.value.an.covers(a, path)) continue;
            e.value.an.retain();
            return e.value.an;
        }
        for x in self.kept.items { if (x.covers(a, path)) { x.retain(); return x; } }
        return null;
    }

    fn give_back(_: *Server, an: *analysis.Analysis) void {
        an.lock.unlock_read();
        an.release();
    }

    // 除了 an 以外活着的分析（开着的文档的、留着的），各借一份（用完各自 release）
    fn other_analyses(self: *Server, a: mem.Allocator, an: *const analysis.Analysis) []*analysis.Analysis {
        var others = List(*analysis.Analysis).init(a);
        var g = self.table_lock.lock(self.fs);
        defer g.deinit();
        var it = self.analyses.iter();
        while (it.next()) |e| {
            const x = e.value.an;
            if (x == an or others.items.contains(x)) continue;
            x.retain();
            others.push(x);
        }
        for x in self.kept.items {
            if (x == an or others.items.contains(x)) continue;
            x.retain();
            others.push(x);
        }
        return others.to_owned_slice();
    }

    // 随便哪个开着的文档的分析（按名字找符号用；引用加一，用完 release）
    fn any_analysis(self: *Server) ?*Entry {
        var g = self.table_lock.lock(self.fs);
        defer g.deinit();
        var it = self.analyses.iter();
        const e = (it.next() ?? return null).value;
        _ = #atomic_rmw(&e.refs, .add, 1, .acq_rel);
        return e;
    }

    // 请求先等文档的分析赶上它现在的文字：刚打开、刚改过、后台还在排队或者在查的，等到这一版的分析装上（至多 10 秒；
    // 没有排着的、在做的就不等了：查失败的、没打开的文档）。不等的话刚打开的文档回的是空的，编辑器拿空着色、
    // 文件不改就不再要——用户的 CLion 一启动开着 8 个文件，整个文件都没有语义着色（2026-12-14，请求记录里看到的）
    // whole：要整个包的那份（找引用、改名），只查了一个文件的不算
    fn wait_fresh(
        self: *Server, srv: *lsp.Server, a: mem.Allocator, uri: []const u8, path: []const u8, whole: bool
    ) void {
        const doc = (srv.docs.get(a, uri)) ?? return;
        const start = time.Instant.now();
        while (start.elapsed().ms() < (if (whole or self.is_opening(uri)) 600_000 else 10_000)) { // 打开时在别的线程查的：查完为止（整个 std 要几十秒）
            var table_guard = self.table_lock.lock(self.fs);
            if (self.analyses.get(path)) |e| {
                if (e.version >= doc.version and !(whole and e.an.entry_only)) { table_guard.deinit(); return; };
            }
            table_guard.deinit();
            var queue_guard = self.queue_lock.lock(self.fs);
            var queued = #atomic_load(&self.busy, .acquire) != 0;
            for u in self.dirty.items { queued = queued or u == uri; }
            for u in self.opening.items { queued = queued or u == uri; }
            if (whole) for u in self.unverified.items { queued = queued or u == uri; }
            if (!queued) { queue_guard.deinit(); return; };
            queue_guard.deinit();
            thread.sleep(time.Duration.from_ms(5));
        }
    }

    // 开着的文档（刚打开还在查的也算）都等到整个包的那份分析：不是对着某个文档问的请求用（文件改名）
    fn wait_all_whole(self: *Server, srv: *lsp.Server, a: mem.Allocator) void {
        var uris = List([]const u8).init(a);
        defer uris.deinit();
        var qg = self.queue_lock.lock(self.fs);
        for u in self.opening.items { uris.push(mem.dupe(a, u8, u)); }
        qg.deinit();
        var tg = self.table_lock.lock(self.fs);
        var it = self.analyses.iter();
        while (it.next()) |kv| {
            if (lsp.path_to_uri(a, kv.key)) |u| uris.push(u) else |_| {}
        }
        tg.deinit();
        for u in uris.items { self.wait_fresh(srv, a, u, lsp.uri_to_path(a, u), true); }
    }

    // path 有没有查好的分析（可能比文档旧）
    fn analyzed(self: *Server, path: []const u8) bool {
        var g = self.table_lock.lock(self.fs);
        defer g.deinit();
        return self.analyses.contains(path);
    }

    // 拿最近一次分析来查（引用加一；用完 release）
    fn acquire(self: *Server, path: []const u8) ?*Entry {
        var g = self.table_lock.lock(self.fs);
        defer g.deinit();
        const e = self.analyses.get(path) ?? return null;
        #atomic_store(&e.used, time.Instant.now().ns, .relaxed);
        return self.hold(e);
    }

    // 借一份查：引用加一。查以前 read、查完 release
    fn hold(_: *Server, e: *Entry) *Entry {
        _ = #atomic_rmw(&e.refs, .add, 1, .acq_rel);
        return e;
    }

    // path 没打开（没有自己的分析）时借一个把它当模块查过的：悬停里点开 std 的类型，插件按那个文件问悬停，这个文件多半没打开
    fn acquire_including(self: *Server, a: mem.Allocator, path: []const u8) ?*Entry {
        var g = self.table_lock.lock(self.fs);
        defer g.deinit();
        var it = self.analyses.iter();
        while (it.next()) |kv| {
            const e = kv.value;
            if (e.an.unit_of(a, path) == null) continue;
            _ = #atomic_rmw(&e.refs, .add, 1, .acq_rel);
            return e;
        }
        return null;
    }

    // 借来的开始查：拿它的读锁（在上面增量改的要等查着的都做完）。不能拿着表的锁调
    fn reading(_: *Server, e: ?*Entry) ?*Entry {
        if (e) |x| x.an.lock.read_raw();
        return e;
    }

    // reading 过的查完了
    fn release(self: *Server, e: *Entry) void {
        e.an.lock.unlock_read();
        self.release_only(e);
    }

    fn release_only(self: *Server, e: *Entry) void {
        if (#atomic_rmw(&e.refs, .sub, 1, .acq_rel) == 1) self.free_entry(e); // 表里已经换掉了：最后一个查完的放
    }

    // 表里 path 的分析换成 e（null 是拿掉）；换下来的那份还有请求在查的由最后一个查完的放
    fn replace(self: *Server, path: []const u8, e: ?*Entry) void {
        var g = self.table_lock.lock(self.fs);
        defer g.deinit();
        self.swap_in(path, e);
    }

    // 拿着表的锁调
    fn swap_in(self: *Server, path: []const u8, e: ?*Entry) void {
        if (self.idle.take(path)) |k| mem.free(self.a, k);
        const old = self.analyses.remove(path);
        if (e != null) (self.analyses.put(self.a, e.path, e));
        if (old != null) {
            if (#atomic_rmw(&old.refs, .sub, 1, .acq_rel) == 1) self.free_entry(old);
        }
    }

    fn free_entry(self: *Server, e: *Entry) void {
        e.an.release(); // 别的打开的文件可能还共用着它
        mem.free(self.a, e.path);
        mem.destroy(self.a, e);
    }
};

// 排版：回一处处按行的改动（rows 给了只要碰到那几行的），没改动、有语法错回空的
fn format_document(srv: *lsp.Server, req: *jsonrpc.Request, uri: []const u8, rows: ?[2]usize) void {
    const a = req.arena.allocator();
    const doc = srv.docs.get(a, uri) ?? return req.reply(json.Raw{ .text = "[]" }) catch {};
    const edits = formatter.format_edits(a, doc.text.bytes, rows) ?? &.{};
    const out = mem.alloc(a, lsp.protocol.TextEdit, edits.len);
    for *o, x in out, edits {
        o.* = .{
            .range = .{
                .start = doc.text.position_of(x.from, srv.docs.encoding),
                .end = doc.text.position_of(x.to, srv.docs.encoding)
            },
            .new_text = x.text
        };
    }
    req.reply(out) catch {};
}

// 读通知 / 请求的参数时只要 textDocument.uri
// callHierarchy/incomingCalls、outgoingCalls 的参数：上一步 prepareCallHierarchy 给的那一项
const CallParams = struct { item: lsp.protocol.CallHierarchyItem };

const UriOnly = struct {
    text_document: lsp.protocol.TextDocumentIdentifier,
};

// 注册监视磁盘上的 .bsl 和包的清单（client/registerCapability 的参数；JSON 的形状同 lsp.protocol.RegistrationParams）
const watch_registration = Registrations{ .registrations = &.{.{
    .id = "basalt-watch",
    .method = "workspace/didChangeWatchedFiles",
    .register_options = .{ .watchers = &.{ .{ .glob_pattern = "**/*.bsl" }, .{ .glob_pattern = "**/package.jsonc" } } }
}} };

const Registrations = struct {
    registrations: []const Registration,
};

const Registration = struct {
    id: []const u8,
    method: []const u8,
    register_options: WatchOptions,
};

const WatchOptions = struct {
    watchers: []const Watcher,
};

const Watcher = struct {
    glob_pattern: []const u8,
};

// ---------------------------------------------------------------- 每个文件的诊断

// 每个文件现在的诊断：分析给的、优化备注的分开存，合起来发。只记现在有东西的文件：分析里有整个 std，
// 没东西的不发；两样都没了发一次空的清掉、不再记
const Diagnostics = struct {
    a: mem.Allocator,
    fs: io.Io,
    lock: io.Mutex = .{},
    files: HashMap([]const u8, *File) = .{},
    remark_files: HashMap([]const u8, *Touched) = .{}, // 文档的路径 → 它上次收备注涉及的文件

    const File = struct {
        path: []u8,
        found: ?[]u8 = null, // 分析给的 Diagnostic[] 的 JSON（没有是 null）
        remarks: ?[]u8 = null, // 优化备注的
    };

    const Touched = struct {
        doc: []u8,
        files: RawList([]u8) = .{},
    };

    const Kind = enum { found, remarks };

    fn deinit(self: *Diagnostics) void {
        var it = self.files.iter();
        while (it.next()) |e| self.free_file(e.value);
        self.files.deinit(self.a);
        var rt = self.remark_files.iter();
        while (rt.next()) |e| self.free_touched(e.value);
        self.remark_files.deinit(self.a);
    }

    // 一次分析的结果（分析里的每个文件都有）；tmp 是临时的分配器
    fn analyzed(
        self: *Diagnostics, srv: *lsp.Server, tmp: mem.Allocator, files: []const analysis.FileDiagnostics
    ) !void {
        var g = self.lock.lock(self.fs);
        defer g.deinit();
        for f in files {
            if (f.path.len != 0) (try self.set(srv, tmp, f.path, .found, try json_text(tmp, f.items.items)));
        }
    }

    // 一个文档收到的优化备注（只有带备注的文件）：换掉它上次的
    fn remarked(
        self: *Diagnostics, srv: *lsp.Server, tmp: mem.Allocator, doc: []const u8,
        files: []const analysis.FileDiagnostics
    ) !void {
        var g = self.lock.lock(self.fs);
        defer g.deinit();
        if (self.remark_files.remove_entry(doc)) |old| { // 上次涉及、这次没有的清掉
            defer self.free_touched(old.value);
            for f in old.value.files.items {
                var still = false;
                for x in files {
                    if (x.path == f) still = true;
                }
                if (!still) try self.set(srv, tmp, f, .remarks, "[]");
            }
        }
        const t = mem.create(self.a, Touched);
        t.* = .{ .doc = mem.dupe(self.a, u8, doc) };
        errdefer self.free_touched(t);
        for m in files {
            try self.set(srv, tmp, m.path, .remarks, try json_text(tmp, m.items.items));
            t.files.push(self.a, mem.dupe(self.a, u8, m.path));
        }
        self.remark_files.put(self.a, t.doc, t);
    }

    // 关了文档：它收的备注清掉（涉及的别的文件重发），它自己的两样一起清、发一次空的
    fn closed(self: *Diagnostics, srv: *lsp.Server, tmp: mem.Allocator, doc: []const u8) void {
        var g = self.lock.lock(self.fs);
        defer g.deinit();
        if (self.remark_files.remove_entry(doc)) |old| {
            for f in old.value.files.items {
                if (f != doc) self.set(srv, tmp, f, .remarks, "[]") catch {};
            }
            self.free_touched(old.value);
        }
        const f = self.files.remove(doc) ?? return;
        self.free_file(f);
        const uri = lsp.path_to_uri(tmp, doc) catch return;
        srv.notify("textDocument/publishDiagnostics", Publish{ .uri, .diagnostics = .{ .text = "[]" } }) catch {};
    }

    // 换掉 path 的一种诊断（Diagnostic[] 的 JSON），合起来发；两样都没了发一次空的、不再记（拿着锁调）
    fn set(
        self: *Diagnostics, srv: *lsp.Server, tmp: mem.Allocator, path: []const u8, kind: Kind, items: []const u8
    ) !void {
        const empty = items.len <= 2; // "[]"
        var f: *File = undefined;
        if (self.files.get(path)) |existing| f = existing else {
            if (empty) return; // 没东西、以前也没发过
            const n = mem.create(self.a, File);
            n.* = .{ .path = mem.dupe(self.a, u8, path) };
            self.files.put(self.a, n.path, n);
            f = n;
        }
        const slot = if (kind == .found) &f.found else &f.remarks;
        if (slot.*) |old| mem.free(self.a, old);
        slot.* = null;
        if (!empty) slot.* = mem.dupe(self.a, u8, items);
        const uri = try lsp.path_to_uri(tmp, path);
        if (f.found == null and f.remarks == null) {
            self.files.remove(path);
            self.free_file(f);
            try srv.notify("textDocument/publishDiagnostics", Publish{ .uri, .diagnostics = .{ .text = "[]" } });
            return;
        }
        try srv.notify("textDocument/publishDiagnostics", Publish{
            .uri,
            .diagnostics = .{ .text = merge(tmp, f.found, f.remarks) }
        });
    }

    fn free_file(self: *Diagnostics, f: *File) void {
        if (f.found) |x| mem.free(self.a, x);
        if (f.remarks) |x| mem.free(self.a, x);
        mem.free(self.a, f.path);
        mem.destroy(self.a, f);
    }

    fn free_touched(self: *Diagnostics, t: *Touched) void {
        for x in t.files.items { mem.free(self.a, x); }
        t.files.deinit(self.a);
        mem.free(self.a, t.doc);
        mem.destroy(self.a, t);
    }
};

// 两个 Diagnostic[] 的 JSON 并成一个（null 是没有；至少一个不是 null）
fn merge(a: mem.Allocator, x: ?[]const u8, y: ?[]const u8) []const u8 {
    const p = x ?? return y.!;
    const q = y ?? return p;
    return fmt.alloc_print(a, $"[{p[1 .. ^1]},{q[1 .. ^1]}]");
}

fn json_text(a: mem.Allocator, v: []const lsp.protocol.Diagnostic) ![]const u8 {
    var out: RawList(u8) = .{};
    errdefer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    json.write_with(w.writer(), v, lsp.json_options) catch return error.out_of_memory;
    return out.to_owned_slice(a);
}

const Publish = struct {
    uri: []const u8,
    diagnostics: json.Raw,
};

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.io.process;
import std.jsonrpc.framing;

const Seen = struct {
    id: ?i64 = null,
    method: ?[]const u8 = null,
    result: ?json.Raw = null,
    params: ?json.Raw = null,
    error_: ?json.Raw = null,
};

test "优化备注：有没查完的改动、刚改过的时候不开始收，收的时候不算在忙（请求不等它），又改了就叫停" {
    const a = testing.allocator();
    var server = Server.init(io.blocking(), a);
    defer server.deinit();
    server.enqueue(&server.dirty, "file:///a.bsl", true);
    server.enqueue(&server.remarks_due, "file:///a.bsl", false);
    try #expect(server.take_remark() == null); // 改动还没查
    mem.free(a, server.dirty.remove(0));
    try #expect(server.take_remark() == null); // 刚改过
    server.remarks_ms = 0;
    const uri = server.take_remark() ?? return error.no_remark;
    defer mem.free(a, uri);
    try #expect(server.remark_busy == 1 and server.busy == 0 and !server.remark_cancel);
    server.enqueue(&server.dirty, "file:///a.bsl", true);
    try #expect(server.remark_cancel);
    server.remark_busy = 0;
}

test "selfhost 的语言服务器：打开带错的文档发诊断，悬停、跳转、大纲、着色、参数提示、改名、代码动作、格式化" {
    const a = testing.allocator();
    var server = Server.init(io.blocking(), a);
    defer server.deinit();
    server.remarks = false; // 备注要按 release 档编整个程序：只在测它的那个里收

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    // 分析要入口在磁盘上（内容用编辑器给的那份）：临时目录里放一个旧的 main.bsl
    var tmp = try io.TempDir.create(a, "basalt-lsp-test");
    defer tmp.deinit();
    const dir = tmp.path;
    const path = fmt.alloc_print(al, $"{dir}/main.bsl");
    try io.write_file(io.blocking(), path, "pub fn main() void {}\n");
    const uri = try lsp.path_to_uri(al, path);
    const text = "const answer: u32 = 42;\\n\\npub fn  main() void {\\n    const x = answer + nope;\\n    _ = add(x, 2);\\n}\\n\\nfn add(p: u32, q: u32) u32 {\\n    return p + q;\\n}\\nconst Pair = struct {\\n    x: u32,\\n};\\n\\nfn mk(p: Pair) Pair {\\n    return p;\\n}\\n\\nfn each(T: type, k: u32, v: T) void {\\n    for x in v { _ = add(k, 1); }\\n}\\n"; // 放进 JSON 的字符串里：\n 写成转义
    const msgs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"processId\":null,\"rootUri\":null,\"capabilities\":{}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\",\"languageId\":\"basalt\",\"version\":1,\"text\":\"{text}\"}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/hover\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":3,\"character\":15}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/definition\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":3,\"character\":15}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"textDocument/documentSymbol\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"textDocument/formatting\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"options\":{{\"tabSize\":4,\"insertSpaces\":true}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"textDocument/semanticTokens/full\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"textDocument/inlayHint\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":9,\"character\":0}}}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"textDocument/signatureHelp\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":4,\"character\":15}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"textDocument/prepareRename\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":0,\"character\":7}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"textDocument/rename\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":0,\"character\":7}},\"newName\":\"reply\"}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"textDocument/rename\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":0,\"character\":7}},\"newName\":\"has space\"}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"textDocument/codeAction\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"range\":{{\"start\":{{\"line\":3,\"character\":14}},\"end\":{{\"line\":3,\"character\":27}}}},\"context\":{{\"diagnostics\":[]}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"textDocument/hover\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":14,\"character\":4}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":15,\"method\":\"textDocument/inlayHint\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"range\":{{\"start\":{{\"line\":17,\"character\":0}},\"end\":{{\"line\":20,\"character\":0}}}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":16,\"method\":\"textDocument/rangeFormatting\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"range\":{{\"start\":{{\"line\":2,\"character\":0}},\"end\":{{\"line\":3,\"character\":0}}}},\"options\":{{\"tabSize\":4,\"insertSpaces\":true}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"id\":17,\"method\":\"textDocument/rangeFormatting\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":2,\"character\":0}}}},\"options\":{{\"tabSize\":4,\"insertSpaces\":true}}}}}}"
        ),
        "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"shutdown\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}",
    };
    var input: RawList(u8) = .{};
    defer input.deinit(a);
    var iw = io.ListWriter{ .list = &input, .a };
    for m in msgs { (try framing.write(iw.writer(), .content_length, m)); }
    var src = io.BytesReader.init(input.items);
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var ow = io.ListWriter{ .list = &out, .a };
    var srv = lsp.Server.init(io.blocking(), a, src.reader(), ow.writer());
    defer srv.deinit();
    try #expect((try server.serve(&srv)) == 0);

    var diag_seen = false;
    var results: [18]?[]const u8 = undefined;
    for *r in &results { r.* = null; }
    var failures: [18]?[]const u8 = undefined;
    for *f in &failures { f.* = null; }
    var back = io.BytesReader.init(out.items);
    var r = framing.Reader{ .r = back.reader() };
    defer r.deinit(a);
    while (try r.next(a, .content_length)) |body| {
        const s = try json.parse(Seen, al, body, .{});
        if (s.method) |m| {
            if (m == "textDocument/publishDiagnostics" and s.params.!.text.contains("nope")) diag_seen = true;
        } else if (s.id) |id| {
            results[id as usize] = if (s.result) |res| res.text else "null";
            if (s.error_) |e| failures[id as usize] = e.text;
        }
    }
    try #expect(diag_seen);
    try #expect(results[1].!.contains("semanticTokensProvider")
        and results[1].!.contains("tokenTypes")
        and results[1].!.contains("prepareProvider"));
    try #expect(results[6].!.contains("\"data\":[")); // 着色
    try #expect(results[7].!.contains("[")); // 类型提示（x 的类型推不出来：可以是空的）
    try #expect(results[8].!.contains("p: u32") and results[8].!.contains("\"activeParameter\":1")); // add(x, 2) 的第二个参数
    try #expect(results[9].!.contains("\"placeholder\":\"answer\""));
    try #expect(results[10].!.contains("\"changes\"") and results[10].!.contains("reply"));
    try #expect(failures[11] != null and failures[11].!.contains("-32803")); // 名字不合法：RequestFailed
    try #expect(results[12].!.contains("["));
    try #expect(results[2].!.contains("u32")); // 悬停在 answer 上
    try #expect(results[2].!.contains("[basalt.declaration]: file:") and results[2].!.contains("#L1,7")); // 它的声明：插件的“去源码”
    try #expect(results[14].!.contains("fn mk(p: Pair) Pair")
        and results[14].!.contains("[Pair]: file:")
        and results[14].!.contains("#L11,7")); // 签名里的类型名：插件做成链接
    try #expect(results[14].!.contains("[p]: file:") and results[14].!.contains("parameter declaration")); // 参数也记着种类：插件照编辑器的语义着色上色
    try #expect(results[15].!.contains("\"p:\"") and results[15].!.contains("\"q:\"")); // 没人实例化的泛型里，序列是占位类型的 for 体照样标参数名（体要试查）
    try #expect(results[3].!.contains("\"line\":0")); // 跳到第 0 行的声明
    try #expect(results[4].!.contains("answer") and results[4].!.contains("main"));
    try #expect(results[5].!.contains("pub fn main()")); // 格式化：两个空格并成一个
    try #expect(results[5].!.contains("\"line\":2") and !results[5].!.contains("answer")); // 只动那一行，不是换掉全文
    try #expect(results[16].! == results[5].! and results[17].! == "[]"); // 只排选中的：第 2 行那一处；选了 0、1 行（到第 2 行开头）的没有
}

test "selfhost 的语言服务器：改动记下、等安静了在后台查，查到改好的就发空的诊断" {
    const a = testing.allocator();
    var server = Server.init(io.blocking(), a);
    defer server.deinit();
    server.remarks = false; // 备注要按 release 档编整个程序：只在测它的那个里收
    server.debounce_ms = 20;
    server.verify_ms = 40;

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-lsp-test2");
    defer tmp.deinit();
    const dir = tmp.path;
    const path = fmt.alloc_print(al, $"{dir}/main.bsl");
    try io.write_file(io.blocking(), path, "pub fn main() void {}\n");
    const uri = try lsp.path_to_uri(al, path);
    const msgs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"processId\":null,\"rootUri\":null,\"capabilities\":{}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\",\"languageId\":\"basalt\",\"version\":1,\"text\":\"pub fn main() void {{ _ = nope; }}\"}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\",\"version\":2}},\"contentChanges\":[{{\"text\":\"pub fn main() void {{}}\"}}]}}}}"
        ),
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}",
    };
    var in1: RawList(u8) = .{};
    defer in1.deinit(a);
    var w1 = io.ListWriter{ .list = &in1, .a };
    for m in msgs[0..4] { (try framing.write(w1.writer(), .content_length, m)); }
    var in2: RawList(u8) = .{};
    defer in2.deinit(a);
    var w2 = io.ListWriter{ .list = &in2, .a };
    for m in msgs[4..] { (try framing.write(w2.writer(), .content_length, m)); }
    var src = Staged{
        .first = io.BytesReader.init(in1.items),
        .second = io.BytesReader.init(in2.items),
        .settle = &server
    }; // 改动后台查完再 shutdown
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var ow = io.ListWriter{ .list = &out, .a };
    var srv = lsp.Server.init(io.blocking(), a, &src as io.Reader, ow.writer());
    defer srv.deinit();
    try #expect((try server.serve(&srv)) == 0);

    var first_has_error = false;
    var last_for_file: []const u8 = "";
    var seen: u32 = 0;
    var back = io.BytesReader.init(out.items);
    var r = framing.Reader{ .r = back.reader() };
    defer r.deinit(a);
    while (try r.next(a, .content_length)) |body| {
        const s = try json.parse(Seen, al, body, .{});
        if (s.method) |m| {
            if (m != "textDocument/publishDiagnostics" or !s.params.!.text.contains("main.bsl")) continue;
            if (seen == 0) first_has_error = s.params.!.text.contains("nope");
            last_for_file = s.params.!.text;
            seen += 1;
        }
    }
    try #expect(first_has_error);
    try #expect(seen >= 2 and last_for_file.contains("\"diagnostics\":[]"));
    try #expect(server.in_place == 1 and server.unverified.items.len == 0); // 只动了函数体：增量改的，停手以后又整个查过
}

test "selfhost 的语言服务器：磁盘上变了，同一个包里开着的几个文件只重查一份、共用它" {
    const a = testing.allocator();
    var server = Server.init(io.blocking(), a);
    defer server.deinit();
    server.remarks = false;
    server.debounce_ms = 20;
    server.verify_ms = 40;
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-lsp-test6");
    defer tmp.deinit();
    const names = [_][]const u8{ "main.bsl", "one.bsl", "two.bsl" };
    const texts = [_][]const u8{
        "import .one;\nimport .two;\n\npub fn main() void {\n    _ = one.a() + two.b();\n}\n",
        "pub fn a() i32 {\n    return 1;\n}\n", "pub fn b() i32 {\n    return 2;\n}\n"
    };
    try io.write_file(io.blocking(), fmt.alloc_print(al, $"{tmp.path}/package.jsonc"), "{ \"name\": \"app\" }\n");
    var in1: RawList(u8) = .{};
    defer in1.deinit(a);
    var w1 = io.ListWriter{ .list = &in1, .a };
    try framing.write(
        w1.writer(), .content_length,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"processId\":null,\"rootUri\":null,\"capabilities\":{}}}"
    );
    try framing.write(w1.writer(), .content_length, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    var first: []const u8 = "";
    for n, i in names, [0..) {
        const path = fmt.alloc_print(al, $"{tmp.path}/{n}");
        try io.write_file(io.blocking(), path, texts[i]);
    }
    for n, i in names, [0..) {
        const uri = try lsp.path_to_uri(al, fmt.alloc_print(al, $"{tmp.path}/{n}"));
        if (i == 0) first = uri;
        try framing.write(
            w1.writer(), .content_length,
            fmt.alloc_print(
                al,
                $"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\",\"languageId\":\"basalt\",\"version\":1,\"text\":\"{texts[i].replace(al, "\n", "\\n")}\"}}}}}}"
            )
        );
    }
    try framing.write(
        w1.writer(), .content_length,
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"method\":\"workspace/didChangeWatchedFiles\",\"params\":{{\"changes\":[{{\"uri\":\"{first}\",\"type\":2}}]}}}}"
        )
    );
    var in2: RawList(u8) = .{};
    defer in2.deinit(a);
    var w2 = io.ListWriter{ .list = &in2, .a };
    try framing.write(w2.writer(), .content_length, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\"}");
    try framing.write(w2.writer(), .content_length, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}");
    var src = Staged{
        .first = io.BytesReader.init(in1.items),
        .second = io.BytesReader.init(in2.items),
        .settle = &server
    };
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var ow = io.ListWriter{ .list = &out, .a };
    var srv = lsp.Server.init(io.blocking(), a, &src as io.Reader, ow.writer());
    defer srv.deinit();
    try #expect((try server.serve(&srv)) == 0);
    var one: ?*analysis.Analysis = null;
    try #expect(server.analyses.len() == 3);
    var it = server.analyses.iter();
    while (it.next()) |e| {
        if (one == null) one = e.value.an;
        try #expect(e.value.an == one);
    }
    for k in server.kept.items { try #expect(k == one.!); } // 留着的那份也是它
    // 闲着的都放掉；再问其中一个，重查一份
    server.idle_ms = 1;
    thread.sleep(.from_ms(5));
    server.drop_idle();
    try #expect(server.analyses.len() == 0 and server.kept.items.len == 0 and server.idle.len() == 3);
    const path = lsp.uri_to_path(al, first);
    server.revive(&srv, al, first, path);
    try #expect(server.analyses.len() == 1 and server.idle.len() == 2 and server.analyses.get(path).!.an.loaded);
}

test "selfhost 的语言服务器：打开时先只查这一个文件，找引用等整个包的；查完以后几个文件共用整个包的那份" {
    const a = testing.allocator();
    var server = Server.init(io.blocking(), a);
    defer server.deinit();
    server.remarks = false;
    server.glance_max = 2;
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-lsp-test9");
    defer tmp.deinit();
    const one = "pub fn shared() i32 {\n    return 1;\n}\n";
    const two = "import .one;\n\npub fn b() i32 {\n    return one.shared();\n}\n";
    try io.write_file(io.blocking(), fmt.alloc_print(al, $"{tmp.path}/package.jsonc"), "{ \"name\": \"app\" }\n");
    const path = fmt.alloc_print(al, $"{tmp.path}/one.bsl");
    try io.write_file(io.blocking(), path, one);
    try io.write_file(io.blocking(), fmt.alloc_print(al, $"{tmp.path}/two.bsl"), two);
    // 只查 one.bsl：two.bsl 里的用处看不到，别的文件不能共用它
    var job = server.session.begin(path);
    defer job.deinit();
    job.entry_only = true;
    const an = job.run();
    defer an.release();
    try #expect(an.loaded and an.entry_only and !an.covers(al, path));
    const uri = try lsp.path_to_uri(al, path);
    var in1: RawList(u8) = .{};
    defer in1.deinit(a);
    var w1 = io.ListWriter{ .list = &in1, .a };
    const say: Fn([]const u8) void = |text| => framing.write(w1.writer(), .content_length, text) catch {};
    say("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"processId\":null,\"rootUri\":null,\"capabilities\":{}}}");
    say("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    say(fmt.alloc_print(
        al,
        $"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\",\"languageId\":\"basalt\",\"version\":1,\"text\":\"{one.replace(al, "\n", "\\n")}\"}}}}}}"
    ));
    say(fmt.alloc_print(
        al,
        $"{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/references\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":0,\"character\":8}},\"context\":{{\"includeDeclaration\":true}}}}}}"
    ));
    say("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\"}");
    say("{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}");
    var src = io.BytesReader.init(in1.items);
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var ow = io.ListWriter{ .list = &out, .a };
    var srv = lsp.Server.init(io.blocking(), a, src.reader(), ow.writer());
    defer srv.deinit();
    try #expect((try server.serve(&srv)) == 0);
    try #expect((out.items as []const u8).contains("two.bsl")); // 找引用等到了整个包的那份
    try #expect(!server.analyses.get(path).!.an.entry_only);
}

test "selfhost 的语言服务器：找引用、改名看得到工作区里没打开的包：依赖它的、又提到这个名字的才查" {
    const a = testing.allocator();
    const fs = io.blocking();
    var server = Server.init(fs, a);
    defer server.deinit();
    server.remarks = false;
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-lsp-around");
    defer tmp.deinit();
    const low = "pub fn shared() i32 {\n    return 1;\n}\n";
    for x in [_][2][]const u8{
        .{ "basalt.workspace.jsonc", "{ \"members\": [\"low\", \"mid\", \"top\", \"apart\"] }\n" },
        .{ "low/package.jsonc", "{ \"name\": \"low\" }\n" }, .{ "low/index.bsl", low },
        .{ "mid/package.jsonc", "{ \"name\": \"mid\", \"deps\": { \"low\": { \"path\": \"../low\" } } }\n" },
        .{ "mid/index.bsl", "import low;\n\npub fn twice() i32 {\n    return low.shared() * 2;\n}\n" },
        .{
            "top/package.jsonc",
            "{ \"name\": \"top\", \"deps\": { \"mid\": { \"path\": \"../mid\" }, \"low\": { \"path\": \"../low\" } } }\n"
        },
        .{
            "top/main.bsl",
            "import mid;\nimport low.{shared};\n\npub fn main() void {\n    _ = mid.twice() + shared();\n}\n"
        },
        .{ "apart/package.jsonc", "{ \"name\": \"apart\" }\n" },
        .{ "apart/index.bsl", "pub fn shared() i32 {\n    return 2;\n}\n" }
    } {
        try fs.make_path(io.path.parent(tmp.file(al, x[0])));
        try io.write_file(fs, tmp.file(al, x[0]), x[1]);
    }
    const uri = try lsp.path_to_uri(al, tmp.file(al, "low/index.bsl"));
    var in1: RawList(u8) = .{};
    defer in1.deinit(a);
    var w1 = io.ListWriter{ .list = &in1, .a };
    const say: Fn(json.Value) void = |v| => {
        framing.write(w1.writer(), .content_length, json.to_text(al, v) catch "") catch {};
    };
    const ask: Fn(i64, []const u8, json.Value) void = |id, method, params| => say(.{ .object = &.{
        .{ .key = "jsonrpc", .value = .{ .string = "2.0" } }, .{ .key = "id", .value = .{ .integer = id } },
        .{ .key = "method", .value = .{ .string = method } }, .{ .key = "params", .value = params }
    } });
    const read = |text: []const u8| => json.parse(json.Value, al, text) catch .nil;
    ask(1, "initialize", read("{\"processId\":null,\"rootUri\":null,\"capabilities\":{}}"));
    say(read("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}"));
    say(read(fmt.alloc_print(
        al,
        $"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\",\"languageId\":\"basalt\",\"version\":1,\"text\":\"{low.replace(al, "\n", "\\n")}\"}}}}}}"
    )));
    const at = fmt.alloc_print(
        al, $"\"textDocument\":{{\"uri\":\"{uri}\"}},\"position\":{{\"line\":0,\"character\":8}}"
    );
    ask(
        2, "textDocument/references", read(fmt.alloc_print(al, $"{{{at},\"context\":{{\"includeDeclaration\":true}}}}"))
    );
    ask(4, "textDocument/rename", read(fmt.alloc_print(al, $"{{{at},\"newName\":\"common\"}}")));
    say(read("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\"}"));
    say(read("{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}"));
    var src = io.BytesReader.init(in1.items);
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var ow = io.ListWriter{ .list = &out, .a };
    var srv = lsp.Server.init(fs, a, src.reader(), ow.writer());
    defer srv.deinit();
    try #expect((try server.serve(&srv)) == 0);
    var found: ?json.Value = null;
    var renamed: ?json.Value = null;
    for part in (out.items as []const u8).split("Content-Length: ") {
        const v = read(part[part.index_of("{") ?? continue ..]);
        const id = v.get("id") ?? continue;
        if (id == .integer and id.integer == 2) found = v.get("result");
        if (id == .integer and id.integer == 4) renamed = v.get("result");
    }
    try #expect(found.!.array.len == 4); // 声明、mid 一处、top 两处（import 的、调用的）
    const files = renamed.!.get("changes").!.object;
    try #expect(files.len == 3);
    for f in files {
        try #expect(!f.key.contains("apart") and f.value.array.len == (if (f.key.contains("top")) 2 else 1));
    }
}

test "selfhost 的语言服务器：注册监视，磁盘上的依赖改好了重查、清掉它的诊断；没诊断的文件（std 的）不发；没关系的、字没变的不重查" {
    const a = testing.allocator();
    var server = Server.init(io.blocking(), a);
    defer server.deinit();
    server.remarks = false; // 备注要按 release 档编整个程序：只在测它的那个里收
    server.debounce_ms = 0; // 在读的循环里当场查：读到第二段以前第一段的都查完了

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-lsp-test3");
    defer tmp.deinit();
    const dir = tmp.path;
    const main_path = fmt.alloc_print(al, $"{dir}/main.bsl");
    const dep_path = fmt.alloc_print(al, $"{dir}/dep.bsl");
    try io.write_file(io.blocking(), main_path, "import .dep;\n\npub fn main() void {\n    _ = dep.f();\n}\n");
    try io.write_file(io.blocking(), dep_path, "pub fn f() u32 {\n    return nope;\n}\n");
    const main_uri = try lsp.path_to_uri(al, main_path);
    const dep_uri = try lsp.path_to_uri(al, dep_path);
    const first = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"processId\":null,\"rootUri\":null,\"capabilities\":{\"workspace\":{\"didChangeWatchedFiles\":{\"dynamicRegistration\":true}}}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{main_uri}\",\"languageId\":\"basalt\",\"version\":1,\"text\":\"import .dep;\\n\\npub fn main() void {{\\n    _ = dep.f();\\n}}\\n\"}}}}}}"
        ),
    };
    const second = [_][]const u8{
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"method\":\"workspace/didChangeWatchedFiles\",\"params\":{{\"changes\":[{{\"uri\":\"{dep_uri}\",\"type\":2}}]}}}}"
        ),
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}",
    };
    var in1: RawList(u8) = .{};
    defer in1.deinit(a);
    var w1 = io.ListWriter{ .list = &in1, .a };
    for m in first { (try framing.write(w1.writer(), .content_length, m)); }
    var in2: RawList(u8) = .{};
    defer in2.deinit(a);
    var w2 = io.ListWriter{ .list = &in2, .a };
    for m in second { (try framing.write(w2.writer(), .content_length, m)); }
    // 第一段读完（都处理完了才会再读）时把 dep.bsl 改好，再给第二段
    var src = Staged{
        .first = io.BytesReader.init(in1.items),
        .second = io.BytesReader.init(in2.items),
        .path = dep_path,
        .fixed = "pub fn f() u32 {\n    return 1;\n}\n"
    };
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var ow = io.ListWriter{ .list = &out, .a };
    var srv = lsp.Server.init(io.blocking(), a, &src as io.Reader, ow.writer());
    defer srv.deinit();
    try #expect((try server.serve(&srv)) == 0);

    var registered = false;
    var dep_seen = List([]const u8).init(al);
    defer dep_seen.deinit();
    var others: u32 = 0;
    var back = io.BytesReader.init(out.items);
    var r = framing.Reader{ .r = back.reader() };
    defer r.deinit(a);
    while (try r.next(a, .content_length)) |body| {
        const m = try json.parse(Seen, al, body, .{});
        const method = m.method ?? continue;
        if (method == "client/registerCapability") {
            registered = m.params.!.text.contains("workspace/didChangeWatchedFiles")
                and m.params.!.text.contains("**/*.bsl");
        } else if (method == "textDocument/publishDiagnostics") {
            if (m.params.!.text.contains("dep.bsl")) (dep_seen.push(m.params.!.text)) else others += 1;
        }
    }
    try #expect(registered);
    try #expect(others == 0); // main.bsl 和 std 的文件没诊断、以前也没发过：不发
    try #expect(dep_seen.items.len == 2
        and dep_seen.items[0].contains("nope")
        and dep_seen.items[1].contains("\"diagnostics\":[]"));

    // 哪几次真的重查了：代数变没变
    const gen: Fn() u64 = || => server.session.generation;
    const tell: Fn([]const u8, lsp.protocol.FileChangeType) void = |path, type_| => {
        const uri = lsp.path_to_uri(al, path) catch return;
        server.disk_changed(&srv, al, &.{.{ .uri, .type_ }});
    };
    const was = gen();
    tell(dep_path, .changed); // 字没变（存了一遍、git 碰了一下）
    try io.blocking().make_dir(tmp.file(al, "basalt-out"));
    try io.write_file(io.blocking(), tmp.file(al, "basalt-out/gen.bsl"), "pub fn g() void {}\n");
    tell(tmp.file(al, "basalt-out/gen.bsl"), .created); // 编出来的
    try io.write_file(io.blocking(), main_path, "broken");
    tell(main_path, .changed); // 开着的：看编辑器里的文字
    try #expect(gen() == was);
    try io.write_file(io.blocking(), tmp.file(al, "more.bsl"), "pub fn h() void {}\n");
    tell(tmp.file(al, "more.bsl"), .created); // 包里多了一个
    try #expect(gen() > was);
}

test "selfhost 的语言服务器：打开时收优化备注（向量化了的循环），和分析的诊断分开存、合起来发，关掉时清掉" {
    const a = testing.allocator();
    const lib = try process.env_var(a, "BASALT_LIB");
    if (lib == null) return; // 不是 basalt test 起的（找不到 LLVM 的库）：跳过
    mem.free(a, lib);
    var server = Server.init(io.blocking(), a);
    defer server.deinit();
    server.debounce_ms = 0; // 备注当场收：确定先后

    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-lsp-test4");
    defer tmp.deinit();
    const dir = tmp.path;
    const path = fmt.alloc_print(al, $"{dir}/vec.bsl");
    // 第 2 行的 for 会向量化（备注）；测试块里的 Two 不是 snake_case（分析的警告）：两样合在一条里发
    try io.write_file(
        io.blocking(), path,
        "pub fn scale(xs: []f32, k: f32) void {\n    for *x in xs { x.* *= k; }\n}\n\ntest \"scale\" {\n    const Two: f32 = 2;\n    var buf: [64]f32 = undefined;\n    for *b in &buf { b.* = 1; }\n    scale(&buf, Two);\n    #expect(buf[3] == 2) catch |err| return err;\n}\n"
    );
    const uri = try lsp.path_to_uri(al, path);
    const msgs = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"processId\":null,\"rootUri\":null,\"capabilities\":{}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\",\"languageId\":\"basalt\",\"version\":1,\"text\":\"pub fn scale(xs: []f32, k: f32) void {{\\n    for *x in xs {{ x.* *= k; }}\\n}}\\n\\ntest \\\"scale\\\" {{\\n    const Two: f32 = 2;\\n    var buf: [64]f32 = undefined;\\n    for *b in &buf {{ b.* = 1; }}\\n    scale(&buf, Two);\\n    #expect(buf[3] == 2) catch |err| return err;\\n}}\\n\"}}}}}}"
        ),
        fmt.alloc_print(
            al,
            $"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didClose\",\"params\":{{\"textDocument\":{{\"uri\":\"{uri}\"}}}}}}"
        ),
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}",
    };
    var input: RawList(u8) = .{};
    defer input.deinit(a);
    var iw = io.ListWriter{ .list = &input, .a };
    for m in msgs { (try framing.write(iw.writer(), .content_length, m)); }
    var src = io.BytesReader.init(input.items);
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var ow = io.ListWriter{ .list = &out, .a };
    var srv = lsp.Server.init(io.blocking(), a, src.reader(), ow.writer());
    defer srv.deinit();
    try #expect((try server.serve(&srv)) == 0);

    var seen = List([]const u8).init(al);
    defer seen.deinit();
    var back = io.BytesReader.init(out.items);
    var r = framing.Reader{ .r = back.reader() };
    defer r.deinit(a);
    while (try r.next(a, .content_length)) |body| {
        const m = try json.parse(Seen, al, body, .{});
        if (m.method) |name| {
            if (name == "textDocument/publishDiagnostics" and m.params.!.text.contains("vec.bsl"))
                (seen.push(m.params.!.text));
        }
    }
    // 打开：分析的警告 → 备注到了和警告合在一条里（备注是提示级、带 pass 的名字）→ 关掉发一次空的
    try #expect(seen.items.len == 3);
    try #expect(seen.items[0].contains("snake_case") and !seen.items[0].contains("vectorized"));
    try #expect(seen.items[1].contains("snake_case")
        and seen.items[1].contains("vectorized: ")
        and seen.items[1].contains("\"severity\":4")
        and seen.items[1].contains("basalt optimizer"));
    try #expect(seen.items[2].contains("\"diagnostics\":[]"));
}

// 先读完 first（都处理完了才会再读），等后台做完（settle）、把 path 写成 fixed，再读 second
const Staged = struct {
    first: io.BytesReader,
    second: io.BytesReader,
    settle: ?*Server = null,
    path: ?[]const u8 = null,
    fixed: []const u8 = "",
    switched: bool = false,

    pub fn read(self: *Staged, buf: []u8) !usize {
        if (!self.switched) {
            const n = try self.first.read(buf);
            if (n > 0) return n;
            self.switched = true;
            if (self.settle) |sv| sv.settle();
            if (self.path) |p| io.write_file(io.blocking(), p, self.fixed) catch return error.read_failed;
        }
        return self.second.read(buf);
    }
};
