//*
内存（docs/std.md 第 5 节）：分配器接口、按类型的分配、按字节的操作。
Allocator 是接口，C 里就是运行时的 bs_Allocator（{ ctx, vt }，syntax.md 第 12.1、17.7 节，编译器认），C 库的 *_bs 入口直接收它。
分配器：Arena（arena.bsl）、FixedBuffer（fixed_buffer.bsl）；按类型的对象池 Pool(T)（pool.bsl）；
系统分配器（c_allocator）直接调用目标平台的分配接口。测试分配器见 std.core.testing。
*//

import builtin;
import .system as system_memory;

pub import .arena.{Arena};
pub import .fixed_buffer.{FixedBuffer};
pub import .pool.{Pool};
pub import .shared.{Shared};
pub import .leb128;
pub import .wasm_heap;
pub import .owners;

// 分配器：有这三个方法的类型都算（按结构满足），`&x as Allocator` 转成接口值。按字节、给回大小和对齐（调试分配器拿它查对不对）。
// 平常用下面按类型的 alloc / free / create / destroy / dupe / realloc，不直接调这三个。
// 即使成功后立刻释放，分配失败和分配器可观察的副作用也必须保留。编译器只标成功时的大小与对齐。
pub const Allocator = interface {
    // size 个字节（size > 0）、按 align 对齐；失败是 null
    fn alloc(self: *Self, size: usize, align: usize) ?[*]u8;
    // 原地改大小（p 是 alloc 给的，old 是它现在的大小）；改不了返回 false，由调用方决定要不要拷
    fn resize(self: *Self, p: [*]u8, old: usize, new: usize, align: usize) bool;
    // 放掉 alloc 给的（大小、对齐同分配时）
    fn free(self: *Self, p: [*]u8, size: usize, align: usize) void;
};

// 只能原地缩小，_aligned_realloc 可能挪动指针。
const CAllocator = struct {
    pub fn alloc(self: *CAllocator, size: usize, align: usize) ?[*]u8 {
        _ = self;
        return system_memory.system_alloc(size, align);
    }
    pub fn resize(self: *CAllocator, p: [*]u8, old: usize, size: usize, align: usize) bool {
        _ = self;
        _ = p;
        _ = align;
        return size <= old;
    }
    pub fn free(self: *CAllocator, p: [*]u8, size: usize, align: usize) void {
        _ = self;
        system_memory.system_free(p, size, align);
    }
};

var c_state: CAllocator = .{};

// 系统的分配器（线程安全，使用进程选定的 C 分配器）
pub fn c_allocator() Allocator {
    return &c_state as Allocator;
}

// 0 个字节的分配：不调分配器，给一个按 align 对齐、不能解引用的非空指针（std.md 第 5 节的边界）
fn empty(T: type) [*]T {
    return #ptr_from_int([*]T, #align_of(T));
}

// 分配失败：停下来（打出调用栈）。桌面程序从内存不够里恢复不了，也不该把它往上交（用户 2026-12-17 定）；
// 真要处理的（嵌入式、固定大小的缓冲）用 try_ 开头的那几个，它们返回 error.out_of_memory
@cold
@inline(.never)
pub fn out_of_memory() noreturn {
    #panic("out of memory");
}

// n 个 T（没初始化）；用完 free
pub fn alloc(a: Allocator, T: type, n: usize) []T {
    return try_alloc(a, T, n) catch out_of_memory();
}

pub fn try_alloc(a: Allocator, T: type, n: usize) ![]T {
    const size = #checked_mul(n, #size_of(T)) ?? return error.out_of_memory;
    if (size == 0) return empty(T)[0..n];
    const p = a.alloc(size, #align_of(T)) ?? return error.out_of_memory;
    return (p as [*]T)[0..n];
}

// 放掉 alloc / dupe / realloc 拿到的（整段，长度不能变）
pub fn free(a: Allocator, s: []const $T) void {
    const size = s.len * #size_of(T);
    if (size == 0) return;
    a.free(#const_cast(s.ptr) as [*]u8, size, #align_of(T));
}

// 一个 T（没初始化）；用完 destroy
pub fn create(a: Allocator, T: type) *T {
    return try_create(a, T) catch out_of_memory();
}

pub fn try_create(a: Allocator, T: type) !*T {
    if (#size_of(T) == 0) return #ptr_from_int(*T, #align_of(T));
    const p = a.alloc(#size_of(T), #align_of(T)) ?? return error.out_of_memory;
    return p as *T;
}

/// 一个 T，里面就是 value：mem.new(a, Node{ .key = 1 })；用完 destroy
pub fn new(a: Allocator, value: $T) *T {
    const p = create(a, T);
    p.* = value;
    return p;
}

// 放掉 create、new 拿到的
pub fn destroy(a: Allocator, p: *const $T) void {
    if (#size_of(T) == 0) return;
    a.free(#const_cast(p) as [*]u8, #size_of(T), #align_of(T));
}

// 拷一份到分配器里
@also_called("clone", "copy_of", "duplicate", "memdup")
pub fn dupe(a: Allocator, T: type, s: []const T) []T {
    return try_dupe(a, T, s) catch out_of_memory();
}

pub fn try_dupe(a: Allocator, T: type, s: []const T) ![]T {
    const out = try try_alloc(a, T, s.len);
    for x, i in s, [0..) { out[i] = x; }
    return out;
}

// 改成 n 个：原地改得了就原地改，不然新分配、拷过去、放掉旧的（新加的那些没初始化）
pub fn realloc(a: Allocator, s: []$T, n: usize) []T {
    return try_realloc(a, s, n) catch out_of_memory();
}

// 按类型的只是一层壳：本体 realloc_bytes 只看元素的大小和对齐，各类型共用一份（以前每个 T 展开一份、自举的编译器里 120 份）
@inline(.always)
pub fn try_realloc(a: Allocator, s: []$T, n: usize) ![]T {
    const p = realloc_bytes(a, s.ptr as [*]u8, s.len, n, #size_of(T), #align_of(T)) ?? return error.out_of_memory;
    return (p as [*]T)[0..n];
}

// 按字节改大小：old 起的 len 项（一项 elem 个字节、按 align 对齐）改成 n 项；原地改得了就原地改，不然新分配、拷过去、放掉旧的。
// 新的是 0 个字节时放掉旧的、给不能解引用的非空指针（同 alloc 的 0 个字节）；失败是 null，旧的还在。
// 泛型容器的扩容都落到这里（List、RawList 的 grow），按类型的壳在调用处内联
@inline(.never)
pub fn realloc_bytes(a: Allocator, old: [*]u8, len: usize, n: usize, elem: usize, align: usize) ?[*]u8 {
    const size = #checked_mul(n, elem) ?? return null;
    const old_size = len * elem;
    if (size == 0) {
        if (old_size != 0) a.free(old, old_size, align);
        return #ptr_from_int([*]u8, align);
    }
    if (old_size == 0) return a.alloc(size, align);
    if (a.resize(old, old_size, size, align)) return old;
    const out = a.alloc(size, align) ?? return null;
    copy_disjoint(out[0..#min(size, old_size)], old[0..#min(size, old_size)]);
    a.free(old, old_size, align);
    return out;
}

// 字节序
@also_called("ByteOrder", "Endianness")
pub const Endian = enum { little, big };

pub const native: Endian = if (builtin.endian == "big") .big else .little;

/// 小端 ↔ 本机：大端的目标上换一下字节，小端上什么都不做（编译期定）。整数的向量是每个分量各换各的
@inline(.always)
pub fn le(x: $T) T {
    return if (native == .big and #size_of(T) > 1) #byte_swap(x) else x;
}

/// 大端 ↔ 本机（网络字节序这些），向量同上
@inline(.always)
pub fn be(x: $T) T {
    return if (native == .little and #size_of(T) > 1) #byte_swap(x) else x;
}

/// T 写进文件、协议里占几个字节：结构体的字段一个挨一个，不留空（#size_of 算上对齐的填充）
pub fn wire_size(T: type) usize {
    if (T == bool) return 1;
    if (#type_kind(T) == .array) return #size_of(T) / #size_of(#elem(T)) * wire_size(#elem(T));
    if (#type_kind(T) != .struct_ or #is_packed(T)) return #bits(T) / 8;
    var n: usize = 0;
    for f in #fields(T) { n += wire_size(f.type); }
    return n;
}

// 从哪读、写到哪：切片的查够不够长（越界在 debug 档停下），指针的照用
@inline(.always)
fn source(p: $P, comptime n: usize) [*]const u8 {
    if (comptime #type_kind(P) == .slice) return p[0..n].ptr else return p;
}

@inline(.always)
fn target(p: $P, comptime n: usize) [*]u8 {
    if (comptime #type_kind(P) == .slice) return p[0..n].ptr else return p;
}

/// 从 p 起按 order 读一个 T：整数、小数，也能是数组、结构体（文件头：字段一个挨一个，见 wire_size）。地址不用对齐。
///     const h = mem.read(Header, data[at..], .little);
/// p 是切片时不够长在 debug 档停下，指针的不查；读不可信的文件用 try_int_at。
// 写成按字节拼：编译期也能算（Unicode 表、正则在编译期读），运行时 LLVM 把它认成一条不对齐的读（大端的再加一条换字节），
// 不许不对齐的目标（Cortex-M0）上照样按字节读——一份代码各平台都是最快的写法
@inline(.always)
@also_called("read_int", "get_int", "read_struct", "from_bytes", "unpack", "parse_struct")
pub fn read(T: type, from: $P, comptime order: Endian) T {
    const p = source(from, comptime wire_size(T));
    if (comptime T == bool) return p[0] != 0;
    if (comptime #type_kind(T) == .array) {
        var out: T = undefined;
        for *x, i in &out, [0..) { x.* = read(#elem(T), p + i * comptime wire_size(#elem(T)), order); }
        return out;
    }
    if (comptime #type_kind(T) == .struct_ and !#is_packed(T)) {
        var out: T = undefined;
        var at: usize = 0;
        for f in #fields(T) {
            #field(out, f.name) = read(f.type, p + at, order);
            at += comptime wire_size(f.type);
        }
        return out;
    }
    const U = #Int(.unsigned, #bits(T));
    const n = #bits(T) / 8;
    var v: U = 0;
    for i in comptime [0..n) {
        const shift = if (order == .little) i * 8 else (n - 1 - i) * 8;
        v |= (p[i] as U) << shift;
    }
    return #bit_cast(T, v);
}

/// 一段字节读成一列 T，从 a 分配：一个挨一个，按 order 的字节序，地址不用对齐（WAV 的采样、网格的顶点和索引）。最后不够
/// 一个的不要
@also_called("bytes_as_slice", "bytes_to_slice", "slice_from_bytes", "cast_slice", "read_array", "from_bytes_slice")
pub fn read_slice(T: type, a: Allocator, bytes: []const u8, comptime order: Endian) []T {
    const each = comptime wire_size(T);
    const out = alloc(a, T, bytes.len / each);
    for *x, i in out, [0..) { x.* = read(T, bytes.ptr + i * each, order); } // 本机字节序的整数 LLVM 认得出是整段拷贝
    return out;
}

// b 里从 off 起的一个 T（按 order）：二进制格式按偏移读字段；越界在 debug 档停下（切片查），release 档不查
@inline(.always)
pub fn int_at(T: type, b: []const u8, off: usize, comptime order: Endian) T {
    return read(T, b[off..], order);
}

// 同 int_at，但查越界：放不下一个 T 就是 null（读不可信的文件：'mem.try_int_at(u32, b, off, .little) ?? return error.bad_pe'）
pub fn try_int_at(T: type, b: []const u8, off: usize, comptime order: Endian) ?T {
    if (off > b.len or b.len - off < comptime wire_size(T)) return null;
    return read(T, b[off..].ptr, order);
}

// int_at 的反面：把 v 写在 b 里从 off 起的 #bits(T) / 8 个字节（回头填长度、补偏移）；越界在 debug 档停下
@inline(.always)
@also_called("put_int", "write_int", "put_int_at", "write_int_at", "set_int")
pub fn set_int_at(T: type, b: []u8, off: usize, v: T, comptime order: Endian) void {
    write(T, b[off .. off + #bits(T) / 8].ptr, v, order);
}

/// 同 read，字节序是运行时才知道的：TIFF、ELF、抓包文件在头上写着自己是哪一种。from 是切片或者指针，T 也能是结构体、数组
@inline(.always)
@also_called("read_endian", "read_int_endian", "read_with_order", "read_runtime")
pub fn read_ordered(T: type, from: $P, order: Endian) T {
    return if (order == .little) read(T, from, .little) else read(T, from, .big);
}

/// read 的反面：x 按 order 写到 p 起的 wire_size(T) 个字节（地址不用对齐；LLVM 把一个整数并成一条写）
@inline(.always)
@also_called("write_struct", "store")
pub fn write(T: type, to: $P, x: T, comptime order: Endian) void {
    const p = target(to, comptime wire_size(T));
    if (comptime T == bool) { p[0] = if (x) 1 else 0; return; }
    if (comptime #type_kind(T) == .array) {
        for *v, i in &x, [0..) { write(#elem(T), p + i * comptime wire_size(#elem(T)), v.*, order); }
        return;
    }
    if (comptime #type_kind(T) == .struct_ and !#is_packed(T)) {
        var at: usize = 0;
        for f in #fields(T) {
            write(f.type, p + at, #field(x, f.name), order);
            at += comptime wire_size(f.type);
        }
        return;
    }
    const U = #Int(.unsigned, #bits(T));
    const n = #bits(T) / 8;
    const v = #bit_cast(U, x);
    for i in comptime [0..n) {
        const shift = if (order == .little) i * 8 else (n - 1 - i) * 8;
        p[i] = #trunc(u8, v >> shift);
    }
}

/// 同 write，字节序是运行时才知道的（read_ordered 的反面）
@inline(.always)
@also_called("write_endian", "write_with_order")
pub fn write_ordered(T: type, to: $P, x: T, order: Endian) void {
    if (order == .little) write(T, to, x, .little) else write(T, to, x, .big);
}

/// 一个值在内存里的那几个字节（本机的字节序）：结构体整个写进文件 'try out.write(mem.as_bytes(&header));'；
/// 一段的也行，'mem.as_bytes(samples)' 是 []const f32 的全部字节。给的是能改的（*T、[]T），给回来的也能改：
/// 'try f.read_exact(mem.as_bytes(&header))' 直接读进去。
/// 结构体要是按字节紧排的（@layout(.packed)）或者本来没有填充，不然填充里的字节也写出去了
@also_called(
    "to_bytes", "value_as_bytes", "struct_bytes", "slice_as_bytes", "slice_bytes", "as_bytes_mut",
    "as_writable_bytes"
)
pub fn as_bytes(p: $P) BytesLike(P) {
    if (comptime #type_kind(P) == .slice) return (p.ptr as BytePointer(P))[0 .. p.len * #size_of(#elem(P))]
    else if (comptime #type_kind(P) == .pointer) return (p as BytePointer(P))[0..#size_of(#elem(P))]
    else #compile_error($"mem.as_bytes takes the address or a slice, not a {#type_name(P)}: write 'mem.as_bytes(&x)'");
}

// 指着能改的东西吗（*T、[]T，不是带 const 的）
fn changes(P: type) bool {
    return switch (#type_kind(P)) { .slice => P == []#elem(P), .pointer => P == *#elem(P), else => false };
}

fn BytesLike(P: type) type { return if (changes(P)) []u8 else []const u8; }
fn BytePointer(P: type) type { return if (changes(P)) [*]u8 else [*]const u8; }

/// 从一段字节里拷出一个 T（本机的字节序、地址不用对齐）：读文件头 'const h = mem.from_bytes(Header, bytes[0..14]);'。
/// 长度要正好是 #size_of(T)，不是的 panic；T 里不要有指针、bool、枚举这些不是什么位都合法的
@also_called("bytes_as_value", "bytes_to_value", "read_struct", "read_as")
pub fn from_bytes(T: type, bytes: []const u8) T {
    if (bytes.len != #size_of(T)) #panic("mem.from_bytes: the slice isn't exactly as long as the type");
    var out: T = undefined;
    copy((&out as [*]u8)[0..#size_of(T)], bytes);
    return out;
}

/// 一段字节就地当成一列 T 看，不拷（as_bytes(xs) 的反面）：一块内存里一列列放着不同类型的东西、映射进来的文件。
/// 给的是能改的（[]u8）就能改。要对齐、长度要是整数个，不然 panic——地址不一定对齐的、外面来的用 read_slice（拷一份）
@also_called("bytes_as_slice", "cast_slice", "slice_cast", "bytes_to_slice", "as_slice", "reinterpret_slice", "view_as")
pub fn slice_from_bytes(T: type, bytes: $B) ItemsLike(T, B) {
    if (comptime #size_of(T) == 0)
        #compile_error($"mem.slice_from_bytes: a {#type_name(T)} takes no room, so there's no telling how many there are");
    if (bytes.len % #size_of(T) != 0) #panic("mem.slice_from_bytes: the length isn't a whole number of items");
    if (bytes.len == 0) return &.{};
    if (#int_from_ptr(bytes.ptr) % #align_of(T) != 0)
        #panic("mem.slice_from_bytes: the address isn't aligned for the type (mem.read_slice copies them out)");
    return (bytes.ptr as ItemsPointer(T, B))[0 .. bytes.len / #size_of(T)];
}

fn ItemsLike(T: type, B: type) type { return if (changes(B)) []T else []const T; }
fn ItemsPointer(T: type, B: type) type { return if (changes(B)) [*]T else [*]const T; }

// x 按 order 排成的 #bits(T) / 8 个字节：往字节列表里追加整数 'const raw = mem.bytes_of(u32, v, .little); out.append_slice(&raw);'
// （目标文件、调试信息、转储的写出都用它，不再各自写 put32 / dword）
@inline(.always)
@also_called("to_le_bytes", "to_be_bytes", "int_to_bytes", "int_bytes")
pub fn bytes_of(T: type, x: T, comptime order: Endian) [#bits(T) / 8]u8 {
    var b: [#bits(T) / 8]u8 = undefined;
    write(T, &b, x, order);
    return b;
}

// b 里从 off 起到第一个 0 之前的那段（没有 0 就到结尾，off 越过结尾是空的）：二进制格式（ELF、DWARF、PDB、Mach-O、tar）里以 0 结尾的名字
pub fn cstr_at(b: []const u8, off: usize) []const u8 {
    if (off >= b.len) return "";
    var e = off;
    while (e < b.len and b[e] != 0) e += 1;
    return b[off..e];
}

/// 清成 0，而且一定真的清：口令、钥匙用完时写。平常的清零（set）后面没人再读，优化时会整个删掉
@also_called("secure_zero", "zeroize", "memset_s", "explicit_bzero", "secure_wipe", "cleanse", "memzero")
pub fn wipe(secret: []u8) void {
    set(secret, 0);
    _ = #black_box(secret.ptr); // 地址交给一段会读写内存的汇编：前面的写不能删
}

// 把 src 拷进 dest 的开头（dest 要放得下：debug 档查）；什么元素都行。重叠时从前往后一个个搬（dest 在 src 后面几格的，
// 就是把开头那几个一遍遍铺开：解压里用）；不重叠的（几乎总是）一问就知道，走整块的拷
pub fn copy(dest: []$T, src: []const T) void {
    _ = dest[0..src.len];
    if (comptime #size_of(T) == 1) {
        const to = #int_from_ptr(dest.ptr);
        const from = #int_from_ptr(src.ptr);
        if (to -% from >= src.len and from -% to >= src.len)
            return copy_bytes(dest.ptr as [*]u8, src.ptr as [*]const u8, src.len);
    }
    for b, i in src, [0..) { dest[i] = b; }
}

// 一段字节，两头不重叠。短的（一个词、一个数：写文字的多半是它们）头尾各读写一次，中间叠着，不调 memcpy
fn copy_bytes(noalias dest: [*]u8, src: [*]const u8, n: usize) void {
    if (n > 32) return copy_disjoint(dest[0..n], src[0..n]);
    if (n >= 16) return ends(16, dest, src, n);
    if (n >= 8) return ends(8, dest, src, n);
    if (n >= 4) return ends(4, dest, src, n);
    if (n >= 2) return ends(2, dest, src, n);
    if (n == 1) dest[0] = src[0];
}

fn ends(comptime w: usize, noalias dest: [*]u8, src: [*]const u8, n: usize) void {
    const head = src[0..w].*;
    const tail = src[n - w .. n][0..w].*;
    dest[0..w].* = head;
    dest[n - w .. n][0..w].* = tail;
}

/// 一串元素拷到另一串的开头，两串**不重叠**（调用方保证，不查）：编译器把它认成一次整段的拷贝（memcpy）。
/// 可能重叠的用 copy_forwards / copy_backwards（它们得照着方向一个个挪）
pub fn copy_disjoint(noalias dest: []$T, src: []const T) void {
    _ = dest[0..src.len];
    for x, i in src, [0..) { dest[i] = x; }
}

// 一串元素拷到另一串（一样长，debug 档查）：能重叠，只要 dest 在 src 前面（同一个数组里往前挪），从前往后拷（同 Zig 的 copyForwards）
pub fn copy_forwards(dest: []$T, src: []const T) void {
    _ = dest[0..src.len];
    for x, i in src, [0..) { dest[i] = x; }
}

// 同上，dest 在 src 后面（同一个数组里往后挪，比如腾出一格插入）：从后往前拷
pub fn copy_backwards(dest: []$T, src: []const T) void {
    _ = dest[0..src.len];
    var i = src.len;
    while (i > 0) {
        i -= 1;
        dest[i] = src[i];
    }
}

/// 一串元素挪到另一串（dest 要放得下），怎么重叠都行（C 的 memmove）：哪头在前跑起来才知道的用它（脚本给的偏移、同一个数组里剪切粘贴）
@also_called("memmove", "copy_within", "copy_overlapping", "move_items")
pub fn move(dest: []$T, src: []const T) void {
    _ = dest[0..src.len];
    const ahead = #int_from_ptr(dest.ptr) -% #int_from_ptr(src.ptr); // dest 在后面多少个字节（在前面的绕成很大的数）
    const n = src.len * #size_of(T);
    if (ahead >= n and 0 -% ahead >= n) return copy_disjoint(dest, src);
    if (ahead >= n) copy_forwards(dest, src) else copy_backwards(dest, src);
}

// 按字节比（字典序）：a 排在 b 前面（seq 的 order_by 比字符串用它）
pub fn less(a: []const u8, b: []const u8) bool { return compare(a, b) < 0; }

/// 按字节比（字典序）：-1 是 a 在前、0 是一样、1 是 b 在前。一次看八个字节，前面长长一段一样的（路径、网址）也快
@also_called("memcmp", "compare_bytes", "strcmp")
pub fn compare(a: []const u8, b: []const u8) i32 {
    const n = #min(a.len, b.len);
    var i: usize = 0;
    while (i + 8 <= n) : (i += 8) { // 大端读出来的数谁小谁在前
        const x = read(u64, a.ptr + i, .big);
        const y = read(u64, b.ptr + i, .big);
        if (x != y) return if (x < y) -1 else 1;
    }
    while (i < n) : (i += 1) { if (a[i] != b[i]) return if (a[i] < b[i]) -1 else 1; }
    return if (a.len == b.len) 0 else if (a.len < b.len) -1 else 1;
}

// *p 换成 v、返回原来的：从字段里拿走资源（拿走的归调用方放，原处留下 v；直接按值复制字段是 S112），
// 同 Rust 的 mem::replace。`var todo = mem.replace(&self.queue, .{}); …; todo.deinit(a);`
pub fn replace(p: *$T, v: T) T {
    const old = p.*;
    p.* = v;
    return old;
}

// 每一个都设成 value（同 dest.fill(value)）
pub fn set(dest: []$T, value: T) void {
    for i in [0..dest.len) { dest[i] = value; }
}

// 把 n 往上取到 align 的整数倍（align 是 2 的幂）
@also_called("align_up", "round_up", "align_to")
pub fn align_forward(n: usize, align: usize) usize {
    return (n + align - 1) & ~(align - 1);
}

// 同 align_forward，按 T 算（目标文件、链接器的偏移和地址是 u64：32 位的目标上 usize 装不下；同 Zig 的 alignForward(T, …)）
pub fn align_to(T: type, n: T, align: T) T {
    return (n + align - 1) & ~(align - 1);
}

// ---------------------------------------------------------------- 测试

test "read_ordered：字节序运行时才知道，整数、结构体、数组、切片和指针都能读" {
    const Head = struct { kind: u16, size: u32, tail: [2]u16 };
    const raw = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    for order in [_]Endian{ .little, .big } {
        const h = read_ordered(Head, raw[0..], order);
        const big = order == .big;
        try #expect(h.kind == (if (big) 0x0102 else 0x0201 as u16));
        try #expect(h.size == (if (big) 0x03040506 else 0x06050403 as u32));
        try #expect(h.tail == (if (big) [_]u16{ 0x0708, 0x090a } else [_]u16{ 0x0807, 0x0a09 }));
        try #expect(read_ordered(u16, raw[2..].ptr, order) == (if (big) 0x0304 else 0x0403 as u16));
        var back: [10]u8 = undefined;
        write_ordered(Head, &back, h, order);
        try #expect(back == raw);
    }
}

test "mem.bytes_of：按字节序排、宽度跟着类型" {
    const little = bytes_of(u32, 0x11223344, .little);
    try #expect(little.len == 4 and little[0] == 0x44 and little[3] == 0x11);
    const be2 = bytes_of(u16, 0x1122, .big);
    try #expect(be2.len == 2 and be2[0] == 0x11 and be2[1] == 0x22);
    try #expect(bytes_of(i64, -1, .little)[7] == 0xff);
}

test "mem.read / mem.write：不对齐的地址、小端和大端、有符号的" {
    var buf = [_]u8{ 0xAA, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0xBB };
    const p: [*]u8 = &buf;
    try #expect(read(u32, p + 1, .little) == 0x0403_0201 and read(u32, p + 1, .big) == 0x0102_0304);
    try #expect(read(u64, p + 1, .little) == 0x0807_0605_0403_0201 and read(u16, p + 7, .big) == 0x0708);
    try #expect(read(u32, p + 1, native) == (if (native == .little) 0x0403_0201 else 0x0102_0304));
    write(u32, p + 3, 0xDEAD_BEEF, .big);
    try #expect(buf[3] == 0xDE and buf[6] == 0xEF and buf[2] == 0x02 and buf[7] == 0x07);
    write(i16, p + 8, -2, .little);
    try #expect(buf[8] == 0xFE and buf[9] == 0xFF and read(i16, p + 8, .little) == -2);
}

test "slice_from_bytes：就地当成一列看，能改的能改；和 as_bytes 来回一样" {
    var xs = [_]u32{ 1, 2, 0x0403_0201 };
    const raw = as_bytes(xs[0..]);
    const back = slice_from_bytes(u32, raw);
    back[1] = 7;
    try #expect(back.len == 3 and xs[1] == 7 and back.ptr == (&xs as [*]u32));
    const only_read: []const u8 = raw;
    const halves = slice_from_bytes([2]u16, only_read);
    try #expect(halves.len == 3 and halves[2][1] == 0x0403);
    try #expect(slice_from_bytes(u64, raw[0..0]).len == 0);
}

test "compare / less：和一个个字节比的一样；长短、差在哪一位、高位的字节" {
    var x: [40]u8 = undefined;
    var y: [40]u8 = undefined;
    for n in [0 as usize .. 36) { for m in [0 as usize .. 36) {
        for *c, i in &x, [0..) { c.* = (i * 7 % 251) as u8; }
        y = x;
        const at = (n * 5 + m * 3) % 40;
        y[at] = if (n % 2 == 0) 0xff else 0;
        var want: i32 = if (n == m) 0 else if (n < m) -1 else 1;
        for i in [0..#min(n, m)) { if (x[i] != y[i]) { want = if (x[i] < y[i]) -1 else 1; break; } }
        try #expect(compare(x[0..n], y[0..m]) == want and less(x[0..n], y[0..m]) == (want < 0));
    } }
    const early = comptime compare("alpha/beta/gamma", "alpha/beta/gamut");
    try #expect(early == -1);
}

test "copy_disjoint：不重叠的两串整段拷过去；dest 更长时后面的不动；空的也行" {
    var out = [_]u32{ 9, 9, 9, 9, 9 };
    copy_disjoint(out[0..], &[_]u32{ 1, 2, 3 });
    try #expect(out[0] == 1 and out[2] == 3 and out[3] == 9 and out[4] == 9);
    var text = [_]u8{ 'a', 'b', 'c', 'd' };
    copy_disjoint(text[1..], "xy");
    try #expect(text[0] == 'a' and text[1] == 'x' and text[2] == 'y' and text[3] == 'd');
    copy_disjoint(text[4..], "");
    try #expect(text[3] == 'd');
}

test "read_slice：一段字节读成一列数，地址不用对齐，不够一个的尾巴不要" {
    const bytes = "\x00\x01\x00\xff\xff\x00\x80\x09";
    const xs = read_slice(i16, c_allocator(), bytes[1..], .little);
    defer free(c_allocator(), xs);
    try #expect(xs.eql(&.{ 1, -1, -32768 }));
    const ys = read_slice(u32, c_allocator(), bytes, .big);
    defer free(c_allocator(), ys);
    try #expect(ys.eql(&.{ 0x000100ff, 0xff008009 }));
}
