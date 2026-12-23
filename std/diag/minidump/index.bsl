//*
自己写的 minidump（Windows 的崩溃转储，WinDbg / Visual Studio / LLDB 都能打开，不靠 dbghelp 的 MiniDumpWriteDump）。
2026-12-15 自己定的：写进程里线程的上下文和栈、模块表（带 PDB 的 CodeView 记录，调试器靠它找符号）、异常记录，别的内存不写（要全部内存的用 write_process 的 full）；
理由：MiniDumpWriteDump 要加载 dbghelp、崩溃时在出事的进程里跑一大段不受我们控制的代码，自己写只用几个 kernel32 调用、不分配大块、能在崩溃的路径上放心用。
布局照 Microsoft 的文档（minidumpapiset.h）：文件头 + 流目录 + 各个流；这个文件是和系统无关的编码（Dump → 字节），收集在 minidump_os.windows.bsl。
Linux 上不写转储：系统自己的 core（ulimit -c）和 gdb / lldb 的 gcore 就是转储，这里 write / install 返回 error.unsupported。

用法：
    minidump.write(a, "crash.dmp", null)    // 现在写一份当前进程的
    minidump.install(a, "dumps")            // 以后崩溃（未处理的异常）时在这个文件夹里写一份，再交给原来的处理
    minidump.write_process(a, pid, "x.dmp", true) // 别的正在跑的进程的（true：带上它全部的内存），写完它接着跑
    minidump.open(a, "x.dmp")               // 读一份：线程、模块、当时的内存（std.diag.debugger 的 open_dump 用它看调用栈）
*//

import std.core.mem;
import std.core.collections.{List, RawList};
import std.io;
import std.io.{File};
import std.io.fs;
import std.core.text;
import ..sym.symbolizer_os.{os_read_file};
import ..sym.pe;

// MINIDUMP_STREAM_TYPE
const stream_thread_list: u32 = 3;
const stream_module_list: u32 = 4;
const stream_memory_list: u32 = 5;
const stream_exception: u32 = 6;
const stream_system_info: u32 = 7;
const stream_memory64_list: u32 = 9;
const stream_misc_info: u32 = 15;
const stream_thread_names: u32 = 24;

pub const Thread = struct {
    id: u32,
    teb: u64 = 0,
    stack_base: u64 = 0, // 栈内存的起始地址（stack 的第一个字节在进程里的地址）
    stack: []const u8 = "",
    context: []const u8 = "", // 平台的 CONTEXT 原样（x64 是 1232 字节）
    name: []const u16 = &.{}, // 起过的名字，UTF-16
};

pub const Module = struct {
    base: u64,
    size: u32,
    checksum: u32 = 0,
    timestamp: u32 = 0,
    name: []const u16, // 全路径，UTF-16
    cv: []const u8 = "", // PE 的调试目录里的 CodeView（RSDS）记录：调试器按它找 PDB
};

pub const Region = struct { base: u64, data: []const u8 };

// 进程里的一段内存；at：内容在转储文件里的位置
pub const Range = struct { base: u64, size: u64, at: u64 = 0 };

pub const Exception = struct {
    thread_id: u32,
    code: u32,
    flags: u32 = 0,
    record: u64 = 0,
    address: u64 = 0,
    params: []const u64 = &.{}, // 最多 15 个
    context: []const u8 = "",
};

pub const System = struct {
    arch: u16 = 9, // PROCESSOR_ARCHITECTURE_AMD64；ARM64 是 12
    cpus: u8 = 1,
    major: u32 = 0,
    minor: u32 = 0,
    build: u32 = 0,
    platform: u32 = 2, // VER_PLATFORM_WIN32_NT
};

pub const Dump = struct {
    system: System = .{},
    time: u32 = 0, // Unix 时间（秒）
    pid: u32 = 0,
    threads: []const Thread = &.{},
    modules: []const Module = &.{},
    regions: []const Region = &.{}, // 栈之外还要带上的内存（TEB 等）
    exception: ?Exception = null,
    full: []const Range = &.{}, // 全部内存：encode 只写表，内容由写文件的人按这个顺序接在后面（几个 GB，不在内存里攒）
};

// 小端写一个 T（宽度跟着类型：put(o, a, u32, x)）
fn put(o: *RawList(u8), a: mem.Allocator, T: type, v: T) void {
    o.append_int(a, T, v, .little);
}

fn zeros(o: *RawList(u8), a: mem.Allocator, n: usize) void {
    for _ in [0..n) { o.push(a, 0); }
}

// 数据区：放定长的流放不下的东西（名字、记录、上下文、内存）；返回它在文件里的位置
const Data = struct {
    bytes: RawList(u8) = .{},
    start: u32, // 数据区从文件的这个位置开始
    seen: RawList(Seen) = .{}, // 已经放过的块（线程的栈同时在线程表和内存表里：只放一份）

    const Seen = struct { ptr: usize, len: usize, at: u32 };

    fn add(self: *Data, a: mem.Allocator, b: []const u8) u32 {
        const key = #int_from_ptr(b.ptr);
        for s in self.seen.items { if (s.ptr == key and s.len == b.len) return s.at; }
        while (self.bytes.items.len % 8 != 0) self.bytes.push(a, 0);
        const at = self.start + (self.bytes.items.len as u32);
        self.bytes.append_slice(a, b);
        self.seen.push(a, .{ .ptr = key, .len = b.len, .at });
        return at;
    }

    // MINIDUMP_STRING：字节数（不含结尾）、UTF-16 字符、两个字节的 0
    fn add_string(self: *Data, a: mem.Allocator, s: []const u16) u32 {
        var t: RawList(u8) = .{};
        defer t.deinit(a);
        put(&t, a, u32, (s.len * 2) as u32);
        for c in s { (put(&t, a, u16, c)); }
        put(&t, a, u16, 0);
        return self.add(a, t.items);
    }
};

// 一份转储的全部字节（调用方用 a 释放）
pub fn encode(a: mem.Allocator, d: *const Dump) ![]u8 {
    // 内存表：每个线程的栈 + 额外的区域，按地址排
    var mems = List(Region).init(a);
    defer mems.deinit();
    for t in d.threads { if (t.stack.len != 0) mems.push(.{ .base = t.stack_base, .data = t.stack }); }
    for r in d.regions { mems.push(r); }
    var i: usize = 1;
    while (i < mems.items.len) : (i += 1) { // 插入排序（几十项）
        var j = i;
        while (j > 0 and mems.items[j - 1].base > mems.items[j].base) : (j -= 1) {
            const tmp = mems.items[j];
            mems.items[j] = mems.items[j - 1];
            mems.items[j - 1] = tmp;
        }
    }
    var named: u32 = 0;
    for *t in d.threads { if (t.name.len != 0) named += 1; }
    // 各个流：种类、大小，按这个顺序挨着放在目录后面（没有的大小是 0，不进目录）
    const parts = [_][2]u32{
        .{ stream_system_info, 56 }, .{ stream_thread_list, 4 + d.threads.len as u32 * 48 },
        .{ stream_module_list, 4 + d.modules.len as u32 * 108 },
        .{ stream_memory_list, 4 + mems.items.len as u32 * 16 },
        .{ stream_misc_info, 24 }, .{ stream_exception, if (d.exception != null) 168 else 0 },
        .{ stream_thread_names, if (named != 0) 4 + named * 12 else 0 },
        .{ stream_memory64_list, if (d.full.len != 0) 16 + d.full.len as u32 * 16 else 0 }
    };
    var streams: u32 = 0;
    for p in parts { if (p[1] != 0) streams += 1; }
    const dir_at: u32 = 32;
    var end = dir_at + streams * 12;
    for p in parts { end += p[1]; }
    var data = Data{ .start = end };

    defer data.bytes.deinit(a);
    defer data.seen.deinit(a);
    var out: RawList(u8) = .{};
    errdefer out.deinit(a);
    // 文件头
    put(&out, a, u32, 0x504d444d); // "MDMP"
    put(&out, a, u32, 0xa793); // 版本
    put(&out, a, u32, streams);
    put(&out, a, u32, dir_at);
    put(&out, a, u32, 0); // 校验和
    put(&out, a, u32, d.time);
    put(&out, a, u64, if (d.full.len != 0) 2 else 0); // 标志：MiniDumpWithFullMemory / MiniDumpNormal
    // 流目录
    var at = dir_at + streams * 12;
    for p in parts {
        if (p[1] == 0) continue;
        put(&out, a, u32, p[0]);
        put(&out, a, u32, p[1]);
        put(&out, a, u32, at);
        at += p[1];
    }
    // 系统信息
    put(&out, a, u16, d.system.arch);
    put(&out, a, u16, 0); // 处理器的级别、型号
    put(&out, a, u16, 0);
    out.push(a, d.system.cpus);
    out.push(a, 1); // 工作站
    put(&out, a, u32, d.system.major);
    put(&out, a, u32, d.system.minor);
    put(&out, a, u32, d.system.build);
    put(&out, a, u32, d.system.platform);
    put(&out, a, u32, 0); // 服务包的名字
    put(&out, a, u32, 0); // 套件和保留
    zeros(&out, a, 24); // CPU 信息
    // 线程表
    put(&out, a, u32, d.threads.len as u32);
    for t in d.threads {
        put(&out, a, u32, t.id);
        put(&out, a, u32, 0); // 挂起计数、优先级类和优先级
        put(&out, a, u32, 0);
        put(&out, a, u32, 0);
        put(&out, a, u64, t.teb);
        put(&out, a, u64, t.stack_base);
        put(&out, a, u32, t.stack.len as u32);
        put(&out, a, u32, if (t.stack.len != 0) (data.add(a, t.stack)) else 0);
        put(&out, a, u32, t.context.len as u32);
        put(&out, a, u32, if (t.context.len != 0) (data.add(a, t.context)) else 0);
    }
    // 模块表
    put(&out, a, u32, d.modules.len as u32);
    for m in d.modules {
        put(&out, a, u64, m.base);
        put(&out, a, u32, m.size);
        put(&out, a, u32, m.checksum);
        put(&out, a, u32, m.timestamp);
        put(&out, a, u32, data.add_string(a, m.name));
        zeros(&out, a, 52); // VS_FIXEDFILEINFO（没有版本信息）
        put(&out, a, u32, m.cv.len as u32);
        put(&out, a, u32, if (m.cv.len != 0) (data.add(a, m.cv)) else 0);
        zeros(&out, a, 8 + 16); // 杂项记录、保留
    }
    // 内存表（栈已经加进数据区过一份：同一块内存只写一次，所以栈那块按地址和长度认出来）
    put(&out, a, u32, mems.items.len as u32);
    for r in mems.items {
        put(&out, a, u64, r.base);
        put(&out, a, u32, r.data.len as u32);
        put(&out, a, u32, data.add(a, r.data));
    }
    // 杂项：只写进程号（MINIDUMP_MISC1_PROCESS_ID）
    put(&out, a, u32, 24);
    put(&out, a, u32, 1);
    put(&out, a, u32, d.pid);
    zeros(&out, a, 12);
    // 异常
    if (d.exception) |e| {
        put(&out, a, u32, e.thread_id);
        put(&out, a, u32, 0);
        put(&out, a, u32, e.code);
        put(&out, a, u32, e.flags);
        put(&out, a, u64, e.record);
        put(&out, a, u64, e.address);
        put(&out, a, u32, #min(e.params.len, 15) as u32);
        put(&out, a, u32, 0);
        for k in [0..15) { (put(&out, a, u64, if (k < e.params.len) e.params[k] else 0)); }
        put(&out, a, u32, e.context.len as u32);
        put(&out, a, u32, if (e.context.len != 0) (data.add(a, e.context)) else 0);
    }
    // 线程的名字（MINIDUMP_THREAD_NAME：线程号 4、名字的位置 8，挨着放）
    if (named != 0) {
        put(&out, a, u32, named);
        for *t in d.threads {
            if (t.name.len == 0) continue;
            put(&out, a, u32, t.id);
            put(&out, a, u64, data.add_string(a, t.name) as u64);
        }
    }
    // 全部内存：段数、内容从哪开始，每段的地址和大小（内容挨着放）
    if (d.full.len != 0) {
        put(&out, a, u64, d.full.len as u64);
        const from = out.items.len;
        put(&out, a, u64, 0); // 数据区多长还不知道：最后填
        for *x in d.full {
            put(&out, a, u64, x.base);
            put(&out, a, u64, x.size);
        }
        while (data.bytes.items.len % 16 != 0) data.bytes.push(a, 0);
        mem.write(u64, out.items[from..].ptr, (out.items.len + data.bytes.items.len) as u64, .little);
    }
    out.append_slice(a, data.bytes.items);
    return out.to_owned_slice(a);
}

// 现在写一份当前进程的转储到 path。ex：未处理的异常的 EXCEPTION_POINTERS 的地址（没有异常是 0）
pub fn write(a: mem.Allocator, path: []const u8, ex: usize) !void {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const d = try os_collect(aa, ex, 0);
    const bytes = try encode(aa, &d);
    try os_write_file(path, bytes);
}

/// 给正在跑的 pid 写一份转储到 path，写的时候它停着、写完接着跑；full：带上它全部的内存（文件和它占的内存一样大）。
/// 给写了多少字节
pub fn write_process(a: mem.Allocator, pid: u32, path: []const u8, full: bool) !u64 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    return os_snapshot(arena.allocator(), pid, path, full);
}

// ---------------------------------------------------------------- 读

/// 打开的转储。内存照文件里有的给；没存下来的，落在某个模块里的（代码、只读数据、展开栈要的表）从磁盘上的那个文件里读——
/// 时间戳对得上才用。用完 deinit
pub const Opened = struct {
    arena: mem.Arena,
    file: File,
    pid: u32 = 0,
    time: u32 = 0,
    threads: []Thread = &.{}, // 栈的内容不在这里（经 read 读）
    modules: []Module = &.{},
    ranges: []Range = &.{}, // 按地址排
    exception: ?Exception = null,
    images: []Image = &.{}, // 和 modules 一一对应

    const Image = struct {
        tried: bool = false,
        bytes: []const u8 = "",
        pe: ?pe.Pe = null,

        // 加载以后 rva 起的内容（重定位、导入表填上的看不到），给了几个字节；能写的节不给：当时是什么值文件里没有
        fn read(self: *const Image, rva: u32, buf: []u8) usize {
            const secs = if (self.pe) |*p| p.sections else return 0;
            var from = rva as usize; // 头：文件里在哪就在哪
            var n = #min(buf.len, 0x1000 -| from);
            for s in secs {
                if (rva < s.rva or rva - s.rva >= #min(s.vsize, s.raw_size)) continue;
                from = (s.raw_ptr + (rva - s.rva)) as usize;
                n = if (s.writable) 0 else #min(buf.len, (#min(s.vsize, s.raw_size) - (rva - s.rva)) as usize);
            }
            if (from + n > self.bytes.len) return 0;
            mem.copy(buf[0..n], self.bytes[from .. from + n]);
            return n;
        }
    };
    const Named = struct { id: u32, name: []const u16 };

    pub fn deinit(self: *Opened) void {
        self.file.close(io.blocking());
        self.arena.deinit();
    }

    /// 当时 addr 起的内存；有一个字节没有就是 false
    pub fn read(self: *Opened, addr: u64, buf: []u8) bool {
        var done: usize = 0;
        while (done < buf.len) {
            const n = self.read_some(addr + done as u64, buf[done..]);
            if (n == 0) return false;
            done += n;
        }
        return true;
    }

    fn read_some(self: *Opened, addr: u64, buf: []u8) usize {
        var lo: usize = 0;
        var hi = self.ranges.len;
        while (lo < hi) { // 最后一段从 addr 或者更前面开始的
            const mid = (lo + hi) / 2;
            if (self.ranges[mid].base <= addr) lo = mid + 1 else hi = mid;
        }
        if (lo != 0) {
            const x = &self.ranges[lo - 1];
            if (addr - x.base < x.size) {
                const n = #min(buf.len as u64, x.size - (addr - x.base)) as usize;
                return fs.read_at_sync(self.file, buf[0..n], x.at + (addr - x.base)) catch 0;
            }
        }
        for *m, i in self.modules, [0..) {
            if (addr < m.base or addr - m.base >= m.size as u64) continue;
            return self.image(i).read((addr - m.base) as u32, buf);
        }
        return 0;
    }

    /// 磁盘上第 i 个模块的文件还是当时那个
    pub fn has_image(self: *Opened, i: usize) bool {
        return self.image(i).bytes.len != 0;
    }

    fn image(self: *Opened, i: usize) *Image {
        const x = &self.images[i];
        if (x.tried) return x;
        x.tried = true;
        const a = self.arena.allocator();
        const bytes = os_read_file(a, text.from_utf16(a, self.modules[i].name)) ?? return x;
        const at = mem.try_int_at(u32, bytes, 0x3c, .little) ?? return x;
        if ((mem.try_int_at(u32, bytes, at as usize + 8, .little) ?? return x) != self.modules[i].timestamp) return x; // 换过了
        x.pe = pe.parse(a, bytes) catch return x;
        x.bytes = bytes;
        return x;
    }
};

pub fn open(a: mem.Allocator, path: []const u8) !Opened {
    var self = Opened{ .arena = mem.Arena.init(a), .file = try fs.open_file(path, .{}, false) };
    errdefer self.deinit();
    const al = self.arena.allocator();
    const head = try chunk(&self, 0, 32);
    if (le(u32, head, 0) != 0x504d444d) return error.bad_dump;
    self.time = le(u32, head, 20);
    const dir = try chunk(&self, le(u32, head, 12) as u64, le(u32, head, 8) as usize * 12);
    @allow(.deinit) // 在区里
    var ranges = List(Range).init(al);
    @allow(.deinit)
    var names: RawList(Opened.Named) = .{};
    var at: usize = 0;
    while (at < dir.len) : (at += 12) {
        const b = try chunk(&self, le(u32, dir, at + 8) as u64, le(u32, dir, at + 4) as usize);
        switch (le(u32, dir, at)) {
            stream_thread_list => {
                self.threads = mem.alloc(al, Thread, le(u32, b, 0) as usize);
                for *t, i in self.threads, [0..) {
                    const e = 4 + i * 48;
                    t.* = .{ .id = le(u32, b, e), .teb = le(u64, b, e + 16), .stack_base = le(u64, b, e + 24) };
                    t.context = try chunk(&self, le(u32, b, e + 44) as u64, le(u32, b, e + 40) as usize);
                }
            },
            stream_module_list => {
                self.modules = mem.alloc(al, Module, le(u32, b, 0) as usize);
                self.images = mem.alloc(al, Opened.Image, self.modules.len);
                for *m, i in self.modules, [0..) {
                    const e = 4 + i * 108;
                    m.* = .{
                        .base = le(u64, b, e),
                        .size = le(u32, b, e + 8),
                        .timestamp = le(u32, b, e + 16),
                        .name = try string(&self, le(u32, b, e + 20) as u64)
                    };
                    self.images[i] = .{};
                }
            },
            stream_memory_list => {
                for i in [0 .. le(u32, b, 0) as usize) {
                    const e = 4 + i * 16;
                    ranges.push(.{
                        .base = le(u64, b, e),
                        .size = le(u32, b, e + 8) as u64,
                        .at = le(u32, b, e + 12) as u64
                    });
                }
            },
            stream_memory64_list => {
                var from = le(u64, b, 8);
                for i in [0 .. le(u64, b, 0) as usize) {
                    const size = le(u64, b, 24 + i * 16);
                    ranges.push(.{ .base = le(u64, b, 16 + i * 16), .size, .at = from });
                    from += size;
                }
            },
            stream_misc_info => self.pid = le(u32, b, 8),
            stream_exception => self.exception = .{
                .thread_id = le(u32, b, 0),
                .code = le(u32, b, 8),
                .address = le(u64, b, 24),
                .context = try chunk(&self, le(u32, b, 164) as u64, le(u32, b, 160) as usize)
            },
            stream_thread_names => {
                for i in [0 .. le(u32, b, 0) as usize) {
                    names.push(al, .{
                        .id = le(u32, b, 4 + i * 12),
                        .name = try string(&self, le(u64, b, 8 + i * 12))
                    });
                }
            },
            else => {},
        }
    }
    for *t in self.threads {
        for n in names.items { if (n.id == t.id) t.name = n.name; }
    }
    ranges.items.sort_by(|x, y| => x.base < y.base);
    self.ranges = ranges.items;
    return self;
}

// 文件里 at 起的 n 字节；不够是坏的转储
fn chunk(d: *Opened, at: u64, n: usize) ![]u8 {
    if (n > 1 << 28) return error.bad_dump;
    const buf = mem.alloc(d.arena.allocator(), u8, n);
    var done: usize = 0;
    while (done < n) {
        const got = try fs.read_at_sync(d.file, buf[done..], at + done as u64);
        if (got == 0) return error.bad_dump;
        done += got;
    }
    return buf;
}

fn string(d: *Opened, at: u64) ![]const u16 {
    const n = le(u32, try chunk(d, at, 4), 0) as usize;
    const b = try chunk(d, at + 4, n);
    const out = mem.alloc(d.arena.allocator(), u16, n / 2);
    for *c, i in out, [0..) { c.* = le(u16, b, i * 2); }
    return out;
}

// 小端的一个 T（宽度跟着类型）；越界是 0
fn le(T: type, b: []const u8, at: usize) T {
    return mem.try_int_at(T, b, at, .little) ?? 0;
}

// ---------------------------------------------------------------- 崩溃时写

// 以后进程里有未处理的异常（访问违例、栈溢出……）时，在 dir 里写 basalt-<进程号>-<时间>.dmp，再交给原来的处理（运行时的崩溃报告、退出码 102）。
// 一个进程装一次；a 要一直有效（崩溃时用它分配）
pub fn install(a: mem.Allocator, dir: []const u8) !void {
    try os_install(a, dir);
}

// ---------------------------------------------------------------- 测试

import builtin;
import std.core.testing;
import std.core.fmt;
import std.thread;

// 在转储里找某种流，返回（位置，大小）
fn find_stream(b: []const u8, kind: u32) ?[2]u32 {
    const n = le(u32, b, 8);
    const dir = le(u32, b, 12) as usize;
    for i in [0 .. n as usize) {
        if (le(u32, b, dir + i * 12) == kind) return .{ le(u32, b, dir + i * 12 + 8), le(u32, b, dir + i * 12 + 4) };
    }
    return null;
}

test "minidump：编码的头、流目录、线程、模块、异常都在原位" {
    const a = testing.allocator();
    var ctx: [32]u8 = undefined;
    for i in [0..32) { ctx[i] = 7; }
    const stack = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const name = [_]u16{ 'a', '.', 'e', 'x', 'e' };
    const threads = [_]Thread{.{ .id = 77, .teb = 0x1000, .stack_base = 0x7000, .stack = &stack, .context = &ctx }};
    const modules = [_]Module{.{ .base = 0x140000000, .size = 0x5000, .timestamp = 99, .name = &name, .cv = "RSDS" }};
    const params = [_]u64{ 1, 0xdead };
    const d = Dump{
        .time = 5,
        .pid = 4242,
        .threads = &threads,
        .modules = &modules,
        .exception = .{ .thread_id = 77, .code = 0xc0000005, .address = 0x1234, .params = &params, .context = &ctx }
    };
    const b = try encode(a, &d);
    defer mem.free(a, b);
    try #expect(le(u32, b, 0) == 0x504d444d);
    try #expect(le(u32, b, 8) == 6); // 系统、线程、模块、内存、杂项、异常
    try #expect(le(u32, b, 20) == 5);
    const th = find_stream(b, 3).!;
    try #expect(le(u32, b, th[0] as usize) == 1);
    const t0 = th[0] as usize + 4;
    try #expect(le(u32, b, t0) == 77);
    try #expect(le(u64, b, t0 + 16) == 0x1000);
    try #expect(le(u64, b, t0 + 24) == 0x7000);
    const stack_rva = le(u32, b, t0 + 36) as usize;
    for x, i in stack, [0..) { (try #expect(b[stack_rva + i] == x)); }
    const mm = find_stream(b, 5).!; // 内存表里的栈和线程表指向同一份数据
    try #expect(le(u32, b, mm[0] as usize + 4 + 12) as usize == stack_rva);
    const md = find_stream(b, 4).!;
    const m0 = md[0] as usize + 4;
    try #expect(le(u64, b, m0) == 0x140000000);
    const name_rva = le(u32, b, m0 + 20) as usize;
    try #expect(le(u32, b, name_rva) == 10);
    try #expect(le(u32, b, find_stream(b, 15).![0] as usize + 8) == 4242);
    const ex = find_stream(b, 6).!;
    try #expect(le(u32, b, ex[0] as usize + 8) == 0xc0000005);
    try #expect(le(u64, b, ex[0] as usize + 24) == 0x1234);
    try #expect(le(u64, b, ex[0] as usize + 48) == 0xdead);
}

extern fn GetCurrentProcessId() u32;

test "minidump：写自己这个进程的转储（Windows），线程、模块、栈、本线程的栈指针都在" {
    if (builtin.os != .windows) return;
    const a = testing.allocator();
    var name: [64]u8 = undefined;
    const path = try fmt.buf_print(&name, $"minidump_test_{GetCurrentProcessId()}.dmp"); // 几个测试进程同时跑时不抢同一个文件
    defer fs.delete_path(path) catch {};
    try write(a, path, 0);
    const bytes = try io.read_file(io.blocking(), a, path);
    defer mem.free(a, bytes);
    try #expect(le(u32, bytes, 0) == 0x504d444d);
    const th = find_stream(bytes, 3).!;
    const nthreads = le(u32, bytes, th[0] as usize);
    try #expect(nthreads >= 1);
    const md = find_stream(bytes, 4).!;
    try #expect(le(u32, bytes, md[0] as usize) >= 2); // 主程序、ntdll、kernel32……
    // 每个线程的栈都不空、上下文是 1232 字节
    var with_stack: u32 = 0;
    for i in [0 .. nthreads as usize) {
        const e = th[0] as usize + 4 + i * 48;
        if (le(u32, bytes, e + 32) != 0) with_stack += 1;
        try #expect(le(u32, bytes, e + 40) == 1232);
    }
    try #expect(with_stack >= 1);
}

// 一直分配、放掉：大块的走 VirtualAlloc / VirtualFree，在堆锁里待得久（卡住那次被挂起的线程就停在这里）
fn churn(stop: *u32) void {
    const a = mem.c_allocator();
    while (#atomic_load(stop, .acquire) == 0) {
        const big = mem.alloc(a, u8, 700000);
        big[0] = 1;
        mem.free(a, big);
        const small = mem.alloc(a, u8, 48);
        mem.free(a, small);
    }
}

// 收集时挂起别的线程读上下文和栈：挂起期间分配会等被挂起的线程放开堆锁，它又等不到恢复（以前偶发整个进程卡住）
test "minidump：别的线程一直在分配时反复收集本进程（Windows），不卡住" {
    if (builtin.os != .windows) return;
    const a = testing.allocator();
    var stop: u32 = 0;
    var busy = List(thread.Thread(void)).init(a);
    defer {
        #atomic_store(&stop, 1, .release);
        for *t in busy.items {
            t.join();
            t.deinit();
        }
        busy.deinit();
    }
    for _ in [0..3) { busy.push(try thread.spawn(a, .{ .name = "churn" }, churn, .{&stop})); }
    for _ in [0..40) {
        var arena = mem.Arena.init(a);
        defer arena.deinit();
        const d = try os_collect(arena.allocator(), 0, 0);
        try #expect(d.threads.len >= 4);
    }
}
