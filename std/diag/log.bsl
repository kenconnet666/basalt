//*
日志（std.md 第 5 节）：分级，写到标准错误，一行一条；低于 log.level 的连插值的洞都不算。

    log.info($"载入 {path}");
    log.with(.{ .path = path, .bytes = n }).warn($"太大了");   // 带字段：warn: 太大了 path="a.bsl" bytes=12（值按 JSON 写）
    const net = log.scoped("net");                                // 带模块名：info(net): …
    net.debug($"连上 {addr}");

- 一行先攒在栈上的缓冲里（满了才分几次写），整行在锁里写出去：几个线程同时写不会交错
- release 档里 debug 编译期就去掉（连洞都不生成）；别的级别看运行时的 log.level，模块可以单独设：log.set_scope_level("net", .debug)
- log.format = .json：一行一个 JSON 对象（{"level":"info","scope":"net","msg":"…",字段…}），给收日志的工具读
- C 那边经钩子 bs_log 写的也走这里（std.core.hooks），写成 级别(模块): 消息
--profile 时每一行也作为消息发给 Tracy（时间线上看得到；一行超过 1 KB 时只发最后放在缓冲里的那段）。
*//

import builtin;
import std.io;
import std.core.fmt;
import std.core.json;
import std.core.mem;
import std.thread.sync;
import std.core.prof;

pub const Level = enum(u8) { debug, info, warn, err };
pub const Format = enum { text, json };

// 低于它的不写
pub var level: Level = .info;
// 写成什么样
pub var format: Format = .text;
// 写到哪（null 是标准错误）；在锁里写
pub var output: ?io.Writer = null;

var lock: sync.Mutex = .{};

// 按模块单独设的级别（最多 16 个；在起线程以前设，读的时候不加锁）
const ScopeLevel = struct { name: []const u8, level: Level };
var scope_levels: [16]ScopeLevel = undefined;
var scope_count: usize = 0;

// 模块 name（scoped 的名字）用 lv，不管 log.level；同一个模块再设是改
pub fn set_scope_level(name: []const u8, lv: Level) void {
    for (scope_levels[0..scope_count]) |*s| {
        if (s.name == name) {
            s.level = lv;
            return;
        }
    }
    if (scope_count == scope_levels.len) return;
    scope_levels[scope_count] = .{ .name, .level = lv };
    scope_count += 1;
}

fn level_of(scope: ?[]const u8) Level {
    if (scope) |name| {
        for (scope_levels[0..scope_count]) |s| {
            if (s.name == name) return s.level;
        }
    }
    return level;
}

const NoFields = struct {};

// 带模块名、字段的日志（log.scoped、log.with 给出；with 是换成新的字段，模块名留着）
pub const Logger(F: type) = struct {
    scope: ?[]const u8,
    fields: F,

    pub fn with(self: Self, fields: $G) Logger(G) {
        return .{ .scope = self.scope, .fields = fields };
    }

    pub fn debug(self: Self, s: fmt.Interp) void {
        if (builtin.mode == .release) return;
        var e = Entry{};
        if (!e.begin(.debug, self.scope)) return;
        #write(e.writer(), s) catch {};
        e.finish(self.fields);
    }

    pub fn info(self: Self, s: fmt.Interp) void {
        var e = Entry{};
        if (!e.begin(.info, self.scope)) return;
        #write(e.writer(), s) catch {};
        e.finish(self.fields);
    }

    pub fn warn(self: Self, s: fmt.Interp) void {
        var e = Entry{};
        if (!e.begin(.warn, self.scope)) return;
        #write(e.writer(), s) catch {};
        e.finish(self.fields);
    }

    pub fn err(self: Self, s: fmt.Interp) void {
        var e = Entry{};
        if (!e.begin(.err, self.scope)) return;
        #write(e.writer(), s) catch {};
        e.finish(self.fields);
    }
};

pub fn scoped(name: []const u8) Logger(NoFields) {
    return .{ .scope = name, .fields = .{} };
}

pub fn with(fields: $F) Logger(F) {
    return .{ .scope = null, .fields = fields };
}

pub fn debug(s: fmt.Interp) void {
    if (builtin.mode == .release) return; // 编译期就知道：后面连洞都不生成
    var e = Entry{};
    if (!e.begin(.debug, null)) return;
    #write(e.writer(), s) catch {};
    e.finish(NoFields{});
}

pub fn info(s: fmt.Interp) void {
    var e = Entry{};
    if (!e.begin(.info, null)) return;
    #write(e.writer(), s) catch {};
    e.finish(NoFields{});
}

pub fn warn(s: fmt.Interp) void {
    var e = Entry{};
    if (!e.begin(.warn, null)) return;
    #write(e.writer(), s) catch {};
    e.finish(NoFields{});
}

pub fn err(s: fmt.Interp) void {
    var e = Entry{};
    if (!e.begin(.err, null)) return;
    #write(e.writer(), s) catch {};
    e.finish(NoFields{});
}

const names = [_][]const u8{ "debug", "info", "warn", "error" };

// 一条：begin 看级别、拿锁、写开头，调用的地方把消息写进 writer()（插值的洞在调用处展开，所以不能整个包进一个函数），finish 写字段、收尾、写出去、放锁
const Entry = struct {
    line: Line = .{},
    esc: Escaped = undefined,
    json: bool = false,

    fn begin(self: *Entry, lv: Level, scope: ?[]const u8) bool {
        if ((lv as u8) < (level_of(scope) as u8)) return false;
        lock.lock_raw();
        self.json = format == .json;
        const w = &self.line as io.Writer;
        if (self.json) {
            w.write("{\"level\":\"") catch {};
            w.write(names[lv as usize]) catch {};
            w.write("\"") catch {};
            if (scope) |sc| {
                w.write(",\"scope\":") catch {};
                json.write_string(w, sc) catch {};
            }
            w.write(",\"msg\":\"") catch {};
        } else {
            w.write(names[lv as usize]) catch {};
            if (scope) |sc| {
                w.write("(") catch {};
                w.write(sc) catch {};
                w.write(")") catch {};
            }
            w.write(": ") catch {};
        }
        return true;
    }

    // 消息往这里写（json 时转义）
    fn writer(self: *Entry) io.Writer {
        if (self.json) {
            self.esc = .{ .w = &self.line as io.Writer };
            return &self.esc as io.Writer;
        }
        return &self.line as io.Writer;
    }

    fn finish(self: *Entry, fields: $F) void {
        _ = fields; // 没有字段时下面的 反射循环 一遍都不展开
        const w = &self.line as io.Writer;
        if (self.json) w.write("\"") catch {};
        for (#fields(F)) |f| {
            if (self.json) {
                w.write(",") catch {};
                json.write_string(w, f.name) catch {};
                w.write(":") catch {};
            } else {
                w.write(" ") catch {};
                w.write(f.name) catch {};
                w.write("=") catch {};
            }
            json.write(w, #field(fields, f.name)) catch {};
        }
        if (self.json) w.write("}") catch {};
        if (builtin.profile) prof.message(self.line.buf[0..self.line.len]); // 换行以前：这一行也发给 Tracy（不开 --profile 时编译期就去掉）
        w.write("\n") catch {};
        self.line.emit();
        lock.unlock();
    }
};

fn sink() io.Writer {
    return output orelse io.stderr();
}

// 一行先攒在这里（满了才写出去：一行很长时分几次，都在锁里）
const Line = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,

    pub fn write(self: *Line, bytes: []const u8) io.Error!void {
        if (self.len + bytes.len > self.buf.len) {
            self.emit();
            if (bytes.len > self.buf.len) return sink().write(bytes);
        }
        mem.copy(self.buf[self.len..], bytes);
        self.len += bytes.len;
    }

    // 攒着的写给输出
    fn emit(self: *Line) void {
        if (self.len > 0) sink().write(self.buf[0..self.len]) catch {};
        self.len = 0;
    }

    // io.Writer 的 flush：攒着的写出去、再让输出 flush
    pub fn flush(self: *Line) io.Error!void {
        self.emit();
        return sink().flush();
    }
};

// 写进 JSON 字符串里的（引号、反斜杠、控制字符转义；不加两边的引号）
const Escaped = struct {
    w: io.Writer,

    pub fn write(self: *Escaped, bytes: []const u8) io.Error!void {
        var start: usize = 0;
        for (bytes, 0..) |c, i| {
            if (c != '"' and c != '\\' and c >= 0x20) continue;
            if (i > start) (self.w.write(bytes[start..i]) catch |cause| return cause);
            switch (c) {
                '"' => self.w.write("\\\"") catch |cause| return cause,
                '\\' => self.w.write("\\\\") catch |cause| return cause,
                '\n' => self.w.write("\\n") catch |cause| return cause,
                '\r' => self.w.write("\\r") catch |cause| return cause,
                '\t' => self.w.write("\\t") catch |cause| return cause,
                else => self.w.print($"\\u{c as u32:04x}") catch |cause| return cause,
            }
            start = i + 1;
        }
        if (start < bytes.len) (self.w.write(bytes[start..]) catch |cause| return cause);
    }
};

// C 的钩子 bs_log 用：一行 "级别(模块): 消息"（同 scoped 的，走同一把锁）
pub fn raw(lv: Level, module: ?[]const u8, msg: []const u8) void {
    var e = Entry{};
    if (!e.begin(lv, module)) return;
    e.writer().write(msg) catch {};
    e.finish(NoFields{});
}
