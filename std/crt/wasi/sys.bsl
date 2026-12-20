//! 不链 C 库的 wasm32-wasi 程序的系统层（同 linux/sys.bsl、mem.bsl）：errno、堆（memory.grow 拿页，按大小分档的空闲链）、
//! 参数和环境变量、preopen 的目录（WASI 没有“当前目录”，路径都相对某个宿主给的目录：同 wasi-libc 的 preopens.c）。
//! WASI preview1 没有线程：这里都不加锁。

import std.core.mem;
import .wasi;
import .wasi.{Errno};

var errno_value: i32 = 0;

export fn __errno_location() *i32 {
    return &errno_value;
}

pub fn set_errno(e: i32) void {
    errno_value = e;
}

// WASI 的 errno 就是 C 的（wasi-libc 的 E* 同值）：失败时记下、给 -1
pub fn fail(e: Errno) i32 {
    errno_value = e as i32;
    return -1;
}

pub fn check(e: Errno) i32 {
    return if (e == 0) 0 else fail(e);
}

// ---------------------------------------------------------------- 堆
// 堆在 std.core.mem 的 wasm_heap.bsl（同裸的 wasm64-none 共用）：这里是 C 库的名字

pub export fn malloc(n: usize) ?[*]u8 {
    return mem.wasm_heap.heap_alloc(n);
}

pub export fn free(p: ?[*]u8) void {
    mem.wasm_heap.heap_free(p);
}

export fn calloc(count: usize, n: usize) ?[*]u8 {
    return mem.wasm_heap.heap_calloc(count, n);
}

export fn malloc_usable_size(p: ?[*]u8) usize {
    return if (p) |q| mem.wasm_heap.heap_usable(q) else 0;
}

export fn realloc(p: ?[*]u8, n: usize) ?[*]u8 {
    return mem.wasm_heap.heap_realloc(p, n);
}

export fn aligned_alloc(alignment: usize, n: usize) ?[*]u8 {
    return mem.wasm_heap.heap_aligned(alignment, n);
}

export fn posix_memalign(out: *?[*]u8, alignment: usize, n: usize) i32 {
    out.* = aligned_alloc(alignment, n) ?? return 48; // ENOMEM
    return 0;
}

// ---------------------------------------------------------------- 参数、环境变量

pub var argc: usize = 0;
pub var argv: ?[*]?[*:0]u8 = null;

@export("environ")
pub var environment: ?[*]?[*:0]u8 = null;

pub fn init_args() void {
    var n: usize = 0;
    var size: usize = 0;
    if (wasi.args_sizes_get(&n, &size) == 0) {
        const list = #ptr_from_int([*]?[*:0]u8, #int_from_ptr(malloc((n + 1) * #size_of(usize)) ?? return));
        const buf = malloc(size + 1) ?? return;
        if (wasi.args_get(list, buf) == 0) {
            list[n] = null;
            argc = n;
            argv = list;
        }
    }
    var count: usize = 0;
    if (wasi.environ_sizes_get(&count, &size) != 0) return;
    const env = #ptr_from_int([*]?[*:0]u8, #int_from_ptr(malloc((count + 1) * #size_of(usize)) ?? return));
    const buf = malloc(size + 1) ?? return;
    if (wasi.environ_get(env, buf) != 0) return;
    env[count] = null;
    environment = env;
}

// ---------------------------------------------------------------- preopen 的目录
// 宿主在启动前打开、从 fd 3 起排的目录（wasmtime run --dir=. 给的那些），各带一个名字（"."、"/tmp"……）

const Preopen = struct { fd: u32, name: []const u8 };
var preopens: [16]Preopen = undefined;
var preopen_count: usize = 0;

pub fn init_preopens() void {
    var fd: u32 = 3;
    while (preopen_count < preopens.len) : (fd += 1) {
        var ps: wasi.Prestat = undefined;
        if (wasi.fd_prestat_get(fd, &ps) != 0) break;
        if (ps.tag != 0) continue;
        const buf = malloc(ps.name_len + 1) ?? break;
        if (wasi.fd_prestat_dir_name(fd, buf, ps.name_len) != 0) continue;
        var len: usize = ps.name_len;
        while (len > 1 and buf[len - 1] == '/') len -= 1; // 末尾的斜杠不算
        preopens[preopen_count] = .{ .fd = fd, .name = buf[0..len] };
        preopen_count += 1;
    }
}

pub const Where = struct { fd: u32, path: []const u8 };

fn same_prefix(path: []const u8, name: []const u8) bool {
    if (name.len > path.len) return false;
    for c, i in name, [0..) {
        if (path[i] != c) return false;
    }
    return path.len == name.len or path[name.len] == '/' or name == "/";
}

// 路径落在哪个 preopen 里：相对路径按 "."（没有就是第一个）；绝对路径挑名字是它最长前缀的那个，剩下的部分相对它
// （同 wasi-libc 的 __wasilibc_find_relpath）。dir 是 AT_FDCWD（-2）以外的时候就是相对那个 fd
pub fn resolve(dir: i32, path: [*:0]const u8) ?Where {
    var n: usize = 0;
    while (path[n] != 0) n += 1;
    const p = path[0..n];
    if (dir != -2) return .{ .fd = #bit_cast(u32, dir), .path = if (n == 0) "." else p };
    if (n == 0 or p[0] != '/') {
        for i in [0..preopen_count) {
            const name = preopens[i].name;
            if (name == "." or name == "./") return .{ .fd = preopens[i].fd, .path = if (n == 0) "." else p };
        }
        if (preopen_count == 0) return null;
        return .{ .fd = preopens[0].fd, .path = if (n == 0) "." else p };
    }
    var best: ?usize = null;
    var best_len: usize = 0;
    for i in [0..preopen_count) {
        const name = preopens[i].name;
        if (name.len == 0 or name[0] != '/' or !same_prefix(p, name)) continue;
        if (best == null or name.len > best_len) {
            best = i;
            best_len = name.len;
        }
    }
    const k = best ?? return null;
    var rest = p[(if (preopens[k].name == "/") 1 else best_len)..];
    while (rest.len > 0 and rest[0] == '/') rest = rest[1..];
    return .{ .fd = preopens[k].fd, .path = if (rest.len == 0) "." else rest };
}
