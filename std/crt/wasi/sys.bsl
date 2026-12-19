//! 不链 C 库的 wasm32-wasi 程序的系统层（同 linux/sys.bsl、mem.bsl）：errno、堆（memory.grow 拿页，按大小分档的空闲链）、
//! 参数和环境变量、preopen 的目录（WASI 没有“当前目录”，路径都相对某个宿主给的目录：同 wasi-libc 的 preopens.c）。
//! WASI preview1 没有线程：这里都不加锁。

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
// 每块前面 16 字节的头：[0] 可用的字节数，[1] 对齐分配时离原块的距离（0 是普通的块）。小块按 2 的幂分档（16 … 4096），
// 放掉的进各档的空闲链；大块按 64 KiB 的页取整，放掉的进一条链、首次适配。新的从 __heap_base 起往后切，不够了 memory.grow

const header: usize = 16;
const page: usize = 65536;
const classes: usize = 9; // 16 << 0 … 16 << 8
const Free = struct { next: ?*Free };

extern var __heap_base: u8; // wasm-ld 给：数据段和栈以后

var top: usize = 0;
var end: usize = 0;
var small: [classes]?*Free = .{ null, null, null, null, null, null, null, null, null };
var large: ?*Free = null;

fn class_of(n: usize) usize {
    var c: usize = 0;
    while ((16 as usize) << (c as u5) < n) c += 1;
    return c;
}

fn words(block: usize) [*]usize {
    return #ptr_from_int([*]usize, block - header);
}

// 从尾巴上切 n 字节（含头），不够了按页多要
fn carve(n: usize) ?usize {
    if (top == 0) {
        top = (#int_from_ptr(&__heap_base) + 15) & ~(15 as usize);
        end = #wasm_memory_size() * page;
    }
    if (end - top < n) {
        const pages = (n - (end - top) + page - 1) / page;
        if (#wasm_memory_grow(pages) == ~(0 as usize)) return null;
        end += pages * page;
    }
    const at = top + header;
    top += n;
    return at;
}

pub export fn malloc(n: usize) ?[*]u8 {
    const want = if (n == 0) 1 else n;
    var at: usize = 0;
    var size: usize = 0;
    if (want <= (16 as usize) << ((classes - 1) as u5)) {
        const c = class_of(want);
        size = (16 as usize) << (c as u5);
        if (small[c]) |f| {
            small[c] = f.next;
            at = #int_from_ptr(f);
        } else {
            at = carve(size + header) ?? return null;
        }
    } else {
        size = (want + header + page - 1) / page * page - header;
        var prev: ?*Free = null;
        var cur = large;
        while (cur) |f| : (cur = f.next) {
            if (words(#int_from_ptr(f))[0] >= size) {
                if (prev) |p| p.next = f.next else large = f.next;
                return #ptr_from_int([*]u8, #int_from_ptr(f));
            }
            prev = f;
        }
        at = carve(size + header) ?? return null;
    }
    const h = words(at);
    h[0] = size;
    h[1] = 0;
    return #ptr_from_int([*]u8, at);
}

pub export fn free(p: ?[*]u8) void {
    const q = p ?? return;
    const at = #int_from_ptr(q);
    const h = words(at);
    if (h[1] != 0) return free(#ptr_from_int([*]u8, at - h[1])); // 对齐分配的：放掉原来那块
    const f = #ptr_from_int(*Free, at);
    if (h[0] <= (16 as usize) << ((classes - 1) as u5)) {
        const c = class_of(h[0]);
        f.next = small[c];
        small[c] = f;
    } else {
        f.next = large;
        large = f;
    }
}

export fn calloc(count: usize, n: usize) ?[*]u8 {
    const total = #checked_mul(count, n) ?? return null;
    const p = malloc(total) ?? return null;
    for i in [0..total) { p[i] = 0; }
    return p;
}

pub fn usable(p: [*]u8) usize {
    return words(#int_from_ptr(p))[0];
}

export fn malloc_usable_size(p: ?[*]u8) usize {
    return if (p) |q| usable(q) else 0;
}

export fn realloc(p: ?[*]u8, n: usize) ?[*]u8 {
    const old = p ?? return malloc(n);
    if (n <= usable(old)) return old;
    const fresh = malloc(n) ?? return null;
    const keep = usable(old);
    for i in [0..keep) { fresh[i] = old[i]; }
    free(old);
    return fresh;
}

// 按 align 对齐（2 的幂）：多要 align 字节，挪到对齐的地方，头里记下离原块多远
export fn aligned_alloc(alignment: usize, n: usize) ?[*]u8 {
    if (alignment <= 16) return malloc(n);
    const raw = malloc(n + alignment + header) ?? return null;
    const base = #int_from_ptr(raw);
    const at = (base + header + alignment - 1) & ~(alignment - 1);
    const h = words(at);
    h[0] = n;
    h[1] = at - base;
    return #ptr_from_int([*]u8, at);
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
