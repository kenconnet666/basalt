//*
读 C 头文件模块（load.CHeaders 的实现）：libclang 第一次用到时才载（几十 MB，不读 C 头文件的程序不付这个代价），
照 cimport 把头文件翻成 basalt 源码。工具链、sysroot 由驱动的 configure 找（第一次用到时）。
翻好的按请求（头文件、参数、去掉的前缀）、目标、工具链和编译器缓存在 cache_dir（toolchain.md 第 4 节的第一步）：
条目里记着 clang 读到的每个文件的大小和修改时间，都没变就直接用（同 ccache 的 direct mode），这次构建不载 libclang
*//
import std.core.mem;
import std.core.fmt;
import std.core.hash;
import std.core.collections.{List, RawList};
import std.io;
import std.io.process;
import std.core.testing;
import basalt.front.load;
import basalt.platform.target as platform;
import .clang;
import .cimport;
import .cdecl;

pub const Reader = struct {
    target: platform.Target,
    configure: *fn (*Reader, mem.Allocator) ?[]const u8, // 找工具链（root、clang_exe、flags）；找不到时给原因
    failure: ?[]const u8 = null,
    root: []const u8 = "", // 工具链的目录（libclang 在它下面）
    clang_exe: []const u8 = "",
    triple: []const u8,
    flags: []const []const u8 = &.{}, // 每次读头文件都加的（安卓：--sysroot= NDK 的 sysroot）
    cache_dir: []const u8 = "", // 翻好的缓存在这里（驱动给 basalt-out/cache/cimport）；空的不缓存
    stamp: []const u8 = "", // 编译器（换了翻法就不认旧的缓存）
    lib: ?clang.Api = null,
    configured: bool = false,
    tried: bool = false,
    // 这次构建读过的头文件（连 include 进来的）：“整个构建没变”的记录要盖住它们（driver/build/fresh.bsl）
    read: RawList([]const u8) = .{},

    // 找工具链（第一次用到时）；找不到时原因在 failure
    fn ready(self: *Reader, a: mem.Allocator) bool {
        if (!self.configured) {
            self.configured = true;
            self.failure = self.configure(self, a);
        }
        return self.failure == null;
    }

    pub fn api(self: *Reader, a: mem.Allocator) ?*const clang.Api {
        if (!self.ready(a)) return null;
        if (!self.tried) {
            self.tried = true;
            self.lib = clang.open(a, self.root);
        }
        if (self.lib) |*l| return l;
        return null;
    }

    // 交给装模块的（Program.c_headers）
    pub fn headers(self: *Reader) load.CHeaders {
        return .{ .ctx = self, .translate = translate };
    }
};

const no_libclang = "reading C headers needs libclang from the toolchain (tools/toolchain/toolchain.ps1 on Windows, tools/toolchain/toolchain.sh elsewhere)";

fn translate(ctx: *anyopaque, a: mem.Allocator, req: load.CRequest) load.CResult {
    const r = ctx as *Reader;
    // 常用声明子集自己读（cdecl.bsl：不要工具链、不载 libclang）；认不了的、BASALT_CIMPORT=libclang 时照旧 libclang
    // 有函数式的宏的，类型要 clang 才推得出（cmacro.bsl）：有工具链就让给它，没有就先跳过那些宏
    var macros = false;
    const plain = own(a, r, req, &macros);
    if (plain != null and !(macros and r.ready(a))) return plain;
    if (!r.ready(a)) return .{ .unavailable = true, .failure = r.failure ?? no_libclang };
    var flags = List([]const u8).init(a);
    flags.append_slice(r.flags);
    flags.append_slice(req.flags);
    const path = if (r.cache_dir.len != 0) entry_path(a, r, req, flags.items) else "";
    if (path.len != 0)
        if (lookup(a, path)) |hit| {
            r.read.append_slice(a, hit.deps);
            return .{
                .source = hit.source, .wrappers = hit.wrappers, .flags = flags.to_owned_slice(), .headers = hit.deps
            };
        };
    const lib_api = r.api(a) ?? return plain ?? .{ .unavailable = true, .failure = r.failure ?? no_libclang };
    const ci = cimport.import_module(a, lib_api, .{
        .clang_exe = r.clang_exe,
        .triple = r.triple,
        .headers = req.headers,
        .flags = flags.items,
        .strip_prefix = req.strip_prefix
    });
    if (path.len != 0 and ci.failure == null) store(a, r.cache_dir, path, ci);
    r.read.append_slice(a, ci.headers_read);
    return .{
        .source = ci.source, .wrappers = ci.wrappers, .flags = flags.to_owned_slice(), .failure = ci.failure,
        .headers = ci.headers_read
    };
}

fn own(a: mem.Allocator, r: *Reader, req: load.CRequest, macros: *bool) ?load.CResult {
    if (process.env_var(a, "BASALT_CIMPORT") catch null) |v| {
        if (v == "libclang") return null;
    }
    var flags = List([]const u8).init(a);
    flags.append_slice(r.flags);
    flags.append_slice(req.flags);
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const ci = cdecl.import_module(&arena, .{
        .triple = r.triple,
        .headers = req.headers,
        .flags = flags.items,
        .strip_prefix = req.strip_prefix
    }) catch {
        flags.deinit();
        return null;
    };
    macros.* = ci.macros;
    const from = r.read.items.len;
    for h in ci.headers_read { r.read.push(a, mem.dupe(a, u8, h)); }
    return .{
        .source = mem.dupe(a, u8, ci.source), .wrappers = "", .flags = flags.to_owned_slice(),
        .headers = mem.dupe(a, []const u8, r.read.items[from..])
    };
}

// ------------------------------------------------------------ 缓存

const magic = "basalt cimport 4\n";

// 条目的文件名：请求、目标、工具链、编译器的 Blake3（前 16 字节）
fn entry_path(a: mem.Allocator, r: *const Reader, req: load.CRequest, flags: []const []const u8) []const u8 {
    var key = List(u8).init(a);
    defer key.deinit();
    const parts = [_][]const u8{ magic, r.stamp, r.triple, r.root, r.clang_exe };
    for x in parts { field(&key, x); }
    for x in flags { field(&key, x); }
    key.push(1);
    for x in req.headers { field(&key, x); }
    key.push(2);
    for x in req.strip_prefix { field(&key, x); }
    const h = hash.blake3(key.items);
    var hex = List(u8).init(a);
    defer hex.deinit();
    for b in h[0..16] { hex.append_slice(fmt.alloc_print(a, $"{b:02x}")); }
    return fmt.alloc_print(a, $"{r.cache_dir}/{hex.items}.cimport");
}

// 键里的一段：长度 + 内容（不会因为拼在一起而撞）
fn field(key: *List(u8), s: []const u8) void {
    key.append_int(u32, s.len as u32, .little);
    key.append_slice(s);
}

const Hit = struct { source: []const u8, wrappers: []const u8, deps: []const []const u8 = &.{} };

// 条目：magic；读到的文件个数；每个“大小 修改时间 路径的长度 路径”一行；源码的长度一行、源码；包装的长度一行、包装
fn lookup(a: mem.Allocator, path: []const u8) ?Hit {
    const data = io.read_file(io.blocking(), a, path) catch return null;
    var c = Cursor{ .s = data };
    if (!c.literal(magic)) return null;
    const n = c.number() ?? return null;
    var deps = List([]const u8).init(a);
    for _ in [0..n) {
        const size = c.number() ?? return null;
        const mtime = c.signed() ?? return null;
        const len = c.number() ?? return null;
        const dep = c.take(len) ?? return null;
        if (!c.literal("\n")) return null;
        const st = io.blocking().stat(dep) catch return null;
        if (st.size != size or st.modified_ns != mtime) return null; // 头文件改过：重翻
        deps.push(dep);
    }
    const sl = c.number() ?? return null;
    const source = c.take(sl) ?? return null;
    const wl = c.number() ?? return null;
    const wrappers = c.take(wl) ?? return null;
    return .{ .source, .wrappers, .deps = deps.to_owned_slice() };
}

fn store(a: mem.Allocator, dir: []const u8, path: []const u8, ci: cimport.Import) void {
    var out = List(u8).init(a);
    defer out.deinit();
    out.append_slice(magic);
    var deps = RawList([]const u8){};
    defer deps.deinit(a);
    for d in ci.headers_read {
        if (!deps.items.contains(d)) deps.push(a, d);
    }
    out.append_slice(fmt.alloc_print(a, $"{deps.items.len}\n"));
    for d in deps.items {
        const st = io.blocking().stat(d) catch return; // 读到的文件没了：不缓存
        out.append_slice(fmt.alloc_print(a, $"{st.size} {st.modified_ns} {d.len} {d}\n"));
    }
    out.append_slice(fmt.alloc_print(a, $"{ci.source.len}\n"));
    out.append_slice(ci.source);
    out.append_slice(fmt.alloc_print(a, $"{ci.wrappers.len}\n"));
    out.append_slice(ci.wrappers);
    io.blocking().make_path(dir) catch return;
    io.write_file(io.blocking(), path, out.items) catch {};
}

// 读条目：数（后面跟一个空格或换行）、定长的一段
const Cursor = struct {
    s: []const u8,
    at: usize = 0,

    fn literal(self: *Cursor, x: []const u8) bool {
        if (self.at + x.len > self.s.len or self.s[self.at .. self.at + x.len] != x) return false;
        self.at += x.len;
        return true;
    }

    fn signed(self: *Cursor) ?i64 {
        const neg = self.at < self.s.len and self.s[self.at] == '-';
        if (neg) self.at += 1;
        const v = self.number() ?? return null;
        return if (neg) -(v as i64) else v as i64;
    }

    fn number(self: *Cursor) ?u64 {
        var v: u64 = 0;
        var digits: usize = 0;
        while (self.at < self.s.len and self.s[self.at] >= '0' and self.s[self.at] <= '9') {
            v = v * 10 + (self.s[self.at] - '0');
            self.at += 1;
            digits += 1;
        }
        if (digits == 0 or self.at >= self.s.len or (self.s[self.at] != ' ' and self.s[self.at] != '\n')) return null;
        self.at += 1;
        return v;
    }

    fn take(self: *Cursor, n: u64) ?[]const u8 {
        if (n > self.s.len - self.at) return null;
        const out = self.s[self.at .. self.at + n as usize];
        self.at += n as usize;
        return out;
    }
};

test "读 C 头文件的缓存：写进去读得回来；读到的头文件改了就不认" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-cimport-cache");
    defer tmp.deinit();
    const header = fmt.alloc_print(a, $"{tmp.path}/x.h");
    try io.write_file(io.blocking(), header, "int x;\n");
    var heads = [_][]const u8{header};
    const entry = fmt.alloc_print(a, $"{tmp.path}/cache/e.cimport");
    store(a, fmt.alloc_print(a, $"{tmp.path}/cache"), entry, .{
        .source = "pub const x = 1;\n",
        .wrappers = "int w;\n",
        .headers_read = &heads
    });
    const hit = lookup(a, entry) ?? return error.no_hit;
    try #expect(hit.source == "pub const x = 1;\n" and hit.wrappers == "int w;\n");
    try io.write_file(io.blocking(), header, "int x; int y;\n"); // 大小变了
    try #expect(lookup(a, entry) == null);
}
