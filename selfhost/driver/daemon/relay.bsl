//*
basalt mcp、basalt lsp 的转接（小客户端这头）：客户端（Claude Code、CLion、VS Code）连着 basalt.exe，basalt.exe 连着 basalt-core，中间一条一条原样转。
客户端整个会话只起一次服务器，编译器重编以后它连着的还是旧的，新语法全误报（用户 2026-12-22：“以后你应该自己想办法更新而不是我去点”）——所以：
- 每两秒看一次 basalt-core 换了没有（改的时间、大小；连着两次一样才算写完了）。换了、手上没有没答完的请求、没开着调试会话，就起新的，
  把 initialize 重放一遍（回答吞掉，客户端已经有了），之后的都交给它。起不来（编坏了）接着用旧的，下次再试；
- mcp：换好以后告诉客户端工具的列表变了，新加的工具、改了的参数它自己重新要；
- lsp：换以前问旧的要开着的文档（没存盘的也在），在新的里打开，再请编辑器刷新着色、诊断。旧的不认识这个问法（太旧）就不换；
- basalt-core 自己崩了：mcp 给没答完的请求回错误、下一个请求来时再起；
- lsp 崩了也自己重起（2026-12-23：CLion 看到服务退了只显示“已终止”，不重起，要人去点）：没答完的请求回错误，两秒内起新的，
  开着的文档照记下的重放——上一次交出来的那份（base）加上之后的 didOpen / didChange / didClose 原样再发一遍（journal；不在这头解析、套改动，
  新的自己套，和旧的套出来一样）。记多了就趁空闲问它要一份新的、从头记。重起的半分钟内又崩（一打开就崩的）：退出，不没完没了地起。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{RawList};
import std.core.testing;
import std.core.text.ascii;
import std.core.time;
import std.io;
import std.io.fs;
import std.io.process;
import std.thread;
import std.thread.sync;

pub const Kind = enum { mcp, lsp };

pub fn run(a: mem.Allocator, core: []const u8, kind: Kind) u8 {
    var r = Relay{ .a, .core, .kind };
    defer r.deinit();
    if (!r.start()) {
        io.eprintln($"basalt: can't run {core}");
        return 1;
    }
    var watcher = thread.spawn(a, .{ .name = "relay watch" }, Relay.watch, .{&r}) catch null;
    r.watching = watcher != null;
    var input = Input{ .a, .kind };
    defer input.deinit();
    while (input.next(|chunk| => io.stdin().read(chunk) catch 0)) |text| {
        r.from_client(text);
        if (kind == .lsp and unquote(member(text, "method") ?? "") == "exit") break;
    }
    const code = r.finish();
    if (watcher) |*w| w.join();
    return code;
}

// 不要了的（换下来的旧的、没握上手的、编辑器关了的 lsp）等多久：手上没有没答的，关了输入该马上退。以前一直等——旧的有个线程
// 卡住时，换新的那一步拿着 turn 等它，整个会话从此没有反应（2026-12-25：用户的 CLion 里五个窗口这样，旧的各占着一个核）
const brief = comptime time.Duration.from_ms(5000);

const mine = "basalt-relay"; // 我们自己发的请求的 id：回答不给对方

const Relay = struct {
    a: mem.Allocator,
    core: []const u8,
    kind: Kind,
    turn: sync.Mutex = .{}, // 转一条客户端的消息、换一次，不同时
    now: ?*Link = null,
    stamp: Stamp = .{},
    hello: []u8 = &.{}, // initialize 那一条
    ready: []u8 = &.{}, // initialized 那一条
    debugging: bool = false, // 开着调试会话：它在旧的进程里，不换
    registered: bool = false, // 旧的已经请客户端看着文件了：新的再请就替客户端答应
    stopping: sync.Event = .{},
    out: sync.Mutex = .{}, // 往客户端写的一次一条
    // lsp 崩了重起时要重放的：上一次交出来的开着的文档（JSON 数组），和那以后的文档通知（原样）
    base: []u8 = &.{},
    journal: RawList([]u8) = .{},
    journal_bytes: usize = 0,
    watching: bool = false, // 看着的线程起来了：崩了由它重起
    born: time.Instant = .{ .ns = 0 }, // 现在这个什么时候起的
    revived: bool = false, // 现在这个是崩了以后重起的

    fn deinit(self: *Relay) void {
        mem.free(self.a, self.hello);
        mem.free(self.a, self.ready);
        mem.free(self.a, self.base);
        self.forget_journal();
        self.journal.deinit(self.a);
    }

    fn forget_journal(self: *Relay) void {
        for m in self.journal.items { mem.free(self.a, m); }
        self.journal.clear();
        self.journal_bytes = 0;
    }

    // 问现在这个要一份开着的文档，从这里重新记；它不认识这个问法（太旧）、没答是 false。调用的人拿着 turn：这中间没有客户端的消息插进来
    fn rebase(self: *Relay, l: *Link) bool {
        const docs = l.documents() ?? return false;
        mem.free(self.a, self.base);
        self.base = docs;
        self.forget_journal();
        return true;
    }

    // 能不能在崩了以后重起：握过手、有人看着
    fn can_revive(self: *const Relay) bool {
        return self.kind == .lsp and self.watching and self.hello.len != 0 and self.ready.len != 0;
    }

    // 起一个 basalt-core，握过手的重放一遍；成了换下原来的。原来的还活着（编译器换了）：先问它要开着的文档；崩了的照记下的重放
    fn start(self: *Relay) bool {
        const stamp = Stamp.of(self.core);
        const old = self.now;
        const again = self.kind == .lsp and self.hello.len != 0;
        if (again and !old.!.gone() and !self.rebase(old.!)) return false;
        const l = Link.open(self) ?? return false;
        if (self.hello.len != 0 and !l.greet(self.hello, self.ready, self.base, self.journal.items)) {
            _ = l.close(brief);
            return false;
        }
        l.pump = thread.spawn(self.a, .{ .name = "relay" }, Link.forward, .{l}) catch {
            _ = l.close(brief);
            return false;
        };
        self.now = l;
        self.stamp = stamp;
        self.born = time.Instant.now();
        if (old) |o| {
            _ = o.close(brief);
            self.refresh();
        }
        return true;
    }

    // lsp 崩了：重起一个。上一个就是重起的、还没活过半分钟（文档一打开就崩的），或者起不来：退出，编辑器那边显示服务停了
    fn revive(self: *Relay) void {
        const again = self.revived and self.born.elapsed().ms() < 30_000;
        if (again or !self.start()) process.exit_now(1);
        self.revived = true;
        self.to_client(
            "{\"jsonrpc\":\"2.0\",\"method\":\"window/logMessage\",\"params\":{\"type\":2,\"message\":\"basalt: the language server crashed and was restarted (the crash is in its stderr above)\"}}"
        );
    }

    // 换好了：请客户端重新要一遍它记着的
    fn refresh(self: *Relay) void {
        if (self.ready.len == 0) return;
        if (self.kind == .mcp) {
            self.to_client("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}");
            return;
        }
        for what in ([_][]const u8{ "semanticTokens", "diagnostic", "inlayHint" }) {
            const text = fmt.alloc_print(
                self.a, $"{{\"jsonrpc\":\"2.0\",\"id\":\"{mine}-{what}\",\"method\":\"workspace/{what}/refresh\"}}"
            );
            defer mem.free(self.a, text);
            self.to_client(text);
        }
    }

    fn watch(self: *Relay) void {
        var last = Stamp.of(self.core);
        while (!self.stopping.wait_timeout(time.Duration.from_ms(2000))) {
            const s = Stamp.of(self.core);
            const settled = s == last and s.size != 0;
            last = s;
            var g = self.turn.lock();
            defer g.deinit();
            const l = self.now ?? return;
            if (l.gone()) {
                if (self.can_revive()) self.revive();
                continue;
            }
            if (self.debugging or !l.idle()) continue;
            if (self.hello.len != 0 and self.ready.len == 0) continue; // 握手才走了一半
            if (settled and s != self.stamp) {
                if (!self.start()) self.stamp = s; // 起不来：等它再变
                continue;
            }
            // 记的文档通知多了（打字一下一条）：要一份新的，从头记
            if (self.journal.items.len > 512 or self.journal_bytes > 8 << 20) _ = self.rebase(l);
        }
    }

    fn from_client(self: *Relay, text: []const u8) void {
        var g = self.turn.lock();
        defer g.deinit();
        const id = member(text, "id");
        const method = unquote(member(text, "method") ?? "");
        if (method.len == 0 and unquote(id ?? "").starts_with(mine)) return; // 答我们自己问的
        if (self.kind == .mcp and id != null and method.len != 0 and self.now.!.gone()) _ = self.start();
        if (method == "initialize") self.keep(&self.hello, text);
        if (method == "notifications/initialized" or method == "initialized") self.keep(&self.ready, text);
        if (method == "tools/call") {
            const name = unquote(member(member(text, "params") ?? "", "name") ?? "");
            if (name == "debug_start") self.debugging = true;
            if (name == "debug_stop") self.debugging = false;
        }
        if (self.kind == .lsp
                and (method == "textDocument/didOpen"
                    or method == "textDocument/didChange"
                    or method == "textDocument/didClose")) {
            self.journal.push(self.a, mem.dupe(self.a, u8, text));
            self.journal_bytes += text.len;
        }
        self.now.!.send(text, if (method.len != 0) id else null);
    }

    fn keep(self: *Relay, slot: *[]u8, text: []const u8) void {
        mem.free(self.a, slot.*);
        slot.* = mem.dupe(self.a, u8, text);
    }

    fn to_client(self: *Relay, text: []const u8) void {
        var g = self.out.lock();
        defer g.deinit();
        const w = io.stdout();
        if (self.kind == .lsp) {
            const head = fmt.alloc_print(self.a, $"Content-Length: {text.len}\r\n\r\n");
            defer mem.free(self.a, head);
            w.write(head) catch {};
        }
        w.write(text) catch {};
        if (self.kind == .mcp) w.write("\n") catch {};
        w.flush() catch {};
    }

    // 客户端关了：等它把手上的答完、退出
    fn finish(self: *Relay) u8 {
        self.stopping.set();
        var g = self.turn.lock();
        defer g.deinit();
        const l = self.now.!;
        self.now = null;
        return l.close(if (self.kind == .lsp) brief else null); // mcp：最后几个还在答（编译、跑程序），等它答完
    }
};

// 一个跑着的 basalt-core
const Link = struct {
    r: *Relay,
    child: io.Child,
    input: Input,
    pump: ?thread.Thread(void) = null,
    mu: sync.Mutex = .{},
    asked: RawList([]u8) = .{}, // 没答完的请求的 id（原样的 JSON）
    ended: bool = false,
    closing: bool = false, // 我们让它退的
    saved: ?[]u8 = null, // 它交出来的开着的文档
    answered_docs: sync.Event = .{},

    fn open(r: *Relay) ?*Link {
        const what: []const u8 = if (r.kind == .mcp) "mcp" else "lsp";
        const child = process.spawn(io.blocking(), .{ .argv = &.{ r.core, what }, .stdin = .pipe, .stdout = .pipe })
            catch return null;
        const l = mem.create(r.a, Link);
        l.* = .{ .r, .child, .input = .{ .a = r.a, .kind = r.kind } };
        return l;
    }

    fn write(self: *Link, text: []const u8) bool {
        const f = self.child.stdin ?? return false;
        const blk = io.blocking();
        if (self.r.kind == .lsp) {
            var head: [48]u8 = undefined;
            const h = fmt.buf_print(&head, $"Content-Length: {text.len}\r\n\r\n") catch return false;
            f.write_all(blk, h) catch return false;
        }
        f.write_all(blk, text) catch return false;
        if (self.r.kind == .mcp) f.write_all(blk, "\n") catch return false;
        return true;
    }

    fn next(self: *Link) ?[]const u8 {
        const f = self.child.stdout.!;
        return self.input.next(|chunk| => f.read(io.blocking(), chunk) catch 0);
    }

    // 把开头那次握手重放一遍，回答不给客户端；再把开着的文档打开、那以后的文档通知原样再发一遍
    fn greet(self: *Link, hello: []const u8, ready: []const u8, documents: []const u8, later: []const []u8) bool {
        if (!self.write(hello)) return false;
        const answer = self.next() ?? return false;
        if (member(answer, "result") == null) return false;
        if (ready.len != 0 and !self.write(ready)) return false;
        var it = Elements{ .text = documents };
        while (it.next()) |doc| {
            const text = fmt.alloc_print(
                self.r.a,
                $"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{doc}}}}}"
            );
            defer mem.free(self.r.a, text);
            if (!self.write(text)) return false;
        }
        for m in later { if (!self.write(m)) return false; }
        return true;
    }

    // 开着的文档（JSON 数组）；太旧、不认识这个问法的是 null
    fn documents(self: *Link) ?[]u8 {
        self.answered_docs.reset();
        if (!self.write("{\"jsonrpc\":\"2.0\",\"id\":\"basalt-relay-documents\",\"method\":\"basalt/openDocuments\"}"))
            return null;
        if (!self.answered_docs.wait_timeout(time.Duration.from_ms(10_000))) return null;
        const out = self.saved;
        self.saved = null;
        return out;
    }

    // 先记下 id 再写；已经没了的当场回错误
    fn send(self: *Link, text: []const u8, id: ?[]const u8) void {
        if (id) |x| {
            var g = self.mu.lock();
            defer g.deinit();
            if (self.ended) return self.fail(x);
            self.asked.push(self.r.a, mem.dupe(self.r.a, u8, x));
        }
        _ = self.write(text); // 写不进去：它没了，读的那头会给没答完的回错误
    }

    fn fail(self: *Link, id: []const u8) void {
        const text = fmt.alloc_print(
            self.r.a,
            $"{{\"jsonrpc\":\"2.0\",\"id\":{id},\"error\":{{\"code\":-32603,\"message\":\"basalt-core exited before answering; call again to restart it\"}}}}"
        );
        defer mem.free(self.r.a, text);
        self.r.to_client(text);
    }

    // 读的线程：一条一条转给客户端，读到头是它退了
    fn forward(self: *Link) void {
        while (self.next()) |text| {
            const id = member(text, "id");
            const method = unquote(member(text, "method") ?? "");
            if (method.len == 0 and unquote(id ?? "") == "basalt-relay-documents") {
                if (member(text, "result")) |docs| self.saved = mem.dupe(self.r.a, u8, docs);
                self.answered_docs.set();
                continue;
            }
            if (method == "client/registerCapability") {
                if (self.r.registered) {
                    _ = self.answer(id ?? continue);
                    continue;
                }
                self.r.registered = true;
            }
            if (method.len == 0) {
                if (id) |x| self.answered(x);
            }
            self.r.to_client(text);
        }
        var g = self.mu.lock();
        defer g.deinit();
        self.ended = true;
        self.answered_docs.set();
        // lsp 崩了：看着的线程两秒内重起（Relay.revive）；还没握完手的没法重放，退出
        if (self.r.kind == .lsp and !self.closing and !self.r.can_revive()) process.exit_now(1);
        for id in self.asked.items {
            self.fail(id);
            mem.free(self.r.a, id);
        }
        self.asked.clear();
    }

    // 替客户端回一个空的回答
    fn answer(self: *Link, id: []const u8) bool {
        const text = fmt.alloc_print(self.r.a, $"{{\"jsonrpc\":\"2.0\",\"id\":{id},\"result\":null}}");
        defer mem.free(self.r.a, text);
        return self.write(text);
    }

    fn answered(self: *Link, id: []const u8) void {
        var g = self.mu.lock();
        defer g.deinit();
        for x, i in self.asked.items, [0..) {
            if (x != id) continue;
            mem.free(self.r.a, x);
            _ = self.asked.swap_remove(i);
            return;
        }
    }

    fn idle(self: *Link) bool {
        var g = self.mu.lock();
        defer g.deinit();
        return self.asked.items.len == 0;
    }

    fn gone(self: *Link) bool {
        var g = self.mu.lock();
        defer g.deinit();
        return self.ended;
    }

    // 关掉它的输入（它答完就退），等读的线程、等它。patience：过了这么久还不退就结束它，null 是一直等
    fn close(self: *Link, patience: ?time.Duration) u8 {
        const blk = io.blocking();
        self.mu.with_lock(|| => { self.closing = true; });
        if (self.child.stdin) |f| {
            blk.close(f);
            self.child.stdin = null;
        }
        var ended: ?u32 = null;
        if (patience) |most| {
            const from = time.Instant.now();
            while (ended == null) {
                ended = self.child.try_wait();
                if (ended != null) break;
                if (from.elapsed().ns >= most.ns) {
                    self.child.kill(blk);
                    break;
                }
                thread.sleep(time.Duration.from_ms(5));
            }
        }
        if (self.pump) |*t| t.join();
        blk.close(self.child.stdout.!);
        const code = ended ?? self.child.wait(blk);
        self.input.deinit();
        self.asked.deinit(self.r.a);
        if (self.saved) |x| mem.free(self.r.a, x);
        mem.destroy(self.r.a, self);
        return #trunc(u8, code);
    }
};

// 编译器是不是还是那一个
const Stamp = struct {
    size: u64 = 0,
    modified: i64 = 0,

    fn of(path: []const u8) Stamp {
        const s = fs.stat_path(path) catch return .{};
        return .{ .size = s.size, .modified = s.modified_ns };
    }

    pub fn operator==(x: Stamp, y: Stamp) bool {
        return x.size == y.size and x.modified == y.modified;
    }
};

// 一条一条地读：mcp 一行一条，lsp 前面带 Content-Length。给出的到下次读之前有效
const Input = struct {
    a: mem.Allocator,
    kind: Kind,
    buf: RawList(u8) = .{},
    used: usize = 0, // 给出去的到这里

    fn deinit(self: *Input) void {
        self.buf.deinit(self.a);
    }

    fn next(self: *Input, read: Fn([]u8) usize) ?[]const u8 {
        while (true) {
            if (self.take()) |text| return text;
            const rest = self.buf.items.len - self.used; // 没读完的挪到最前面
            if (self.used != 0) {
                mem.copy_forwards(self.buf.items[0..rest], self.buf.items[self.used..]);
                self.buf.truncate(rest);
                self.used = 0;
            }
            var chunk: [16384]u8 = undefined;
            const got = read(&chunk);
            if (got == 0) return null;
            self.buf.append_slice(self.a, chunk[0..got]);
        }
    }

    // 缓冲里已经齐了的下一条；不齐是 null
    fn take(self: *Input) ?[]const u8 {
        while (true) {
            const rest = self.buf.items[self.used..];
            if (self.kind == .mcp) {
                const n = rest.index_of("\n") ?? return null;
                self.used += n + 1;
                if (rest[0..n].trim().len == 0) continue;
                return rest[0..n];
            }
            const head = rest.index_of("\r\n\r\n") ?? return null;
            var len: usize = 0;
            for line in rest[0..head].lines() {
                const colon = line.index_of(":") ?? continue;
                if (ascii.eql_ignore_case(line[0..colon], "content-length"))
                    len = fmt.parse_int(usize, line[colon + 1 ..].trim(), 10) catch 0;
            }
            const from = head + 4;
            if (rest.len < from + len) return null;
            self.used += from + len;
            return rest[from .. from + len];
        }
    }
};

// ---------------------------------------------------------------- 只看最外层的 JSON：不引整个解析器（小客户端要小）

// 对象最外层叫 key 的那一项，原样的 JSON；没有、不是对象是 null
fn member(text: []const u8, key: []const u8) ?[]const u8 {
    var i = blank(text, 0);
    if (i >= text.len or text[i] != '{') return null;
    i = blank(text, i + 1);
    while (i < text.len and text[i] == '"') {
        const name_end = value_end(text, i);
        const name = text[i..name_end];
        i = blank(text, name_end);
        if (i >= text.len or text[i] != ':') return null;
        i = blank(text, i + 1);
        const end = value_end(text, i);
        if (unquote(name) == key) return text[i..end];
        i = blank(text, end);
        if (i >= text.len or text[i] != ',') return null;
        i = blank(text, i + 1);
    }
    return null;
}

fn blank(text: []const u8, at: usize) usize {
    var i = at;
    while (i < text.len and text[i] in .{ ' ', '\t', '\r', '\n' }) i += 1;
    return i;
}

fn value_end(text: []const u8, at: usize) usize {
    var depth: usize = 0;
    var i = at;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '"' => {
                i += 1;
                while (i < text.len and text[i] != '"') i += if (text[i] == '\\') 2 else 1;
                if (depth == 0) return #min(i + 1, text.len);
            },
            '{', '[' => depth += 1,
            '}', ']' => {
                if (depth == 0) return i;
                depth -= 1;
                if (depth == 0) return i + 1;
            },
            ',', ' ', '\t', '\r', '\n' => if (depth == 0) return i,
            else => {},
        }
    }
    return #min(i, text.len);
}

// JSON 数组里一项一项的，原样
const Elements = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Elements) ?[]const u8 {
        var i = blank(self.text, self.at);
        if (i >= self.text.len) return null;
        if (self.text[i] != (if (self.at == 0) '[' as u8 else ',')) return null;
        i = blank(self.text, i + 1);
        if (i >= self.text.len or self.text[i] == ']') return null;
        const end = value_end(self.text, i);
        self.at = end;
        return self.text[i..end];
    }
};

fn unquote(text: []const u8) []const u8 {
    return if (text.len >= 2 and text[0] == '"') text[1 .. text.len - 1] else text;
}

test "转接：只看最外层的一项" {
    const line = "{ \"params\": {\"id\": 9, \"name\": \"a\\\"}\"}, \"id\":12,\"method\" : \"tools/call\"}";
    try #expect((member(line, "id") ?? "") == "12");
    try #expect(unquote(member(line, "method") ?? "") == "tools/call");
    try #expect((member(member(line, "params") ?? "", "id") ?? "") == "9");
    try #expect(unquote(member(member(line, "params") ?? "", "name") ?? "") == "a\\\"}");
    try #expect(member(line, "jsonrpc") == null);
    try #expect(member("[1]", "id") == null);
}

test "转接：数组的每一项、带长度的消息" {
    var it = Elements{ .text = "[{\"a\":[1,2]}, \"x,y\" ,3]" };
    try #expect((it.next() ?? "") == "{\"a\":[1,2]}");
    try #expect((it.next() ?? "") == "\"x,y\"");
    try #expect((it.next() ?? "") == "3");
    try #expect(it.next() == null);
    var none = Elements{ .text = "[]" };
    try #expect(none.next() == null);
    var input = Input{ .a = testing.allocator(), .kind = .lsp };
    defer input.deinit();
    const text = "Content-Length: 2\r\n\r\n{}content-length: 3\r\nX: y\r\n\r\n[1]";
    var at: usize = 0;
    const read: Fn([]u8) usize = |chunk| => { // 一次给一个字节
        if (at == text.len) return 0;
        chunk[0] = text[at];
        at += 1;
        return 1;
    };
    try #expect((input.next(read) ?? "") == "{}");
    try #expect((input.next(read) ?? "") == "[1]");
    try #expect(input.next(read) == null);
}
