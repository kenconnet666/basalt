//*
zstd 的解压（RFC 8878）：帧（跳过 skippable 帧、几个帧连着当一个流）、三种块、字面量（原样 / RLE / 霍夫曼，1 或 4 条流，
复用上一块的树）、序列（预设 / RLE / FSE / 复用上一块的表，三个重复的偏移）、内容的校验（XXH64 的低 32 位）。不认字典。
Decompressor 包在一个 io.Reader 外面、自己也是 io.Reader：一次解一块（最多 128 KiB），窗口里留着往回找的历史；
窗口最大 128 MiB（同 zstd 命令行默认的上限），再大的报 window_too_large。

    const data = try zstd.decompress(a, bytes);
*//

import std.io;
import std.core.mem;
import std.core.hash;
import std.core.collections.{List};
import .lz.{copy_match, copy_wild};

pub const Error = error{
    bad_magic,
    bad_frame_header,
    unsupported_dictionary,
    window_too_large,
    corrupt, // 块、字面量、序列、FSE / 霍夫曼的表写错了
    checksum_mismatch,
    truncated,
    read_failed,
    out_of_memory,
};

const magic: u32 = 0xfd2fb528;
const max_window: u64 = 1 << 27;
const max_block: usize = 128 * 1024;

// ---------------------------------------------------------------- 位

// 正着读的位（FSE 表的描述）：从低位开始
const FwdBits = struct {
    s: []const u8,
    pos: usize = 0, // 位

    fn read(self: *FwdBits, n: u32) Error!u32 {
        if (self.pos + n > self.s.len * 8) return error.corrupt;
        var v: u32 = 0;
        for (0..n) |i| {
            const b = self.pos + i;
            v |= ((self.s[b / 8] >> ((b % 8) as u3)) & 1) as u32 << (i as u5);
        }
        self.pos += n;
        return v;
    }

    fn peek(self: *const FwdBits, n: u32) u32 {
        var v: u32 = 0;
        for (0..n) |i| {
            const b = self.pos + i;
            if (b < self.s.len * 8) v |= ((self.s[b / 8] >> ((b % 8) as u3)) & 1) as u32 << (i as u5);
        }
        return v;
    }
};

// 倒着读的位（霍夫曼、FSE 的数据）：从最后一个字节的最高的 1 下面开始往前读，每次读的高位在前。
// 同 zstd 的 BIT_DStream：容器是 s[ptr .. ptr + 8] 这 8 个字节（小端），从高位起用掉了 used 位。
// 读不重新装（热的循环里少一个分支）：reload 以后 used 小于 8，到下一次 reload 之间读的加起来不能过 56 位，调用的一边按这个排 reload。
// 读过了头 used 超过 64、读出来的是垃圾（FSE 的状态照样在表里，不越界），最后查 finished / left 就知道
const RevBits = struct {
    s: []const u8,
    ptr: usize,
    bits: u64,
    used: u32,

    fn init(s: []const u8) Error!RevBits {
        if (s.len == 0 or s[^1] == 0) return error.corrupt;
        var r = RevBits{ .s, .ptr = 0, .bits = 0, .used = 0 };
        if (s.len >= 8) {
            r.ptr = s.len - 8;
            r.bits = mem.read(u64, s.ptr + r.ptr, .little);
        } else {
            for (s, 0..) |b, i| r.bits |= (b as u64) << ((8 * i) as u6);
            r.used = ((8 - s.len) * 8) as u32; // 不够 8 个字节：当前面补了 0 的字节
        }
        r.used += #clz(s[^1] as u32) - 23; // 最后一个字节最高的 1 和它上面的 0 是补位
        return r;
    }

    // 接下来的 n 位（n ≤ 32；到了头的部分低位补 0）。先右移 1 再移 63 - n：n 是 0 时也不用分支（同 BIT_lookBits）
    @inline(.always)
    fn peek(self: *const RevBits, n: u32) u32 {
        return #trunc(u32, ((self.bits << ((self.used & 63) as u6)) >> 1) >> ((63 - n) as u6));
    }

    @inline(.always)
    fn skip(self: *RevBits, n: u32) void {
        self.used += n;
    }

    @inline(.always)
    fn read(self: *RevBits, n: u32) u32 {
        const v = self.peek(n);
        self.used += n;
        return v;
    }

    // 往前挪，把用掉的整字节换成新的（到了开头就不挪了）
    @inline(.always)
    fn reload(self: *RevBits) void {
        if (self.ptr == 0) return;
        const back = #min((self.used >> 3) as usize, self.ptr);
        self.ptr -= back;
        self.used -= (back << 3) as u32;
        self.bits = mem.read(u64, self.s.ptr + self.ptr, .little);
    }

    // 还剩几位（读过头了是 0）
    fn left(self: *const RevBits) usize {
        if (self.used > 64) return 0;
        return self.ptr * 8 + 64 - self.used;
    }

    // 正好读完：不多不少
    fn finished(self: *const RevBits) bool {
        return self.ptr == 0 and self.used == 64;
    }
};

// ---------------------------------------------------------------- FSE

const FseEntry = struct {
    symbol: u8 = 0,
    nbits: u8 = 0,
    baseline: u16 = 0,
};

const Fse = struct {
    entries: [512]FseEntry = undefined,
    log: u32 = 0,
};

// 按归一化的计数（-1 是“小于 1”）建解码表（RFC 8878 第 4.1.1 节）
fn build_fse(t: *Fse, counts: []const i16, log: u32) Error!void {
    const size = (1 as usize) << (log as u6);
    if (size > t.entries.len) return error.corrupt;
    t.log = log;
    var high = size - 1;
    var next: [256]u32 = undefined;
    for (counts, 0..) |c, s| {
        if (c == -1) {
            t.entries[high] = .{ .symbol = s as u8 };
            if (high == 0) return error.corrupt;
            high -= 1;
            next[s] = 1;
        } else {
            next[s] = c as u32;
        }
    }
    const step = (size >> 1) + (size >> 3) + 3;
    const mask = size - 1;
    var pos: usize = 0;
    for (counts, 0..) |c, s| {
        if (c <= 0) continue;
        for (0 .. (c as usize)) |_| {
            t.entries[pos].symbol = s as u8;
            pos = (pos + step) & mask;
            while (pos > high) pos = (pos + step) & mask;
        }
    }
    if (pos != 0) return error.corrupt;
    for (0..size) |i| {
        const s = t.entries[i].symbol;
        const x = next[s];
        next[s] += 1;
        const nb = log - (31 - #clz(x));
        t.entries[i].nbits = nb as u8;
        t.entries[i].baseline = #trunc(u16, (x << (nb as u5)) - (size as u32));
    }
}

// FSE 表的描述（计数），返回读掉了几个字节
fn read_fse(t: *Fse, src: []const u8, max_symbol: u32, max_log: u32) Error!usize {
    var b = FwdBits{ .s = src };
    const log = 5 + (b.read(4) catch |err| return err);
    if (log > max_log) return error.corrupt;
    var counts: [256]i16 = undefined;
    var remaining: i32 = ((1 as i32) << (log as u5)) + 1;
    var threshold: u32 = (1 as u32) << (log as u5);
    var nbits = log + 1;
    var s: u32 = 0;
    while (remaining > 1 and s <= max_symbol) {
        const max = (2 * threshold - 1) - (remaining as u32);
        var v: u32 = 0;
        const low = b.peek(nbits - 1);
        if ((low & (threshold - 1)) < max) {
            v = low & (threshold - 1);
            _ = b.read(nbits - 1) catch |err| return err;
        } else {
            v = b.peek(nbits) & (2 * threshold - 1);
            if (v >= threshold) v -= max;
            _ = b.read(nbits) catch |err| return err;
        }
        const count = (v as i32) - 1;
        remaining -= if (count < 0) -count else count;
        counts[s] = count as i16;
        s += 1;
        if (count == 0) {
            // 后面跟着“再有几个 0”的标记：每次 2 位，3 是还有
            while (true) {
                const rep = b.read(2) catch |err| return err;
                for (0..rep) |_| {
                    if (s > max_symbol) return error.corrupt;
                    counts[s] = 0;
                    s += 1;
                }
                if (rep != 3) break;
            }
        }
        while (remaining < (threshold as i32)) {
            nbits -= 1;
            threshold >>= 1;
        }
    }
    if (remaining != 1 or s > max_symbol + 1) return error.corrupt;
    build_fse(t, counts[0..s], log) catch |err| return err;
    return b.pos.div_ceil(8);
}

// RLE 模式：只有一个符号，状态一直是 0、不读位
fn fse_rle(t: *Fse, symbol: u8) void {
    t.log = 0;
    t.entries[0] = .{ .symbol };
}

// 预设的分布（RFC 8878 第 3.1.1.3.2.2 节）
const ll_default = [36]i16{ 4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1 };
const ml_default = [53]i16{ 1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1, -1, -1 };
const of_default = [29]i16{ 1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1 };

// 长度码的基数和额外位数
const ll_base = [36]u32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536 };
const ll_bits = [36]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
const ml_base = [53]u32{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051, 4099, 8195, 16387, 32771, 65539 };
const ml_bits = [53]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };

// ---------------------------------------------------------------- 霍夫曼

const HufEntry = struct {
    symbol: u8 = 0,
    nbits: u8 = 0,
};

const Huffman = struct {
    table: [2048]HufEntry = undefined,
    max_bits: u32 = 0,
};

// 权重 → 表：权重 w 的符号码长是 max_bits + 1 - w；按权重从小到大、同权重按符号排，依次占表里连续的一段
fn build_huffman(h: *Huffman, weights: []u8) Error!void {
    if (weights.len == 0 or weights.len > 255) return error.corrupt;
    var sum: u32 = 0;
    for (weights) |w| {
        if (w > 11) return error.corrupt;
        if (w > 0) sum += (1 as u32) << ((w - 1) as u5);
    }
    if (sum == 0 or sum >= 1 << 11) return error.corrupt;
    const max_bits = 32 - #clz(sum); // 下一个 2 的幂的位数
    const rest = ((1 as u32) << (max_bits as u5)) - sum;
    if (rest & (rest - 1) != 0) return error.corrupt; // 最后一个符号的权重要让它正好是 2 的幂
    const last_w = (32 - #clz(rest)) as u8;
    var all: [256]u8 = undefined;
    for (weights, 0..) |w, i| all[i] = w;
    all[weights.len] = last_w;
    const n = weights.len + 1;
    h.max_bits = max_bits;
    var pos: usize = 0;
    for (1 .. max_bits + 1) |w| {
        for (0..n) |s| {
            if (all[s] != w) continue;
            const len = (1 as usize) << ((w - 1) as u6);
            const e = HufEntry{ .symbol = s as u8, .nbits = #trunc(u8, max_bits + 1 - w) };
            for (pos .. pos + len) |k| h.table[k] = e;
            pos += len;
        }
    }
    if (pos != (1 as usize) << (max_bits as u6)) return error.corrupt;
}

// 霍夫曼树的描述，返回读掉了几个字节
fn read_huffman(h: *Huffman, src: []const u8) Error!usize {
    if (src.len == 0) return error.corrupt;
    const header = src[0];
    var weights: [256]u8 = undefined;
    var n: usize = 0;
    if (header >= 128) {
        n = header - 127;
        const bytes = n.div_ceil(2);
        if (src.len < 1 + bytes) return error.corrupt;
        for (0..n) |i| {
            const b = src[1 + i / 2];
            weights[i] = if (i % 2 == 0) b >> 4 else b & 15;
        }
        build_huffman(h, weights[0..n]) catch |err| return err;
        return 1 + bytes;
    }
    // FSE 压缩的权重：两个状态交替解，流用完时补上另一个状态的符号（RFC 8878 第 4.2.1.2 节）
    const size = header as usize;
    if (src.len < 1 + size) return error.corrupt;
    var t: Fse = .{};
    const used = read_fse(&t, src[1 .. 1 + size], 255, 6) catch |err| return err;
    var bits = RevBits.init(src[1 + used .. 1 + size]) catch |err| return err;
    var s1 = bits.read(t.log);
    var s2 = bits.read(t.log);
    bits.reload();
    while (true) {
        if (n >= 254) return error.corrupt;
        const e1 = t.entries[s1];
        weights[n] = e1.symbol;
        n += 1;
        if (bits.left() < e1.nbits) {
            weights[n] = t.entries[s2].symbol;
            n += 1;
            break;
        }
        s1 = e1.baseline + bits.read(e1.nbits);
        bits.reload();
        const e2 = t.entries[s2];
        weights[n] = e2.symbol;
        n += 1;
        if (bits.left() < e2.nbits) {
            weights[n] = t.entries[s1].symbol;
            n += 1;
            break;
        }
        s2 = e2.baseline + bits.read(e2.nbits);
        bits.reload();
    }
    build_huffman(h, weights[0..n]) catch |err| return err;
    return 1 + size;
}

// 一条霍夫曼流解出 out.len 个字面量。中间不查读没读过头：过了头 used 只会更大、回不到正好 64，最后一查就知道
fn decode_stream(h: *const Huffman, src: []const u8, out: []u8) Error!void {
    var bits = RevBits.init(src) catch |err| return err;
    const mb = h.max_bits;
    var i: usize = 0;
    // 四个一组，一组 reload 一次：四个符号最多 44 位
    while (i + 4 <= out.len) : (i += 4) {
        bits.reload();
        for (0..4) |k| {
            const e = h.table[bits.peek(mb)];
            bits.skip(e.nbits);
            out[i + k] = e.symbol;
        }
    }
    while (i < out.len) : (i += 1) {
        bits.reload();
        const e = h.table[bits.peek(mb)];
        bits.skip(e.nbits);
        out[i] = e.symbol;
    }
    if (!bits.finished()) return error.corrupt;
}

// ---------------------------------------------------------------- 解压

const State = enum { frame_header, block, checksum, done };

pub const Decompressor = struct {
    a: mem.Allocator,
    src: io.Reader,
    failure: ?Error = null,
    state: State = .frame_header,
    // 输入：一块一块整个读进来
    block: List(u8) = .{},
    // 输出：[rpos, win.len) 解了还没给出去，前面留 window 那么多的历史
    win: List(u8) = .{},
    rpos: usize = 0,
    frame_start: usize = 0, // 这个帧的输出从 win 的这里开始（偏移不能指到它前面）
    window: usize = 0,
    has_checksum: bool = false,
    xxh: hash.Xxh64,
    summed: usize = 0,
    last_block: bool = false,
    reps: [3]u32 = .{ 1, 4, 8 },
    huf: Huffman = .{},
    huf_valid: bool = false,
    ll: Fse = .{},
    of: Fse = .{},
    ml: Fse = .{},
    tables_valid: bool = false,
    literals: List(u8) = .{},
    frames: usize = 0, // 解完了几个帧（一个都没有就没了是 truncated，同 libzstd）
    content_size: ?u64 = null, // 帧头里写了的内容长度：解完要对得上
    frame_out: u64 = 0, // 这个帧解出了多少

    pub fn init(a: mem.Allocator, src: io.Reader) Decompressor {
        return .{ .a, .src, .xxh = hash.Xxh64.init(0) };
    }

    pub fn deinit(self: *Decompressor) void {
        self.block.deinit(self.a);
        self.win.deinit(self.a);
        self.literals.deinit(self.a);
    }

    pub fn reader(self: *Decompressor) io.Reader {
        return self as io.Reader;
    }

    pub fn read(self: *Decompressor, buf: []u8) io.Error!usize {
        if (buf.len == 0) return 0;
        while (self.rpos == self.win.items.len) {
            if (self.failure != null) return error.read_failed;
            if (self.state == .done) return 0;
            self.step() catch |e| {
                self.failure = e;
                return if (e == error.out_of_memory) error.out_of_memory else error.read_failed;
            };
        }
        const n = #min(buf.len, self.win.items.len - self.rpos);
        mem.copy(buf[0..n], self.win.items[self.rpos .. self.rpos + n]);
        self.rpos += n;
        return n;
    }

    fn read_full(self: *Decompressor, out: []u8) Error!void {
        var got: usize = 0;
        while (got < out.len) {
            const n = self.src.read(out[got..]) catch return error.read_failed;
            if (n == 0) return error.truncated;
            got += n;
        }
    }

    // 读得到第一个字节就是真；一个字节都没有是假（流完了）
    fn read_first(self: *Decompressor, out: []u8) Error!bool {
        const n = self.src.read(out[0..1]) catch return error.read_failed;
        if (n == 0) return false;
        self.read_full(out[1..]) catch |err| return err;
        return true;
    }

    fn step(self: *Decompressor) Error!void {
        // 给出去的都给了：历史只留一个窗口那么长
        if (self.rpos == self.win.items.len and self.win.items.len > 2 * self.window + max_block) {
            const keep = self.window;
            const cut = self.win.items.len - keep;
            mem.copy_forwards(self.win.items[0..keep], self.win.items[cut..]);
            self.win.items = self.win.items[0..keep];
            self.rpos = keep;
            self.summed -= cut;
            self.frame_start = if (self.frame_start > cut) self.frame_start - cut else 0;
        }
        switch (self.state) {
            .frame_header => self.frame_header() catch |err| return err,
            .block => self.next_block() catch |err| return err,
            .checksum => {
                var b: [4]u8 = undefined;
                self.read_full(&b) catch |err| return err;
                self.sum();
                const want = (b[0] as u32) | (b[1] as u32) << 8 | (b[2] as u32) << 16 | (b[3] as u32) << 24;
                if (#trunc(u32, self.xxh.final()) != want) return error.checksum_mismatch;
                self.state = .frame_header;
            },
            .done => {},
        }
    }

    fn sum(self: *Decompressor) void {
        const fresh = self.win.items[self.summed..];
        if (self.has_checksum) self.xxh.update(fresh);
        self.frame_out += fresh.len;
        self.summed = self.win.items.len;
    }

    fn frame_header(self: *Decompressor) Error!void {
        var m: [4]u8 = undefined;
        if (!(self.read_first(&m) catch |err| return err)) {
            if (self.frames == 0) return error.truncated;
            self.state = .done;
            return;
        }
        const mv = (m[0] as u32) | (m[1] as u32) << 8 | (m[2] as u32) << 16 | (m[3] as u32) << 24;
        if (mv & 0xfffffff0 == 0x184d2a50) {
            // skippable 帧：4 字节的长度，跳过
            var lb: [4]u8 = undefined;
            self.read_full(&lb) catch |err| return err;
            var len = (lb[0] as u32) | (lb[1] as u32) << 8 | (lb[2] as u32) << 16 | (lb[3] as u32) << 24;
            var junk: [256]u8 = undefined;
            while (len > 0) {
                const n = #min(len, 256);
                self.read_full(junk[0..n]) catch |err| return err;
                len -= n;
            }
            self.frames += 1;
            return;
        }
        if (mv != magic) return error.bad_magic;
        var d: [1]u8 = undefined;
        self.read_full(&d) catch |err| return err;
        const desc = d[0];
        if (desc & 0x08 != 0) return error.bad_frame_header; // 保留位
        const fcs_flag = desc >> 6;
        const single = desc & 0x20 != 0;
        self.has_checksum = desc & 0x04 != 0;
        const dict_bytes = [4]usize{ 0, 1, 2, 4 }[desc & 3];
        var window: u64 = 0;
        if (!single) {
            var w: [1]u8 = undefined;
            self.read_full(&w) catch |err| return err;
            const exp = (w[0] >> 3) as u64;
            const base = (1 as u64) << ((10 + exp) as u6);
            window = base + (base / 8) * ((w[0] & 7) as u64);
        }
        var dict: [4]u8 = .{ 0, 0, 0, 0 };
        self.read_full(dict[0..dict_bytes]) catch |err| return err;
        if (dict[0] | dict[1] | dict[2] | dict[3] != 0) return error.unsupported_dictionary;
        const fcs_bytes = [4]usize{ if (single) 1 else 0, 2, 4, 8 }[fcs_flag];
        var fb = #zero([8]u8);
        self.read_full(fb[0..fcs_bytes]) catch |err| return err;
        var fcs: u64 = 0;
        for (0..fcs_bytes) |i| fcs |= (fb[i] as u64) << ((8 * i) as u6);
        if (fcs_bytes == 2) fcs += 256;
        if (single) window = fcs;
        self.content_size = if (fcs_bytes > 0) fcs else null;
        self.frame_out = 0;
        if (window > max_window) return error.window_too_large;
        self.window = #max(window as usize, 1024);
        self.frame_start = self.win.items.len;
        self.summed = self.win.items.len;
        self.xxh = hash.Xxh64.init(0);
        self.reps = .{ 1, 4, 8 };
        self.huf_valid = false;
        self.tables_valid = false;
        self.last_block = false;
        self.state = .block;
    }

    fn next_block(self: *Decompressor) Error!void {
        if (self.last_block) {
            self.sum();
            if (self.content_size) |n| {
                if (n != self.frame_out) return error.corrupt; // 帧头说的长度和解出来的对不上
            }
            self.frames += 1;
            self.state = if (self.has_checksum) .checksum else .frame_header;
            return;
        }
        var h: [3]u8 = undefined;
        self.read_full(&h) catch |err| return err;
        const v = (h[0] as u32) | (h[1] as u32) << 8 | (h[2] as u32) << 16;
        self.last_block = v & 1 != 0;
        const typ = (v >> 1) & 3;
        const size = (v >> 3) as usize;
        const limit = #min(self.window, max_block);
        switch (typ) {
            0 => { // 原样
                if (size > limit) return error.corrupt;
                const at = self.win.items.len;
                self.win.ensure_capacity(self.a, at + size) catch return error.out_of_memory;
                self.win.items = self.win.items.ptr[0 .. at + size];
                self.read_full(self.win.items[at..]) catch |err| return err;
            },
            1 => { // 一个字节重复 size 次
                if (size > limit) return error.corrupt;
                var b: [1]u8 = undefined;
                self.read_full(&b) catch |err| return err;
                const at = self.win.items.len;
                self.win.ensure_capacity(self.a, at + size) catch return error.out_of_memory;
                self.win.items = self.win.items.ptr[0 .. at + size];
                for (self.win.items[at..]) |*x| x.* = b[0];
            },
            2 => {
                if (size > limit) return error.corrupt;
                self.block.ensure_capacity(self.a, size) catch return error.out_of_memory;
                self.block.items = self.block.items.ptr[0..size];
                self.read_full(self.block.items) catch |err| return err;
                self.compressed_block(self.block.items, limit) catch |err| return err;
            },
            else => return error.corrupt,
        }
        self.sum();
    }

    fn compressed_block(self: *Decompressor, src: []const u8, limit: usize) Error!void {
        const used = self.literals_section(src) catch |err| return err;
        self.sequences(src[used..], limit) catch |err| return err;
    }

    // 字面量的一段，解到 self.literals；返回读掉了几个字节
    fn literals_section(self: *Decompressor, src: []const u8) Error!usize {
        if (src.len == 0) return error.corrupt;
        const b0 = src[0];
        const typ = b0 & 3;
        const fmt = (b0 >> 2) & 3;
        var regen: usize = 0;
        var comp: usize = 0;
        var header: usize = 0;
        var streams: usize = 1;
        if (typ < 2) {
            // 原样 / RLE：大小 5、12、20 位
            if (fmt == 0 or fmt == 2) {
                regen = b0 >> 3;
                header = 1;
            } else if (fmt == 1) {
                if (src.len < 2) return error.corrupt;
                regen = (b0 >> 4) as usize | (src[1] as usize) << 4;
                header = 2;
            } else {
                if (src.len < 3) return error.corrupt;
                regen = (b0 >> 4) as usize | (src[1] as usize) << 4 | (src[2] as usize) << 12;
                header = 3;
            }
        } else {
            if (src.len < 3) return error.corrupt;
            var x: u64 = 0;
            const hb: usize = if (fmt < 2) 3 else if (fmt == 2) 4 else 5;
            if (src.len < hb) return error.corrupt;
            for (0..hb) |i| x |= (src[i] as u64) << ((8 * i) as u6);
            x >>= 4;
            const bits: u6 = if (fmt < 2) 10 else if (fmt == 2) 14 else 18;
            const mask = ((1 as u64) << bits) - 1;
            regen = (x & mask) as usize;
            comp = ((x >> bits) & mask) as usize;
            header = hb;
            streams = if (fmt == 0) 1 else 4;
        }
        if (regen > max_block) return error.corrupt;
        self.literals.ensure_capacity(self.a, regen + 16) catch return error.out_of_memory;
        self.literals.items = self.literals.items.ptr[0..regen];
        const out = self.literals.items;
        switch (typ) {
            0 => {
                if (src.len < header + regen) return error.corrupt;
                mem.copy(out, src[header .. header + regen]);
                return header + regen;
            },
            1 => {
                if (src.len < header + 1) return error.corrupt;
                for (out) |*o| o.* = src[header];
                return header + 1;
            },
            else => {
                if (src.len < header + comp) return error.corrupt;
                var data = src[header .. header + comp];
                if (typ == 2) {
                    const used = read_huffman(&self.huf, data) catch |err| return err;
                    self.huf_valid = true;
                    data = data[used..];
                } else if (!self.huf_valid) {
                    return error.corrupt; // 复用上一块的树，可是没有
                }
                if (streams == 1) {
                    decode_stream(&self.huf, data, out) catch |err| return err;
                } else {
                    if (data.len < 6) return error.corrupt;
                    const s1 = (data[0] as usize) | (data[1] as usize) << 8;
                    const s2 = (data[2] as usize) | (data[3] as usize) << 8;
                    const s3 = (data[4] as usize) | (data[5] as usize) << 8;
                    if (6 + s1 + s2 + s3 > data.len) return error.corrupt;
                    const part = regen.div_ceil(4);
                    if (part * 3 > regen) return error.corrupt;
                    var p: usize = 6;
                    const sizes = [4]usize{ s1, s2, s3, data.len - 6 - s1 - s2 - s3 };
                    for (0..4) |i| {
                        const lo = i * part;
                        const hi = if (i == 3) regen else lo + part;
                        decode_stream(&self.huf, data[p .. p + sizes[i]], out[lo..hi]) catch |err| return err;
                        p += sizes[i];
                    }
                }
                return header + comp;
            },
        }
    }

    // 一张序列的表：0 预设、1 RLE、2 FSE、3 复用上一块的；返回读掉了几个字节
    fn table(self: *Decompressor, t: *Fse, mode: u8, src: []const u8, defaults: []const i16, default_log: u32, max_symbol: u32, max_log: u32) Error!usize {
        switch (mode) {
            0 => {
                build_fse(t, defaults, default_log) catch |err| return err;
                return 0;
            },
            1 => {
                if (src.len == 0 or src[0] > max_symbol) return error.corrupt;
                fse_rle(t, src[0]);
                return 1;
            },
            2 => return read_fse(t, src, max_symbol, max_log),
            else => {
                if (!self.tables_valid) return error.corrupt;
                return 0;
            },
        }
    }

    fn sequences(self: *Decompressor, src: []const u8, limit: usize) Error!void {
        if (src.len == 0) return error.corrupt;
        var n: usize = src[0];
        var p: usize = 1;
        if (n >= 128) {
            if (src.len < 2) return error.corrupt;
            if (n == 255) {
                if (src.len < 3) return error.corrupt;
                n = (src[1] as usize) + ((src[2] as usize) << 8) + 0x7f00;
                p = 3;
            } else {
                n = ((n - 128) << 8) + src[1];
                p = 2;
            }
        }
        const lits = self.literals.items;
        var lit_pos: usize = 0;
        // 整块的输出先留够（后面再留 32 字节给按 16 字节一拷的），按指针写、最后再定长度
        const start = self.win.items.len;
        const end = start + limit;
        self.win.ensure_capacity(self.a, end + 32) catch return error.out_of_memory;
        const out = self.win.items.ptr;
        var op = start;
        if (n > 0) {
            if (p >= src.len) return error.corrupt;
            const modes = src[p];
            p += 1;
            if (modes & 3 != 0) return error.corrupt;
            p += (self.table(&self.ll, modes >> 6, src[p..], &ll_default, 6, 35, 9) catch |err| return err);
            p += (self.table(&self.of, (modes >> 4) & 3, src[p..], &of_default, 5, 31, 8) catch |err| return err);
            p += (self.table(&self.ml, (modes >> 2) & 3, src[p..], &ml_default, 6, 52, 9) catch |err| return err);
            self.tables_valid = true;
            if (p > src.len) return error.corrupt;
            var bits = RevBits.init(src[p..]) catch |err| return err;
            var ll_state = bits.read(self.ll.log);
            var of_state = bits.read(self.of.log);
            var ml_state = bits.read(self.ml.log);
            for (0..n) |i| {
                bits.reload();
                const lle = self.ll.entries[ll_state];
                const mle = self.ml.entries[ml_state];
                const ofe = self.of.entries[of_state]; // 三张表建的时候查过符号不超过各自的上限
                const of_val = ((1 as u32) << (ofe.symbol as u5)) + bits.read(ofe.symbol);
                const ml: usize = ml_base[mle.symbol] + bits.read(ml_bits[mle.symbol]);
                bits.reload();
                const ll: usize = ll_base[lle.symbol] + bits.read(ll_bits[lle.symbol]);
                // 偏移：大于 3 的减 3；1～3 是重复的偏移（字面量长度是 0 时往后挪一个，挪到 3 是第一个减 1）
                var offset: u32 = 0;
                if (of_val > 3) {
                    offset = of_val - 3;
                    self.reps = .{ offset, self.reps[0], self.reps[1] };
                } else {
                    const idx = of_val - 1 + (if (ll == 0) 1 else 0);
                    if (idx == 0) {
                        offset = self.reps[0];
                    } else if (idx == 3) {
                        if (self.reps[0] <= 1) return error.corrupt;
                        offset = self.reps[0] - 1;
                        self.reps = .{ offset, self.reps[0], self.reps[1] };
                    } else {
                        offset = self.reps[idx];
                        if (idx == 1) self.reps = .{ offset, self.reps[0], self.reps[2] } else self.reps = .{ offset, self.reps[0], self.reps[1] };
                    }
                }
                // 先拷字面量，再拷匹配
                if (ll > lits.len - lit_pos or ll > end - op) return error.corrupt;
                copy_wild(out + op, lits.ptr + lit_pos, ll);
                op += ll;
                lit_pos += ll;
                if (offset == 0 or offset > op - self.frame_start or offset > self.window or ml > end - op) return error.corrupt;
                copy_match(out, op, offset, ml);
                op += ml;
                // 不是最后一个：更新三个状态（字面量长度、匹配长度、偏移的顺序）
                if (i + 1 < n) {
                    ll_state = lle.baseline + bits.read(lle.nbits);
                    ml_state = mle.baseline + bits.read(mle.nbits);
                    of_state = ofe.baseline + bits.read(ofe.nbits);
                }
            }
            if (!bits.finished()) return error.corrupt;
        }
        // 最后剩下的字面量
        const rest = lits.len - lit_pos;
        if (rest > end - op) return error.corrupt;
        mem.copy(out[op .. op + rest], lits[lit_pos..]);
        self.win.items = out[0 .. op + rest];
    }
};

// 一次解完：data 是一个或几个帧，结果从 a 分配。
// 不经 read 一直解到完：没给出去过（rpos 是 0）就不挪窗口，win 里就是全部的输出，直接交出去（省一份缓冲和一遍拷贝）
pub fn decompress(a: mem.Allocator, data: []const u8) Error![]u8 {
    var src = io.BytesReader.init(data);
    var d = Decompressor.init(a, src.reader());
    const outcome: Error![]u8 = finish: {
        while (d.state != .done) (d.step() catch |err| break :finish err);
        break :finish d.win.to_owned_slice(a) catch break :finish error.out_of_memory;
    };
    d.deinit();
    return outcome;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

// tools/compress_fixtures.py 用 libzstd 压的：解出来的长度和 CRC32
const Fixture = struct {
    data: []const u8,
    len: usize,
    crc: u32,
};

const fixtures = [_]Fixture{
    .{ .data = #embed_file("testdata/text_l1.zst"), .len = 24000, .crc = 0x794ee658 },
    .{ .data = #embed_file("testdata/text_l19.zst"), .len = 24000, .crc = 0x794ee658 },
    .{ .data = #embed_file("testdata/text_fast.zst"), .len = 24000, .crc = 0x794ee658 },
    .{ .data = #embed_file("testdata/noise.zst"), .len = 2000, .crc = 0x102e713d },
    .{ .data = #embed_file("testdata/runs.zst"), .len = 6024, .crc = 0x17b1a07a },
    .{ .data = #embed_file("testdata/empty.zst"), .len = 0, .crc = 0x00000000 },
    .{ .data = #embed_file("testdata/two_frames.zst"), .len = 11024, .crc = 0x754cb11d },
    .{ .data = #embed_file("testdata/stream.zst"), .len = 24000, .crc = 0x794ee658 },
    .{ .data = #embed_file("testdata/big.zst"), .len = 140000, .crc = 0x3a01e07b },
    .{ .data = #embed_file("testdata/window_1k.zst"), .len = 210000, .crc = 0x30ff87ad },
};

test "zstd 解压：libzstd 压的各个级别、原样 / RLE 的块、空的、几个帧夹着 skippable 帧、流式没写内容长度、几块复用表、1 KiB 的窗口" {
    const a = testing.allocator();
    for (fixtures) |f| {
        const out = decompress(a, f.data) catch |err| return err;
        #expect(out.len == f.len) catch |err| { mem.free(a, out); return err; };
        #expect(hash.crc32(out) == f.crc) catch |err| { mem.free(a, out); return err; };
        mem.free(a, out);
    }
}

test "zstd 解压：当 Reader 一次读一个字节、一次读 7 个，和一次解完一样" {
    const a = testing.allocator();
    const f = fixtures[6];
    const whole = decompress(a, f.data) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        for ([_]usize{ 1, 7 }) |step| {
            var src = io.BytesReader.init(f.data);
            var d = Decompressor.init(a, src.reader());
            var got: List(u8) = .{};
            var buf: [7]u8 = undefined;
            while (true) {
                const n = d.read(buf[0..step]) catch |err| { got.deinit(a); d.deinit(); break :finish err; };
                if (n == 0) break;
                got.append_slice(a, buf[0..n]) catch |err| { got.deinit(a); d.deinit(); break :finish err; };
            }
            #expect(got.items == whole) catch |err| { got.deinit(a); d.deinit(); break :finish err; };
            got.deinit(a);
            d.deinit();
        }
        break :finish null;
    };
    mem.free(a, whole);
    if (failed_with) |failure_value| return failure_value;
}

// 解压出错的名字；没出错是 "ok"
fn fails(data: []const u8) []const u8 {
    const out = decompress(testing.allocator(), data) catch |e| return #error_name(e);
    mem.free(testing.allocator(), out);
    return "ok";
}

test "zstd 解压：坏数据报对原因" {
    const a = testing.allocator();
    const z = fixtures[3].data; // noise：原样的块、带校验
    #expect(fails("") == "truncated") catch |err| return err;
    #expect(fails(z[0 .. z.len / 2]) == "truncated") catch |err| return err;
    #expect(fails(&.{ 0x28, 0xb5, 0x2f, 0xfe, 0, 0 }) == "bad_magic") catch |err| return err;
    #expect(fails(&.{ 0x28, 0xb5, 0x2f, 0xfd, 0x01, 0x00, 0x07 }) == "unsupported_dictionary") catch |err| return err;
    #expect(fails(&.{ 0x28, 0xb5, 0x2f, 0xfd, 0x00, 0xf8 }) == "window_too_large") catch |err| return err;
    #expect(fails(&.{ 0x28, 0xb5, 0x2f, 0xfd, 0x08, 0x00 }) == "bad_frame_header") catch |err| return err;
    var bad: List(u8) = .{};
    const failed_with: ?anyerror = finish: {
        bad.append_slice(a, z) catch |err| break :finish err;
        bad.items[z.len / 2] ^= 1; // 原样的块里改一位：内容的校验对不上
        #expect(fails(bad.items) == "checksum_mismatch") catch |err| break :finish err;
        bad.items[z.len / 2] ^= 1;
        bad.append_slice(a, &.{ 1, 2, 3, 4 }) catch |err| break :finish err; // 帧后面多的字节当下一个帧的魔数
        #expect(fails(bad.items) == "bad_magic") catch |err| break :finish err;
        break :finish null;
    };
    bad.deinit(a);
    if (failed_with) |failure_value| return failure_value;
}

test "zstd 解压：带校验的帧里每个字节改一位，不崩；解得出来的要和原来一样" {
    const a = testing.allocator();
    const f = fixtures[6];
    var bad: List(u8) = .{};
    const failed_with: ?anyerror = finish: {
        bad.append_slice(a, f.data) catch |err| break :finish err;
        // 只改第一个帧（带校验）：后面那个帧没有校验，改了字面量是查不出来的
        const first = f.data.index_of(&.{ 0x5e, 0x2a, 0x4d, 0x18 }) orelse unreachable;
        for (0..first) |i| {
            bad.items[i] ^= (1 as u8) << ((i % 8) as u3);
            const out = decompress(a, bad.items) catch { bad.items[i] ^= (1 as u8) << ((i % 8) as u3); continue; };
            #expect(out.len == f.len and hash.crc32(out) == f.crc) catch |err| { mem.free(a, out); bad.items[i] ^= (1 as u8) << ((i % 8) as u3); break :finish err; };
            mem.free(a, out);
            bad.items[i] ^= (1 as u8) << ((i % 8) as u3);
        }
        break :finish null;
    };
    bad.deinit(a);
    if (failed_with) |failure_value| return failure_value;
}

fuzz "zstd 解压：任意字节不崩" |data| {
    const out = decompress(testing.allocator(), data) catch return;
    mem.free(testing.allocator(), out);
}
