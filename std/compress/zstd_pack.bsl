//*
zstd 的压缩（RFC 8878；格式的细节和取舍参考 facebook/zstd 的 lib/compress，照这边的需要重写）。

    const packed = try zstd.compress(a, data, .{ .level = 3 });      // 谁家的解压都认：zstd 命令行、Python、浏览器
    const data = try zstd.decompress(a, packed);
    var z = zstd.Compressor.init(a, file.writer(), .{});             // 一段段地写进去，压好的随时写出来：不用整份在内存里
    defer z.deinit();
    try z.writer().print($"…");
    try z.finish();

级别 1～4 两张哈希表、见到就用（快）；5～12 按哈希链往回找、隔一个位置再比一比（慢，压得小）。没有做最优解析（官方的 13～22）和字典。
一次压整份：帧头带着内容的长度，解的一边一次就能要好地方；比 8 MB 大的窗口是 8 MB，解的时候不用留着整份。

一块最多 128 KiB：字面量用霍夫曼（一条流，256 字节以上四条），字面长度、匹配长度、偏移各一张 FSE 表——预设的、只有一个符号的（RLE）、
照这一块自己的分布现做的，三种里挑最短的（没做“接着用上一块的表”：省的是几十个字节）。压不小的块原样放。
*//
import std.core.collections.{RawList};
import std.core.hash.{Xxh64, xxh64};
import std.core.mem;
import std.io;
import std.thread.tasks.{Pool, parallel_for};
import .deflate.{build_lengths};
import .zstd.{ll_base, ll_bits, ll_default, magic, max_block, ml_base, ml_bits, ml_default, of_default};

pub const PackOptions = struct {
    level: u32 = 3, // 1（最快）～12（最小）
    checksum: bool = true, // 末尾带上内容的 XXH64（低 32 位）
    pool: ?*Pool = null // compress 用：16 MB 以上的切成 8 MB 一段一起压，每段自己一个帧（大千分之几），解出来一样
};

const most_window: u32 = 23; // 8 MB
const least_match = 4;
const piece: usize = 8 << 20; // 并行时一段多大

/// 压成一个完整的帧（几个帧：每 1 GB 一个；给了 pool 每 8 MB 一个）
pub fn compress(a: mem.Allocator, data: []const u8, o: PackOptions = .{}) ![]u8 {
    if (o.pool) |pool| { if (data.len >= 2 * piece) return compress_on(pool, a, data, o); }
    var out: RawList(u8) = .{};
    errdefer out.deinit(a);
    var from: usize = 0;
    while (true) {
        const n = #min(data.len - from, 1 << 30);
        const p = Packer.init(a, data[from .. from + n], o, bits_for(n));
        defer p.deinit();
        p.frame(&out);
        from += n;
        if (from == data.len) break;
    }
    return out.to_owned_slice(a);
}

// 几个线程一起压：每段的内存从通用的分配器要（a 可能是个区，几个线程不能一起用），拼起来的从 a 要
fn compress_on(pool: *Pool, a: mem.Allocator, data: []const u8, o: PackOptions) ![]u8 {
    const heap = mem.c_allocator();
    const parts = mem.alloc(heap, RawList(u8), data.len.div_ceil(piece));
    defer mem.free(heap, parts);
    for *p in parts { p.* = .{}; }
    defer { for *p in parts { p.deinit(heap); } }
    parallel_for(pool, parts.len, .{}, |r| => {
        for i in [r.start..r.end) {
            const whole = data[i * piece .. #min((i + 1) * piece, data.len)];
            const p = Packer.init(heap, whole, o, bits_for(whole.len));
            defer p.deinit();
            p.frame(&parts[i]);
        }
    });
    var total: usize = 0;
    for *p in parts { total += p.items.len; }
    const out = mem.try_alloc(a, u8, total) catch return error.out_of_memory;
    var at: usize = 0;
    for *p in parts {
        mem.copy(out[at..], p.items);
        at += p.items.len;
    }
    return out;
}

// 装得下整份的最小的 2 的幂
fn bits_for(n: usize) u32 {
    return high(#max(n as u32, 2) - 1) + 1;
}

/// 一段段地压，当 io.Writer 用：整个流一个帧，往回找最近的 2 MB（十级以上 4 MB），压好的随时写到 dst。内存最多几 MB，短的只要用到的那点。
/// 写完要 finish；要对方马上看得到前面写的（一边算一边发的网页）调 flush。知道整份有多大、都在手里的用 compress，解的一边省事
@also_called("ZstdWriter", "ZstdCompressor", "CompressStream", "StreamEncoder")
pub const Compressor = struct {
    a: mem.Allocator,
    dst: io.Writer,
    o: PackOptions,
    p: ?*Packer = null, // 头一次写才要
    buf: RawList(u8) = .{}, // 前面是往回找的历史，at 以后是还没压的
    at: usize = 0,
    out: RawList(u8) = .{}, // 压好的一块，写出去就清空
    sum: Xxh64,
    finished: bool = false,

    pub fn init(a: mem.Allocator, dst: io.Writer, o: PackOptions = .{}) Compressor {
        return .{ .a, .dst, .o, .sum = Xxh64.init(0) };
    }

    @arena // 只放内存
    pub fn deinit(self: *Compressor) void {
        if (self.p) |p| p.deinit();
        self.p = null;
        self.buf.deinit(self.a);
        self.out.deinit(self.a);
    }

    pub fn writer(self: *Compressor) io.Writer {
        return self as io.Writer;
    }

    pub fn write(self: *Compressor, bytes: []const u8) !void {
        if (self.finished) return error.write_failed;
        const p = self.start();
        if (self.o.checksum) self.sum.update(bytes);
        const room = (2 as usize << p.window as u6) + max_block; // 历史留一到两份窗口，凑满了才挪一次
        var rest = bytes;
        while (rest.len != 0) {
            if (self.buf.items.len == room) self.slide(p);
            const n = #min(rest.len, room - self.buf.items.len);
            self.buf.append_slice(self.a, rest[0..n]);
            rest = rest[n..];
            while (self.buf.items.len - self.at >= max_block) self.block(p, self.at + max_block, false);
            try self.send();
        }
    }

    /// 到现在为止写进来的都推出去，再让底下的 flush。勤了压得差
    pub fn flush(self: *Compressor) !void {
        if (self.finished) return;
        const p = self.start();
        if (self.at != self.buf.items.len) self.block(p, self.buf.items.len, false);
        try self.send();
        try self.dst.flush();
    }

    /// 写最后一块和校验、推出去；之后不能再写
    pub fn finish(self: *Compressor) !void {
        if (self.finished) return;
        const p = self.start();
        self.block(p, self.buf.items.len, true);
        if (self.o.checksum) put_int(self.a, &self.out, #trunc(u32, self.sum.final()) as u64, 4);
        try self.send();
        try self.dst.flush();
        self.finished = true;
    }

    // 帧头：不写内容多长，写窗口多大
    fn start(self: *Compressor) *Packer {
        if (self.p) |p| return p;
        const p = Packer.init(self.a, &.{}, self.o, if (self.o.level < 10) 21 else 22);
        self.p = p;
        put_int(self.a, &self.out, magic as u64, 4);
        put_int(self.a, &self.out, if (self.o.checksum) 4 else 0, 1);
        put_int(self.a, &self.out, (p.window - 10) as u64 << 3, 1);
        return p;
    }

    fn block(self: *Compressor, p: *Packer, to: usize, last: bool) void {
        p.s = self.buf.items;
        p.block(&self.out, self.at, to, last);
        self.at = to;
    }

    fn send(self: *Compressor) !void {
        if (self.out.items.len == 0) return;
        try self.dst.write(self.out.items);
        self.out.clear();
    }

    // 只留窗口那么多历史，挪到最前面；表里的位置跟着减
    fn slide(self: *Compressor, p: *Packer) void {
        const by = p.forget(self.at - (1 as usize << p.window as u6));
        const kept = self.buf.items[by..];
        mem.move(self.buf.items, kept);
        self.buf.items = self.buf.items[0..kept.len];
        self.at -= by;
    }
};

// 小端的 bytes 个字节
fn put_int(a: mem.Allocator, out: *RawList(u8), v: u64, bytes: usize) void {
    for i in [0..bytes) { out.push(a, #trunc(u8, v >> (i * 8) as u6)); }
}

fn high(x: u32) u32 { // 最高的 1 在第几位
    return 31 - #clz(x);
}

// ---------------------------------------------------------------- 写位

// 从低位写起，末尾补一个 1：解的一边从最后一个 1 往回读，后写的先读到
const Bits = struct {
    a: mem.Allocator,
    out: *RawList(u8),
    hold: u64 = 0,
    n: u32 = 0,

    fn add(self: *Bits, v: u64, n: u32) void {
        self.hold |= (v & ((1 as u64) << n as u6) -% 1) << self.n as u6;
        self.n += n;
    }

    // 攒够的整字节写出去；两次之间最多 add 56 位
    fn flush(self: *Bits) void {
        self.out.ensure_capacity(self.a, self.out.items.len + 8);
        const at = self.out.items.len;
        const n = self.n / 8;
        mem.write(u64, self.out.items.ptr + at, self.hold, .little);
        self.out.items = self.out.items.ptr[0 .. at + n as usize];
        self.hold = if (n == 8) 0 else self.hold >> (n * 8) as u6;
        self.n &= 7;
    }

    fn close(self: *Bits) void {
        self.add(1, 1);
        self.flush();
        if (self.n > 0) self.out.push(self.a, #trunc(u8, self.hold));
        self.hold = 0;
        self.n = 0;
    }
};

// ---------------------------------------------------------------- FSE

const most_log = 9;

// 编码的表：状态 → 下一个状态；每个符号写几位、从哪一段查
const Fse = struct {
    log: u32 = 0,
    next: [1 << most_log]u16 = undefined,
    bits: [64]u32 = undefined, // 高 16 位是写几位（往上取整的那个），低位让 (状态 + 它) >> 16 正好是这一次写几位
    base: [64]i32 = undefined,

    fn build(self: *Fse, norm: []const i16, log: u32) void {
        self.log = log;
        const size = (1 as u32) << log as u5;
        var spread: [1 << most_log]u8 = undefined;
        var top = size - 1;
        for c, s in norm, [0..) { if (c == -1) { spread[top as usize] = s as u8; top -= 1; } } // 不到一格的排在最后
        const step = (size >> 1) + (size >> 3) + 3;
        var at: u32 = 0;
        for c, s in norm, [0..) {
            for _ in [0..#max(c, 0)) {
                spread[at as usize] = s as u8;
                at = (at + step) & (size - 1);
                while (at > top) at = (at + step) & (size - 1);
            }
        }
        var start: [65]u32 = undefined;
        var total: u32 = 0;
        for c, s in norm, [0..) {
            start[s] = total;
            const n = #abs(c as i32) as u32;
            if (n == 1) {
                self.bits[s] = (log << 16) - size;
                self.base[s] = total as i32 - 1;
            } else if (n > 1) {
                const most = log - high(n - 1);
                self.bits[s] = (most << 16) - (n << most as u5);
                self.base[s] = total as i32 - n as i32;
            }
            total += n;
        }
        for u in [0 as u32 .. size) {
            const s = spread[u as usize] as usize;
            self.next[start[s] as usize] = (size + u) as u16;
            start[s] += 1;
        }
    }

    // 只有一个符号：不写位
    fn single(self: *Fse) void {
        self.log = 0;
        self.next[0] = 0;
        self.next[1] = 0;
        self.bits.fill(0);
        self.base.fill(0);
    }
};

const Walk = struct {
    t: *const Fse,
    at: u32,

    // 头一个符号（最后解出来的）：不写位，只定状态
    fn begin(t: *const Fse, s: u32) Walk {
        if (t.log == 0) return .{ .t, .at = 0 };
        const n = (t.bits[s as usize] + (1 << 15)) >> 16;
        const v = (n << 16) - t.bits[s as usize];
        return .{ .t, .at = t.next[((v >> n as u5) as i32 + t.base[s as usize]) as usize] };
    }

    fn put(self: *Walk, b: *Bits, s: u32) void {
        if (self.t.log == 0) return;
        const n = (self.at + self.t.bits[s as usize]) >> 16;
        b.add(self.at as u64, n);
        self.at = self.t.next[((self.at >> n as u5) as i32 + self.t.base[s as usize]) as usize];
    }

    fn end(self: *const Walk, b: *Bits) void {
        b.add(self.at as u64, self.t.log);
    }
};

// 次数折算成加起来正好 1 << log 的份数，出现过的至少一份；差的从最多的那些里补、扣
fn normalize(counts: []const u32, total: u32, log: u32, out: []i16) void {
    const size = (1 as i32) << log as u5;
    var left = size;
    for c, i in counts, [0..) {
        out[i] = 0;
        if (c == 0) continue;
        out[i] = #max((c as u64 * size as u64 + total as u64 / 2) / total as u64, 1) as i16;
        left -= out[i] as i32;
    }
    while (left != 0) {
        var best: usize = 0;
        for x, i in out[0..counts.len], [0..) { if (x > out[best]) best = i; }
        // 多了的一次最多扣一半：别把最多的那个扣得比第二还少
        const d = if (left > 0) left else #max(left, -(out[best] as i32 / 2));
        out[best] += d as i16;
        left -= d;
    }
}

// 表的描述（RFC 8878 第 4.1.1 节）：份数一个个写，用几位看还剩多少；连着的 0 另有短写法
fn describe(a: mem.Allocator, out: *RawList(u8), norm: []const i16, log: u32) void {
    var b = Bits{ .a, .out };
    b.add((log - 5) as u64, 4);
    var left = ((1 as i32) << log as u5) + 1;
    var bar = (1 as i32) << log as u5;
    var n = log + 1;
    var s: usize = 0;
    while (left > 1) {
        const c = norm[s] as i32;
        s += 1;
        const most = 2 * bar - 1 - left;
        left -= #abs(c);
        var v = c + 1;
        if (v >= bar) v += most;
        b.add(v as u64, if (v < most) n - 1 else n);
        b.flush();
        while (left < bar and bar > 1) { n -= 1; bar >>= 1; }
        if (c != 0 or left <= 1) continue;
        var run: usize = 0;
        while (norm[s + run] == 0) run += 1;
        s += run;
        while (run >= 3) : (run -= 3) { b.add(3, 2); b.flush(); }
        b.add(run as u64, 2);
        b.flush();
    }
    if (b.n > 0) out.push(a, #trunc(u8, b.hold));
}

// ---------------------------------------------------------------- 霍夫曼

const most_bits = 11;

const Tree = struct {
    lens: [256]u8,
    codes: [256]u16,
    last: usize, // 最大的那个符号

    fn build(counts: *const [256]u32) Tree {
        var t = Tree{ .lens = undefined, .codes = undefined, .last = 0 };
        for c, i in counts, [0..) { if (c != 0) t.last = i; }
        build_lengths(counts, most_bits, &t.lens);
        // 码长的从小数排起，同样长的照符号排（解的一边照权重排表的次序）
        var many = #zero([most_bits + 2]u16);
        for l in t.lens { if (l != 0) many[l] += 1; }
        var from = #zero([most_bits + 2]u16);
        var at: u16 = 0;
        var l: usize = most_bits;
        while (l > 0) : (l -= 1) {
            from[l] = at;
            at = (at + many[l]) >> 1;
        }
        for x, i in t.lens, [0..) {
            t.codes[i] = 0;
            if (x == 0) continue;
            t.codes[i] = from[x];
            from[x] += 1;
        }
        return t;
    }

    fn size(self: *const Tree, counts: *const [256]u32) usize {
        var bits: usize = 0;
        for c, i in counts, [0..) { bits += c as usize * self.lens[i] as usize; }
        return bits / 8 + 1;
    }

    // 各个符号的权重：最后一个省着（解的一边自己补得出来）。写不了的是 false
    fn describe_to(self: *const Tree, a: mem.Allocator, out: *RawList(u8)) bool {
        var top: u8 = 0;
        for l in self.lens { top = #max(top, l); }
        var w: [256]u8 = undefined;
        const n = self.last; // 写几个
        for *x, i in w[0..n], [0..) { x.* = if (self.lens[i] == 0) 0 else top + 1 - self.lens[i]; }
        const at = out.items.len;
        out.push(a, 0);
        if (squeeze(a, out, w[0..n])) {
            const used = out.items.len - at - 1;
            if (used < 128 and used < (n + 1) / 2) {
                out.items[at] = used as u8;
                return true;
            }
        }
        out.items = out.items[0 .. at + 1];
        if (n > 128) {
            out.items = out.items[0..at];
            return false;
        }
        out.items[at] = 127 + n as u8;
        var i: usize = 0;
        while (i < n) : (i += 2) { out.push(a, w[i] << 4 | (if (i + 1 < n) w[i + 1] else 0)); }
        return true;
    }

    fn stream(self: *const Tree, a: mem.Allocator, out: *RawList(u8), data: []const u8) void {
        out.ensure_capacity(a, out.items.len + data.len * most_bits / 8 + 16);
        var b = Bits{ .a, .out };
        var i = data.len;
        while (i & 3 != 0) {
            i -= 1;
            b.add(self.codes[data[i]] as u64, self.lens[data[i]]);
        }
        b.flush();
        while (i > 0) {
            i -= 4;
            for k in [0 as usize .. 4) {
                const c = data[i + 3 - k];
                b.add(self.codes[c] as u64, self.lens[c]);
            }
            b.flush();
        }
        b.close();
    }
};

// 一串权重用 FSE 压：两个状态轮着来。压不了的（太短、全一样）是 false
fn squeeze(a: mem.Allocator, out: *RawList(u8), w: []const u8) bool {
    if (w.len < 3) return false;
    var counts = #zero([13]u32);
    for x in w { counts[x] += 1; }
    var kinds: u32 = 0;
    var top: usize = 0;
    for c, i in counts, [0..) { if (c != 0) { kinds += 1; top = i; } }
    if (kinds < 2) return false;
    const log = #max(#min(high(w.len as u32 - 1), 6), 5);
    var norm: [13]i16 = undefined;
    normalize(counts[0 .. top + 1], w.len as u32, log, &norm);
    describe(a, out, norm[0 .. top + 1], log);
    var t: Fse = undefined;
    t.build(norm[0 .. top + 1], log);
    var b = Bits{ .a, .out };
    var i = w.len;
    const odd = w.len % 2 == 1; // 解的时候先一后二：最后一个字是谁的看单双
    var one = Walk.begin(&t, w[if (odd) i - 1 else i - 2]);
    var two = Walk.begin(&t, w[if (odd) i - 2 else i - 1]);
    i -= 2;
    var turn = !odd; // 接着轮到二
    while (i > 0) {
        i -= 1;
        if (turn) two.put(&b, w[i]) else one.put(&b, w[i]);
        turn = !turn;
        b.flush();
    }
    two.end(&b);
    one.end(&b);
    b.close();
    return true;
}

// ---------------------------------------------------------------- 序列

/// 一个序列：先抄几个字面的字节，再往回 off 抄 len 个；off 已经换成格式里的写法（1～3 是最近用过的，别的加 3）
const Seq = struct { lits: u32, len: u32, off: u32 };

const ll_code = comptime codes_of(64, &ll_base);
const ml_code = comptime codes_of(131, &ml_base);

// 小的长度直接查是第几个码
fn codes_of(comptime n: usize, base: []const u32) [n]u8 {
    var out: [n]u8 = undefined;
    var c: u8 = 0;
    for *x, i in &out, [0..) {
        while (c as usize + 1 < base.len and base[c as usize + 1] <= i as u32) c += 1;
        x.* = c;
    }
    return out;
}

fn lits_code(v: u32) u32 {
    return if (v < 64) ll_code[v as usize] as u32 else high(v) + 19;
}

fn match_code(v: u32) u32 {
    return if (v < 131) ml_code[v as usize] as u32 else high(v - 3) + 36;
}

// 一张表怎么给：预设的、一个符号的、现做的；挑写出来最短的
fn choose(
    a: mem.Allocator, out: *RawList(u8), t: *Fse, counts: []u32, total: u32, preset: []const i16, preset_log: u32,
    most: u32
) u8 {
    var top: usize = 0;
    var kinds: u32 = 0;
    for c, i in counts, [0..) { if (c != 0) { top = i; kinds += 1; } }
    if (kinds == 1 and total > 2) {
        out.push(a, top as u8);
        t.single();
        return 1;
    }
    // 份数越多越准，描述也越长：照有多少个定；至少每种分得到一份
    const least = #max(#min(high(total) + 1, high(#max(top as u32, 1)) + 2), 5);
    const log = #min(#max(high(#max(total, 2) - 1) -| 2, least), most);
    var norm: [64]i16 = undefined;
    normalize(counts[0 .. top + 1], total, log, &norm);
    const own = cost(counts[0 .. top + 1], &norm, log) + kinds as f32 * 5 + 20; // 描述自己大概几位
    if (top < preset.len and own > cost(counts[0 .. top + 1], preset, preset_log)) {
        t.build(preset, preset_log);
        return 0;
    }
    describe(a, out, norm[0 .. top + 1], log);
    t.build(norm[0 .. top + 1], log);
    return 2;
}

// 照这个分布写下来一共大概几位
fn cost(counts: []const u32, norm: []const i16, log: u32) f32 {
    var bits: f32 = 0;
    for c, i in counts, [0..) {
        if (c == 0) continue;
        if (norm[i] == 0) return 1e30;
        bits += c as f32 * (log as f32 - #log2(#abs(norm[i] as f32)));
    }
    return bits;
}

// ---------------------------------------------------------------- 找匹配

// 全是一个字节
fn alike(data: []const u8) bool {
    for c in data[1..] { if (c != data[0]) return false; }
    return true;
}

fn load64(p: [*]const u8) u64 {
    return mem.read(u64, p, .little);
}

fn load32(p: [*]const u8) u32 {
    return mem.read(u32, p, .little);
}

const Packer = struct {
    a: mem.Allocator,
    s: []const u8,
    o: PackOptions,
    window: u32, // 最远往回多少，2 的几次方
    // 哈希表里存的是位置加一，0 是空
    long: []u32, // 照 8 个字节
    short: []u32, // 照 5 个（链的那种照 4 个）
    chain: []u32,
    long_bits: u32,
    short_bits: u32,
    depth: u32 = 0, // 链上最多看几个；0 是两张表见到就用
    lazy: u32 = 0,
    filled: usize = 0, // 链里登记到哪了
    rep: [3]u32 = .{ 1, 4, 8 },
    lits: RawList(u8) = .{},
    seqs: RawList(Seq) = .{},
    body: RawList(u8) = .{},

    // size_bits：往回最多看得到多少（整份多大、流的窗口），2 的几次方。照它定表有多大
    fn init(a: mem.Allocator, s: []const u8, o: PackOptions, size_bits: u32) *Packer {
        const level = #min(#max(o.level, 1), 12);
        const chained = level >= 5;
        const long_bits = if (chained) 0 else #min(size_bits, 14 + level); // 小份的不清一大张表
        const short_bits = if (chained) #min(size_bits + 1, 17) else #min(size_bits, 13 + level);
        const self = mem.create(a, Packer);
        self.* = .{
            .a, .s, .o, .window = #min(#max(size_bits, 10), most_window), .long_bits = #max(long_bits, 8),
            .short_bits = #max(short_bits, 8),
            .long = if (chained) &.{} else mem.alloc(a, u32, (1 as usize) << #max(long_bits, 8) as u6),
            .short = mem.alloc(a, u32, (1 as usize) << #max(short_bits, 8) as u6),
            .chain = if (chained) mem.alloc(a, u32, (1 as usize) << #min(size_bits, 17 + (level - 5) / 2) as u6)
                else &.{},
            .depth = if (chained) ([_]u32{ 4, 6, 10, 16, 24, 36, 60, 120 })[(level - 5) as usize] else 0,
            .lazy = if (level < 5) 0 else if (level < 8) 1 else 2
        };
        self.long.fill(0);
        self.short.fill(0);
        return self;
    }

    fn deinit(self: *Packer) void {
        const a = self.a;
        mem.free(a, self.long);
        mem.free(a, self.short);
        mem.free(a, self.chain);
        self.lits.deinit(a);
        self.seqs.deinit(a);
        self.body.deinit(a);
        mem.destroy(a, self);
    }

    // 流的窗口往前挪：最前面大约 n 个字节不要了，给出实际去掉几个（链照位置的低几位排，只能去整圈的）
    fn forget(self: *Packer, n: usize) usize {
        const by = if (self.chain.len == 0) n else n & ~(self.chain.len - 1);
        for t in [_][]u32{ self.long, self.short, self.chain } { for *x in t { x.* -|= by as u32; } }
        self.filled -|= by;
        return by;
    }

    // ---- 帧

    fn frame(self: *Packer, out: *RawList(u8)) void {
        const a = self.a;
        const n = self.s.len;
        const put: Fn(u64, usize) void = |v, bytes| => put_int(a, out, v, bytes);
        put(magic as u64, 4);
        const whole = n <= (1 as usize) << self.window as u6; // 窗口就是整份：不另写窗口多大
        const size: u32 = if (n < 256 and whole) 0 else if (n < 65536 + 256) 1 else 2; // 内容的长度占几个字节的写法
        put(size as u64 << 6 | (if (whole) 32 else 0) | (if (self.o.checksum) 4 else 0), 1);
        if (!whole) put((self.window - 10) as u64 << 3, 1);
        if (size == 0) put(n as u64, 1) else if (size == 1) put(n as u64 - 256, 2) else put(n as u64, 4);
        var at: usize = 0;
        while (true) {
            const end = #min(at + max_block, n);
            self.block(out, at, end, end == n);
            at = end;
            if (at == n) break;
        }
        if (self.o.checksum) put(#trunc(u32, xxh64(self.s, 0)) as u64, 4);
    }

    fn block(self: *Packer, out: *RawList(u8), from: usize, to: usize, last: bool) void {
        const a = self.a;
        const data = self.s[from..to];
        const head: Fn(u32, usize) void = |kind, n| => {
            const v = (n as u32) << 3 | kind << 1 | (if (last) 1 else 0);
            for i in [0 as u32 .. 3) { out.push(a, #trunc(u8, v >> (i * 8) as u5)); }
        };
        if (data.len > 1 and alike(data)) { // 全是一个字节
            head(1, data.len);
            out.push(a, data[0]);
            return;
        }
        const kept = self.rep;
        self.lits.clear();
        self.seqs.clear();
        self.body.clear();
        if (data.len >= 16) {
            if (self.depth == 0) self.find_fast(from, to) else self.find_chain(from, to);
            self.write();
        }
        if (data.len < 16 or self.body.items.len + 2 >= data.len) {
            self.rep = kept; // 原样放的块不动“最近用过的”
            head(0, data.len);
            out.append_slice(a, data);
            return;
        }
        head(2, self.body.items.len);
        out.append_slice(a, self.body.items);
    }

    // 记一个序列：前面 from .. at 是字面的，再往回 dist 抄 len 个
    fn emit(self: *Packer, from: usize, at: usize, dist: u32, len: usize) void {
        const lits = (at - from) as u32;
        self.lits.append_slice(self.a, self.s[from..at]);
        const r = self.rep;
        var off = dist + 3;
        if (lits != 0) {
            if (dist == r[0]) off = 1 else if (dist == r[1]) off = 2 else if (dist == r[2]) off = 3;
        } else { // 前面没有字面的：“最近的那个”用不着说，三个写法各往后挪一个
            if (dist == r[1]) off = 1 else if (dist == r[2]) off = 2 else if (dist +% 1 == r[0]) off = 3;
        }
        const which = if (off > 3) 3 else if (lits != 0) off - 1 else off; // 排在第几个的提到最前面
        if (which >= 2) self.rep[2] = r[1];
        if (which >= 1) { self.rep[1] = r[0]; self.rep[0] = dist; }
        self.seqs.push(self.a, .{ .lits, .len = len as u32, .off });
    }

    // p 和 q（在前面）从头起有几个字节一样，p 最多到 end
    fn same(self: *const Packer, p: usize, q: usize, end: usize) usize {
        const s = self.s.ptr;
        var n: usize = 0;
        while (p + n + 8 <= end) {
            const x = load64(s + p + n) ^ load64(s + q + n);
            if (x != 0) return n + (#ctz(x) >> 3) as usize;
            n += 8;
        }
        while (p + n < end and s[p + n] == s[q + n]) n += 1;
        return n;
    }

    fn hash_long(self: *const Packer, v: u64) usize {
        return ((v *% 0xcf1bbcdcb7a56463) >> (64 - self.long_bits) as u6) as usize;
    }

    fn hash_short(self: *const Packer, v: u64) usize {
        return (((v << 24) *% 889523592379) >> (64 - self.short_bits) as u6) as usize;
    }

    // 两张表：先看 8 个字节一样的，再看 5 个的；找不着就走，越久没找着走得越快
    fn find_fast(self: *Packer, from: usize, to: usize) void {
        const s = self.s.ptr;
        const far = (1 as usize) << self.window as u6;
        const stop = to - 9; // 往后要读得到 8 个字节
        var anchor = from;
        var ip = if (from == 0) 1 as usize else from;
        while (ip < stop) {
            const low = if (ip > far) ip - far else 0;
            const v = load64(s + ip);
            const hl = self.hash_long(v);
            const hs = self.hash_short(v);
            const cl = self.long[hl] as usize;
            const cs = self.short[hs] as usize;
            self.long[hl] = (ip + 1) as u32;
            self.short[hs] = (ip + 1) as u32;
            var at = ip;
            var dist: usize = 0;
            var len: usize = 0;
            const r = self.rep[0] as usize;
            if (r <= ip + 1 - low and load32(s + ip + 1) == load32(s + ip + 1 - r)) {
                at = ip + 1;
                dist = r;
                len = 4 + self.same(at + 4, at + 4 - r, to);
            } else {
                var q: ?usize = null;
                if (cl > low and load64(s + cl - 1) == v) q = cl - 1
                else if (cs > low and load32(s + cs - 1) == #trunc(u32, v)) {
                    q = cs - 1;
                    const w = load64(s + ip + 1); // 短的先别用：下一个位置有长的就用长的
                    const h = self.hash_long(w);
                    const c = self.long[h] as usize;
                    self.long[h] = (ip + 2) as u32;
                    if (c > low + 1 and load64(s + c - 1) == w) { q = c - 1; at = ip + 1; }
                }
                const p = q ?? {
                    ip += ((ip - anchor) >> 8) + 1;
                    continue;
                };
                dist = at - p;
                len = least_match + self.same(at + least_match, p + least_match, to);
                while (at > anchor and at - dist > low and s[at - 1] == s[at - dist - 1]) { at -= 1; len += 1; }
            }
            self.emit(anchor, at, dist as u32, len);
            const next = at + len;
            if (next < stop) { // 匹配里头也登记几个：后面的找得着
                const m = load64(s + ip + 2);
                self.long[self.hash_long(m)] = (ip + 3) as u32;
                self.short[self.hash_short(m)] = (ip + 3) as u32;
                const e = load64(s + next - 2);
                self.long[self.hash_long(e)] = (next - 1) as u32;
                self.short[self.hash_short(e)] = (next - 1) as u32;
            }
            ip = next;
            anchor = next;
            // 紧跟着又是上上个偏移的（两样东西交替）：不用再查表
            while (ip < stop) {
                const back = self.rep[1] as usize;
                if (back > ip or back > far or load32(s + ip) != load32(s + ip - back)) break;
                const n = 4 + self.same(ip + 4, ip + 4 - back, to);
                self.emit(ip, ip, back as u32, n);
                ip += n;
                anchor = ip;
            }
        }
        self.lits.append_slice(self.a, self.s[anchor..to]);
    }

    fn head4(self: *const Packer, at: usize) usize {
        return ((load32(self.s.ptr + at) *% 2654435761) >> (32 - self.short_bits) as u5) as usize;
    }

    // 登记到 at 之前的都进链
    fn fill(self: *Packer, at: usize) void {
        const mask = self.chain.len - 1;
        while (self.filled < at) : (self.filled += 1) {
            const h = self.head4(self.filled);
            self.chain[self.filled & mask] = self.short[h];
            self.short[h] = (self.filled + 1) as u32;
        }
    }

    const Found = struct {
        len: usize = 0, dist: usize = 0,

        // 值多少：长一个字节顶四分，偏移每大一倍扣一分
        fn worth(self: *const Found, rep: bool) i32 {
            return if (self.len == 0) -1000
                else self.len as i32 * 4 - (if (rep) 0 else high(self.dist as u32 + 3) as i32);
        }
    };

    fn best(self: *Packer, ip: usize, to: usize, fresh: bool) struct { m: Found, worth: i32 } {
        const s = self.s.ptr;
        const far = (1 as usize) << self.window as u6;
        const low = if (ip > far) ip - far else 0;
        var m = Found{};
        var worth: i32 = -1000;
        for r, k in self.rep, [0..) { // 最近用过的几个：不用写偏移
            if (k == 0 and fresh) continue; // 前面没有字面的，“最近的那个”写不出来
            if (r as usize > ip - low or load32(s + ip) != load32(s + ip - r as usize)) continue;
            const f = Found{ .len = 4 + self.same(ip + 4, ip + 4 - r as usize, to), .dist = r as usize };
            const w = f.worth(true) - k as i32;
            if (w > worth) { m = f; worth = w; }
        }
        self.fill(ip);
        const mask = self.chain.len - 1;
        var c = self.short[self.head4(ip)] as usize;
        var tries = self.depth;
        while (c > low and tries > 0) : (tries -= 1) {
            const q = c - 1;
            if (ip - q > mask) break;
            if (m.len < 4 or ip + m.len < to and load32(s + q + m.len - 3) == load32(s + ip + m.len - 3)) {
                if (load32(s + q) == load32(s + ip)) {
                    const f = Found{ .len = 4 + self.same(ip + 4, q + 4, to), .dist = ip - q };
                    const w = f.worth(false);
                    if (w > worth) { m = f; worth = w; }
                    if (ip + f.len == to) break;
                }
            }
            c = self.chain[q & mask] as usize;
        }
        return .{ .m, .worth };
    }

    fn find_chain(self: *Packer, from: usize, to: usize) void {
        const stop = to - 9;
        var anchor = from;
        var ip = if (from == 0) 1 as usize else from;
        while (ip < stop) {
            var got = self.best(ip, to, ip == anchor);
            if (got.worth < 8) {
                ip += ((ip - anchor) >> 9) + 1;
                continue;
            }
            var at = ip;
            var k: u32 = 0;
            while (k < self.lazy and at + k as usize + 1 < stop) { // 往后挪一两个位置有没有更值的
                k += 1;
                const next = self.best(at + k as usize, to, false);
                if (next.worth <= got.worth + (if (k == 1) 4 else 7)) continue;
                at += k as usize;
                got = next;
                k = 0;
            }
            const s = self.s.ptr;
            const dist = got.m.dist;
            var len = got.m.len;
            while (at > anchor and at > dist and s[at - 1] == s[at - dist - 1]) { at -= 1; len += 1; }
            self.emit(anchor, at, dist as u32, len);
            ip = at + len;
            anchor = ip;
            self.fill(#min(ip, stop));
        }
        self.lits.append_slice(self.a, self.s[anchor..to]);
    }

    // ---- 写一块

    fn write(self: *Packer) void {
        self.write_lits();
        const a = self.a;
        const out = &self.body;
        const n = self.seqs.items.len;
        if (n < 128) out.push(a, n as u8) else if (n < 0x7f00) {
            out.push(a, ((n >> 8) + 128) as u8);
            out.push(a, #trunc(u8, n));
        } else {
            out.push(a, 255);
            out.push(a, #trunc(u8, n - 0x7f00));
            out.push(a, #trunc(u8, (n - 0x7f00) >> 8));
        }
        if (n == 0) return;
        var ll = #zero([36]u32);
        var ml = #zero([53]u32);
        var of = #zero([32]u32);
        for *q in self.seqs.items {
            ll[lits_code(q.lits) as usize] += 1;
            ml[match_code(q.len) as usize] += 1;
            of[high(q.off) as usize] += 1;
        }
        const at = out.items.len;
        out.push(a, 0);
        var lt: Fse = undefined;
        var mt: Fse = undefined;
        var ot: Fse = undefined;
        const lk = choose(a, out, &lt, &ll, n as u32, &ll_default, 6, 9);
        const ok = choose(a, out, &ot, &of, n as u32, &of_default, 5, 8);
        const mk = choose(a, out, &mt, &ml, n as u32, &ml_default, 6, 9);
        out.items[at] = lk << 6 | ok << 4 | mk << 2;

        out.ensure_capacity(a, out.items.len + n * 12 + 16);
        var b = Bits{ .a, .out };
        const q = self.seqs.items[^1];
        var lw = Walk.begin(&lt, lits_code(q.lits));
        var mw = Walk.begin(&mt, match_code(q.len));
        var ow = Walk.begin(&ot, high(q.off));
        extra(&b, &q);
        var i = n - 1;
        while (i > 0) {
            i -= 1;
            const x = &self.seqs.items[i];
            ow.put(&b, high(x.off));
            mw.put(&b, match_code(x.len));
            lw.put(&b, lits_code(x.lits));
            b.flush();
            extra(&b, x);
        }
        mw.end(&b);
        ow.end(&b);
        lw.end(&b);
        b.flush();
        b.close();
    }

    // 码后面跟着的那几位
    fn extra(b: *Bits, q: *const Seq) void {
        const l = lits_code(q.lits) as usize;
        const m = match_code(q.len) as usize;
        const o = high(q.off);
        b.add((q.lits - ll_base[l]) as u64, ll_bits[l] as u32);
        b.add((q.len - ml_base[m]) as u64, ml_bits[m] as u32);
        b.flush();
        b.add((q.off - ((1 as u32) << o as u5)) as u64, o);
        b.flush();
    }

    fn write_lits(self: *Packer) void {
        const a = self.a;
        const out = &self.body;
        const data = self.lits.items;
        const n = data.len as u32;
        const plain: Fn(u32) void = |kind| => { // 原样的、全是一个字节的：头上只有长度
            const wide: u32 = if (n < 32) 1 else if (n < 4096) 2 else 3;
            const v = if (wide == 1) n << 3 | kind else n << 4 | (if (wide == 2) 4 else 12) | kind;
            for i in [0..wide) { out.push(a, #trunc(u8, v >> (i * 8) as u5)); }
            if (kind == 0) out.append_slice(a, data) else out.push(a, data[0]);
        };
        if (n > 2 and alike(data)) return plain(1);
        if (n < 32) return plain(0);
        var counts = #zero([256]u32);
        for c in data { counts[c] += 1; }
        const tree = Tree.build(&counts);
        const head: u32 = if (n < 1024) 3 else if (n < 16384) 4 else 5;
        if (tree.size(&counts) + head as usize + 2 >= data.len) return plain(0); // 分布太平
        const at = out.items.len;
        for _ in [0..head) { out.push(a, 0); }
        const four = n >= 256;
        const begun = out.items.len;
        if (!tree.describe_to(a, out)) {
            out.items = out.items[0..at];
            return plain(0);
        }
        if (four) {
            const each = (data.len + 3) / 4;
            const jump = out.items.len;
            for _ in [0..6) { out.push(a, 0); }
            for k in [0 as usize .. 4) {
                const was = out.items.len;
                tree.stream(a, out, data[each * k .. #min(each * (k + 1), data.len)]);
                if (k == 3) break;
                const long = out.items.len - was;
                out.items[jump + k * 2] = #trunc(u8, long);
                out.items[jump + k * 2 + 1] = #trunc(u8, long >> 8);
            }
        } else tree.stream(a, out, data);
        const size = (out.items.len - begun) as u32;
        if (size as usize + head as usize >= data.len) {
            out.items = out.items[0..at];
            return plain(0);
        }
        const bits: u32 = if (head == 3) 10 else if (head == 4) 14 else 18;
        const kind: u64 = if (!four) 0 else (head - 2) as u64;
        const v = 2 | kind << 2 | n as u64 << 4 | size as u64 << (4 + bits) as u6;
        for i in [0..head) { out.items[at + i as usize] = #trunc(u8, v >> (i * 8) as u6); }
    }
};

// ---------------------------------------------------------------- 测试

import std.core.random.{Random};
import std.core.testing;
import .zstd.{decompress};

fn there_and_back(data: []const u8) !void {
    const a = testing.allocator();
    for level in [_]u32{ 1, 3, 5, 9, 12 } {
        const packed = try compress(a, data, .{ .level });
        defer mem.free(a, packed);
        try #expect(packed.len <= data.len + 20 + data.len / max_block * 3); // 压不小的原样放：最多多出几个头
        const back = try decompress(a, packed); // 带着校验：错一个字节就是 checksum_mismatch
        defer mem.free(a, back);
        try #expect(back == data);
    }
}

test "zstd 压缩：空的、一个字节、短的、全一样的、随机的、跨好几块的，压了再解还是它" {
    const a = testing.allocator();
    var r = Random.init(11);
    try there_and_back("");
    try there_and_back("a");
    try there_and_back("abcabcabcabcabcabcabcabcabcabcabcabcabc");
    const big = mem.alloc(a, u8, 400_000);
    defer mem.free(a, big);
    big.fill('x');
    try there_and_back(big);
    for *c in big { c.* = r.int(u8); }
    try there_and_back(big);
    // 像文字的：几十个词随便排，隔一阵子整段重来一次；中间夹一段中文的字节（大于 127 的权重要用 FSE 写）
    const words = [_][]const u8{
        "const", "fn ", "return", "(", ")", " {\n", "}\n", "编译器", "，", "x", "self.", "0x1f", " = "
    };
    var n: usize = 0;
    while (n + 12 < big.len) {
        if (n > 5000 and r.below(300) == 0) {
            const k = #min(big.len - n, 3000);
            mem.copy(big[n .. n + k], big[n - 5000 ..][0..k]);
            n += k;
            continue;
        }
        const w = words[r.below(words.len as u32) as usize];
        mem.copy(big[n..][0..w.len], w);
        n += w.len;
    }
    for k in [_]usize{ 16, 17, 100, 255, 256, 257, 1023, 1024, 5000, 65791, 65792, 131072, 131073, n } {
        try there_and_back(big[0..k]);
    }
    const packed = try compress(a, big[0..n], .{});
    defer mem.free(a, packed);
    try #expect(packed.len * 3 < n);
}

test "zstd 压缩：最近用过的偏移（交替的两种距离、紧挨着的、差一）" {
    var s: [6000]u8 = undefined;
    var r = Random.init(5);
    for *c in &s { c.* = r.int(u8) & 63; }
    var at: usize = 1000;
    var k: u32 = 0;
    while (at + 40 < s.len) : (k += 1) { // 三种距离轮着抄，有时候中间隔一个字节
        const d = ([_]usize{ 300, 299, 700, 300, 13 })[(k % 5) as usize];
        const n = 5 + (r.below(20)) as usize;
        for i in [0..n) { s[at + i] = s[at + i - d]; }
        at += n + (if (r.below(3) == 0) 1 else 0);
    }
    try there_and_back(&s);
}

// 像样的内容：重复的句子、随机的字节、全一样的，一截一截混着
test fn mixed(a: mem.Allocator, n: usize) []u8 {
    var r = Random.init(29);
    const out = mem.alloc(a, u8, n);
    var at: usize = 0;
    while (at < n) {
        const run = #min(n - at, 1 + r.below(200_000) as usize);
        const part = out[at .. at + run];
        switch (r.below(4)) {
            0 => { for *x in part { x.* = r.below(256) as u8; } },
            1 => part.fill(r.below(256) as u8),
            2 => { // 抄前面的一截：近的、几 MB 以外的都有
                const from = if (at == 0) 0 else r.below(at as u64) as usize;
                for *x, i in part, [0..) { x.* = if (at == 0) 'x' else out[from + i % (at - from)]; }
            },
            else => {
                for *x, i in part, [0..) { x.* = "the quick brown fox jumps over the lazy dog; "[(i + i / 97) % 45]; }
            },
        }
        at += run;
    }
    return out;
}

test "zstd 流式压：长短不一地写、中间 flush、窗口挪了好几回，解出来还是它；空的也是一个完整的帧" {
    const a = testing.allocator();
    const data = mixed(a, 13_000_000);
    defer mem.free(a, data);
    var r = Random.init(3);
    for level in [_]u32{ 1, 3, 6, 12 } {
        const part = if (level < 12) data else data[0..3_000_000]; // 最慢的那级少跑一点
        var out: RawList(u8) = .{};
        defer out.deinit(a);
        var w = io.ListWriter{ .list = &out, .a };
        var z = Compressor.init(a, w.writer(), .{ .level });
        defer z.deinit();
        var at: usize = 0;
        while (at < part.len) {
            const most: u64 = if (r.below(8) == 0) 700_000 else 5000;
            const n = #min(part.len - at, r.below(most) as usize);
            try z.write(part[at .. at + n]);
            at += n;
            if (r.below(200) == 0) try z.flush();
        }
        try z.finish();
        try #expect_error(error.write_failed, z.write("x"));
        const back = try decompress(a, out.items);
        defer mem.free(a, back);
        try #expect(back == part);
        const whole = try compress(a, part, .{ .level });
        defer mem.free(a, whole);
        try #expect(out.items.len < whole.len * 3 / 2); // 窗口小一些，差不了太多
    }
    var none: RawList(u8) = .{};
    defer none.deinit(a);
    var w = io.ListWriter{ .list = &none, .a };
    var z = Compressor.init(a, w.writer(), .{});
    defer z.deinit();
    try z.finish();
    const back = try decompress(a, none.items);
    try #expect(back.len == 0);
}

test "zstd 几个线程一起压：切成几个帧，解出来一样；a 是一块区也行" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const data = mixed(a, 40_000_000);
    const pool = try Pool.init(testing.allocator(), .{ .threads = 4 });
    defer pool.deinit();
    const packed = try compress(a, data, .{ .level = 1, .pool });
    try #expect(packed.len < data.len and (try decompress(a, packed)) == data);
}
