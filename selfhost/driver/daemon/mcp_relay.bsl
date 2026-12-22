//*
basalt mcp 的转接（小客户端这头）：客户端（Claude Code 这些）连着 basalt.exe，basalt.exe 连着 basalt-core mcp，中间一行一行原样转。
MCP 客户端整个会话只起一次服务器，编译器重编以后它连着的还是旧的，新语法全报错——所以：
- 每来一个请求，看 basalt-core 换了没有（改的时间、大小）；换了、手上没有没答完的请求、也没开着调试会话，就起新的、
  把 initialize 重放一遍（回答吞掉，客户端已经有了），之后的请求都交给它。起不来（正在写、编坏了）接着用旧的，下次再试；
- basalt-core 自己崩了：没答完的请求回错误（别让客户端干等），下一个请求来时再起一个。
工具的列表客户端是开头问过一次就记着的：新加的工具、改了的参数要重连（/mcp）才看得到。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{RawList};
import std.io;
import std.io.fs;
import std.io.process;
import std.thread;
import std.thread.sync;

pub fn run(a: mem.Allocator, core: []const u8) u8 {
    var r = Relay{ .a, .core };
    defer r.deinit();
    if (!r.start()) {
        io.eprintln($"basalt: can't run {core}");
        return 1;
    }
    var input = Lines{ .a };
    defer input.deinit();
    while (input.next_stdin()) |line| r.request(line);
    return r.finish();
}

const Relay = struct {
    a: mem.Allocator,
    core: []const u8,
    now: ?*Link = null,
    stamp: Stamp = .{},
    hello: []u8 = &.{}, // initialize 那一行
    ready: []u8 = &.{}, // notifications/initialized 那一行
    debugging: bool = false, // 开着调试会话：它在旧的进程里，不换
    out: sync.Mutex = .{}, // 往客户端写的一次一行

    fn deinit(self: *Relay) void {
        mem.free(self.a, self.hello);
        mem.free(self.a, self.ready);
    }

    // 起一个 basalt-core，握过手的重放一遍；成了换下原来的
    fn start(self: *Relay) bool {
        const stamp = Stamp.of(self.core);
        const l = Link.open(self) ?? return false;
        if (self.hello.len != 0 and !l.greet(self.hello, self.ready)) {
            _ = l.close();
            return false;
        }
        l.pump = thread.spawn(self.a, .{ .name = "mcp-relay" }, Link.forward, .{l}) catch {
            _ = l.close();
            return false;
        };
        if (self.now) |old| _ = old.close();
        self.now = l;
        self.stamp = stamp;
        return true;
    }

    fn request(self: *Relay, line: []const u8) void {
        const id = member(line, "id");
        const method = unquote(member(line, "method") ?? "");
        if (self.now) |l| {
            const asks = id != null and method.len != 0;
            const changed = Stamp.of(self.core) != self.stamp;
            if (asks and (l.gone() or (changed and l.idle() and !self.debugging))) _ = self.start();
        }
        if (method == "initialize") self.keep(&self.hello, line);
        if (method == "notifications/initialized") self.keep(&self.ready, line);
        if (method == "tools/call") {
            const name = unquote(member(member(line, "params") ?? "", "name") ?? "");
            if (name == "debug_start") self.debugging = true;
            if (name == "debug_stop") self.debugging = false;
        }
        self.now.!.send(line, if (method.len != 0) id else null);
    }

    fn keep(self: *Relay, slot: *[]u8, line: []const u8) void {
        mem.free(self.a, slot.*);
        slot.* = mem.dupe(self.a, u8, line);
    }

    fn reply(self: *Relay, line: []const u8) void {
        var g = self.out.lock();
        defer g.deinit();
        io.stdout().write(line) catch {};
        io.stdout().write("\n") catch {};
        io.stdout().flush() catch {};
    }

    // 客户端关了：等它把手上的答完、退出
    fn finish(self: *Relay) u8 {
        return self.now.!.close();
    }
};

// 一个跑着的 basalt-core
const Link = struct {
    r: *Relay,
    child: io.Child,
    input: Lines,
    pump: ?thread.Thread(void) = null,
    mu: sync.Mutex = .{},
    asked: RawList([]u8) = .{}, // 没答完的请求的 id（原样的 JSON）
    ended: bool = false,

    fn open(r: *Relay) ?*Link {
        const child = process.spawn(io.blocking(), .{ .argv = &.{ r.core, "mcp" }, .stdin = .pipe, .stdout = .pipe })
            catch return null;
        const l = mem.create(r.a, Link);
        l.* = .{ .r, .child, .input = .{ .a = r.a } };
        return l;
    }

    fn write(self: *Link, line: []const u8) bool {
        const f = self.child.stdin.!;
        f.write_all(io.blocking(), line) catch return false;
        f.write_all(io.blocking(), "\n") catch return false;
        return true;
    }

    // 把开头那次握手重放一遍，回答不给客户端
    fn greet(self: *Link, hello: []const u8, ready: []const u8) bool {
        if (!self.write(hello)) return false;
        const answer = self.input.next(self.child.stdout.!) ?? return false;
        if (member(answer, "result") == null) return false;
        return ready.len == 0 or self.write(ready);
    }

    // 先记下 id 再写；已经没了的当场回错误
    fn send(self: *Link, line: []const u8, id: ?[]const u8) void {
        if (id) |x| {
            var g = self.mu.lock();
            defer g.deinit();
            if (self.ended) return self.fail(x);
            self.asked.push(self.r.a, mem.dupe(self.r.a, u8, x));
        }
        _ = self.write(line); // 写不进去：它没了，读的那头会给没答完的回错误
    }

    fn fail(self: *Link, id: []const u8) void {
        const text = fmt.alloc_print(
            self.r.a,
            $"{{\"jsonrpc\":\"2.0\",\"id\":{id},\"error\":{{\"code\":-32603,\"message\":\"basalt-core exited before answering; call again to restart it\"}}}}"
        );
        defer mem.free(self.r.a, text);
        self.r.reply(text);
    }

    // 读的线程：一行一行转给客户端，读到头是它退了
    fn forward(self: *Link) void {
        while (self.input.next(self.child.stdout.!)) |line| {
            if (member(line, "method") == null) {
                if (member(line, "id")) |id| self.answered(id);
            }
            self.r.reply(line);
        }
        var g = self.mu.lock();
        defer g.deinit();
        self.ended = true;
        for id in self.asked.items {
            self.fail(id);
            mem.free(self.r.a, id);
        }
        self.asked.clear();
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

    // 关掉它的输入（它答完就退），等读的线程、等它
    fn close(self: *Link) u8 {
        const blk = io.blocking();
        if (self.child.stdin) |f| {
            blk.close(f);
            self.child.stdin = null;
        }
        if (self.pump) |*t| t.join();
        blk.close(self.child.stdout.!);
        const code = self.child.wait(blk);
        self.input.deinit();
        self.asked.deinit(self.r.a);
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

// 按行读；给出的一行到下次读之前有效，不带换行
const Lines = struct {
    a: mem.Allocator,
    buf: RawList(u8) = .{},
    used: usize = 0, // 给出去的那行到这里

    fn deinit(self: *Lines) void {
        self.buf.deinit(self.a);
    }

    fn next(self: *Lines, f: io.File) ?[]const u8 {
        return self.line(|chunk| => f.read(io.blocking(), chunk) catch 0);
    }

    fn next_stdin(self: *Lines) ?[]const u8 {
        return self.line(|chunk| => io.stdin().read(chunk) catch 0);
    }

    fn line(self: *Lines, read: Fn([]u8) usize) ?[]const u8 {
        var from = self.used;
        while (true) {
            if (self.buf.items[from..].index_of("\n")) |n| {
                const text = self.buf.items[self.used .. from + n];
                self.used = from + n + 1;
                if (text.trim().len == 0) {
                    from = self.used;
                    continue;
                }
                return text;
            }
            const rest = self.buf.items.len - self.used; // 没读完的挪到最前面
            mem.copy_forwards(self.buf.items[0..rest], self.buf.items[self.used..]);
            self.buf.truncate(rest);
            self.used = 0;
            from = rest;
            var chunk: [16384]u8 = undefined;
            const got = read(&chunk);
            if (got == 0) return null;
            self.buf.append_slice(self.a, chunk[0..got]);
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
