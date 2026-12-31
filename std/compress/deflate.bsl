//*
压缩成 deflate（RFC 1951），外面可以包 zlib / gzip。Compressor 包在一个 io.Writer 外面，自己也是 io.Writer：
写进来的攒在窗口里边找匹配边出块；flush 把到现在为止的都推出去（同 zlib 的 Z_SYNC_FLUSH：结束当前块、补一个空的不压缩块，
对面能解出到这里为止的全部）；finish 写最后一块和容器的尾，之后不能再写。

    var c = try compress.Compressor.init(a, file_writer, .{ .container = .gzip, .level = 6 });
    // 用完后调用 c.deinit()，提前返回也要释放。
    try c.writer().print($"…");
    try c.finish();

做法照 libdeflate（自己写的，没有抄它的代码；窗口、flush 的规矩同 zlib）：四个字节一样的串成链、走几步挑最长的，只有三个字节一样的另记最近的一个
（窗口 32 KiB）。级别 1～4 找到就用，5 级起先看看下一个位置有没有更划算的（多几个字节、近多少，按大约省几位比），8、9 级再多看一个；
多短的匹配才算数按这一块里用到几种字节定（只有四种字母的 DNA，短的匹配不如字面量）；
每隔 512 个符号看一次字面量、匹配的比例变没变，变得多了就切开另起一块（代码里夹着图、文字接着表格：各用各的码）；
一块写成动态码、固定码、不压缩三种里最短的；码长限到 15 位（码长的码 7 位），超长的按 miniz 的办法调整。
级别 0 只出不压缩的块。
*//

import std.io;
import std.core.mem;
import std.core.hash;
import std.core.collections.{RawList};
import std.thread.tasks.{parallel_for, Pool};
import .format.{
    Container, window_len, min_match, max_match, end_of_block, length_base, length_extra, dist_base, dist_extra,
    precode_order, fixed_litlen_lens
};

pub const Options = struct {
    level: u8 = 6, // 0（不压缩）～ 9（最慢、最小）
    container: Container = .raw,
    pool: ?*Pool = null, // compress 用：大的切成几段一起压。每段带着前一段最后的 32 KiB 当历史，只大千分之一左右
};

// 各级的参数：走几步、找到这么长就不找了、先看后面几个位置再定（同 libdeflate 的表，第 1 级是自己的）
const Config = struct { chain: u32, nice: u32, wait: u32 };

const configs = [10]Config{
    .{ .chain = 0, .nice = 0, .wait = 0 },
    .{ .chain = 3, .nice = 8, .wait = 0 },
    .{ .chain = 6, .nice = 10, .wait = 0 },
    .{ .chain = 12, .nice = 14, .wait = 0 },
    .{ .chain = 16, .nice = 30, .wait = 0 },
    .{ .chain = 16, .nice = 30, .wait = 1 },
    .{ .chain = 35, .nice = 65, .wait = 1 },
    .{ .chain = 100, .nice = 130, .wait = 1 },
    .{ .chain = 300, .nice = max_match, .wait = 2 },
    .{ .chain = 600, .nice = max_match, .wait = 2 },
};

const wmask: usize = window_len - 1;
const half: u16 = 32768; // 滑窗时位置减掉的
const min_lookahead: usize = max_match + min_match + 1; // 找匹配要往后看这么多
const max_dist: usize = window_len - min_lookahead; // 再远的不找（滑窗以后还在窗口里）
const win_cap: usize = 2 * window_len;
const hash_bits: u32 = 16; // 四个字节的那张最多这么多位；三个字节的那张少一位
const too_far: usize = 8192; // 长 3 的匹配比这还远就不如字面量
const max_syms: usize = 50_000; // 一块最多这么多个符号
const max_block: i64 = 300_000; // 一块最多盖住多少输入
const pending_cap: usize = 64 * 1024;
const win_slack: usize = max_match + 16; // 输入快完时找匹配先比 strstart + 最好的长度那个字节、一次比 8 个，会读过窗口的末尾

// 该不该在这里切开另起一块：字面量按高两位和最低位分八种、短的和长的匹配两种，最近 512 个的比例和这一块前面的差得多就切（同 libdeflate）
const Split = struct {
    old: [10]u32 = #zero([10]u32),
    fresh: [10]u32 = #zero([10]u32),
    nold: u32 = 0,
    nfresh: u32 = 0,

    fn due(self: *const Split) bool { return self.nfresh >= 512; }

    // covered：这一块盖住了多少输入。不切的把新的并进旧的
    fn changed(self: *Split, covered: i64) bool {
        if (covered < 5000) return false;
        if (self.nold != 0) {
            var delta: u32 = 0; // 比例都乘上 nold * nfresh，不用除
            for a, b in self.old, self.fresh {
                delta += #abs((b * self.nold) as i64 - (a * self.nfresh) as i64) as u32;
            }
            const n = self.nold + self.nfresh;
            var cutoff = self.nfresh * 200 / 512 * self.nold;
            if (covered < 10_000 and n < 8192) cutoff += ((cutoff as u64) * (8192 - n) / 8192) as u32; // 太短的块码表划不来
            if (delta + (covered / 4096) as u32 * self.nold >= cutoff) return true;
        }
        for *a, *b in &self.old, &self.fresh { a.* += b.*; b.* = 0; }
        self.nold += self.nfresh;
        self.nfresh = 0;
        return false;
    }
};

// 长度 - 3 → 长度符号的序号（0..28）
const len_code = comptime make_len_code();

fn make_len_code() [256]u8 {
    var t: [256]u8 = undefined;
    for c in [0..29) {
        const base = length_base[c] - 3;
        const n = (1 as u32) << (length_extra[c] as u5);
        for k in [0..n) {
            if (base + k < 256) t[base + k] = c as u8;
        }
    }
    t[255] = 28; // 258 有自己的符号
    return t;
}

// 距离 - 1 → 距离符号（0..29）
fn dist_code(d: u32) u32 {
    if (d < 4) return d;
    const n = 31 - #clz(d);
    return 2 * n + ((d >> ((n - 1) as u5)) & 1);
}

// 从头起有几个字节一样，最多数到 most（会往后多读几个）
fn same(x: [*]const u8, y: [*]const u8, most: u32) u32 {
    var n: u32 = 0;
    while (n < most) : (n += 8) {
        const d = mem.read(u64, x + n, .little) ^ mem.read(u64, y + n, .little); // 按小端：第一个不同的字节在低位
        if (d != 0) return #min(n + (#ctz(d) / 8) as u32, most);
    }
    return most;
}

pub const Compressor = struct {
    a: mem.Allocator,
    dst: io.Writer,
    level: u8,
    cfg: Config,
    container: Container,
    check: u32 = 0,
    total_in: u64 = 0,
    header_done: bool = false,
    finished: bool = false,
    // 窗口：[0, strstart) 是看过的（往回找的历史），[strstart, strstart + lookahead) 是还没处理的
    win: []u8,
    strstart: usize = 0,
    lookahead: usize = 0,
    block_start: i64 = 0, // 这一块的输入从窗口里这一位开始（滑窗以后可能是负的：不能出不压缩的块了）
    cap: usize, // 窗口里放多少（不算 win_slack）：满了就滑
    head_shift: u5, // 哈希留高几位：32 - 表的位数
    near_shift: u5,
    head: []u16, // 四个字节的哈希 → 最近的位置（0 是没有）
    near: []u16, // 三个字节的哈希 → 最近的位置，不串链
    prev: []u16, // 位置 → 同一个哈希的前一个位置
    match_start: usize = 0, // longest 找到的在哪
    least: u32 = min_match, // 这一块里多长的匹配才算数
    recount: i64 = 0, // 这一块写到多长时重算 least
    split: Split = .{},
    // 这一块的符号：距离 << 16 | 字面量或长度 - 3（距离是 0 的是字面量）
    syms: []u32,
    nsyms: usize = 0,
    litfreq: [286]u32 = #zero([286]u32),
    distfreq: [30]u32 = #zero([30]u32),
    // 输出
    bitbuf: u64 = 0,
    bitcount: u32 = 0,
    pending: []u8,
    plen: usize = 0,

    pub fn init(a: mem.Allocator, dst: io.Writer, opts: Options) Compressor {
        return sized(a, dst, opts, win_cap);
    }

    // 一共写进来最多 total 个字节：表和缓冲照它开。几百字节的（HTTP 的小回应）按最大的开、清零，比压它还久
    fn sized(a: mem.Allocator, dst: io.Writer, opts: Options, total: usize) Compressor {
        const level = #min(opts.level, 9);
        const cap = #max(#min(total, win_cap), 64);
        const wide = 32 - #clz(cap as u32 - 1); // cap 是几位的数
        const head_bits = #min(wide, hash_bits);
        const win = mem.alloc(a, u8, cap + win_slack); // 找匹配时会读过头（见 win_slack）
        const head = mem.alloc(a, u16, (1 as usize) << (head_bits as u6));
        const near = mem.alloc(a, u16, (1 as usize) << ((head_bits - 1) as u6));
        const prev = mem.alloc(a, u16, #min(cap, window_len));
        const syms = mem.alloc(a, u32, #min(cap, max_syms) + 1);
        const pending = mem.alloc(a, u8, #min(cap + 1024, pending_cap));
        for t in [_][]u16{ head, near } { for *p in t { p.* = 0; } }
        mem.set(win, 0);
        return .{
            .a, .dst, .level, .cfg = configs[level], .container = opts.container,
            .check = if (opts.container == .zlib) 1 else 0, .win, .cap,
            .head_shift = (32 - head_bits) as u5, .near_shift = (33 - head_bits) as u5, .head, .near, .prev, .syms,
            .pending,
        };
    }

    @arena // 只放内存
    pub fn deinit(self: *Compressor) void {
        mem.free(self.a, self.win);
        mem.free(self.a, self.head);
        mem.free(self.a, self.near);
        mem.free(self.a, self.prev);
        mem.free(self.a, self.syms);
        mem.free(self.a, self.pending);
    }

    // 先给一段历史（前面已经出现过的，只看最后 32 KiB）：不写出去，后面的可以往回指。只能在第一次写之前
    fn prime(self: *Compressor, past: []const u8) void {
        const n = #min(past.len, window_len);
        mem.copy(self.win[0..n], past[past.len - n ..]);
        self.strstart = n;
        self.block_start = n as i64;
        if (self.level == 0) return;
        for i in [0 .. n -| 3) { _ = self.insert(i); }
    }

    // 当 io.Writer 用
    pub fn writer(self: *Compressor) io.Writer {
        return self as io.Writer;
    }

    pub fn write(self: *Compressor, bytes: []const u8) !void {
        if (self.finished) return error.write_failed;
        try self.start();
        switch (self.container) {
            .raw => {},
            .zlib => self.check = hash.adler32_update(self.check, bytes),
            .gzip => self.check = hash.crc32_update(self.check, bytes),
        }
        self.total_in += bytes.len;
        var rest = bytes;
        while (rest.len > 0) {
            if (self.strstart + self.lookahead == self.cap) (try self.slide());
            const n = #min(rest.len, self.cap - (self.strstart + self.lookahead));
            mem.copy(self.win[self.strstart + self.lookahead .. self.strstart + self.lookahead + n], rest[0..n]);
            self.lookahead += n;
            rest = rest[n..];
            try self.process(false);
        }
    }

    // 到现在为止写进来的都推出去（结束当前块、补一个空的不压缩块），再让底下的 flush
    pub fn flush(self: *Compressor) !void {
        if (self.finished) return;
        try self.start();
        try self.process(true);
        try self.flush_block(false);
        try self.put(0, 3); // 空的不压缩块
        self.align_byte();
        try self.put(0xffff0000, 32);
        try self.drain();
        try self.dst.flush();
    }

    // 写最后一块和容器的尾、推出去；之后不能再写
    pub fn finish(self: *Compressor) !void {
        if (self.finished) return;
        try self.start();
        try self.process(true);
        try self.flush_block(true);
        self.align_byte();
        try self.trailer();
        try self.drain();
        try self.dst.flush();
        self.finished = true;
    }

    // 容器的尾：校验和、原来多长
    fn trailer(self: *Compressor) !void {
        switch (self.container) {
            .raw => {},
            .zlib => {
                for i in [0..4) { (try self.put((self.check >> ((24 - 8 * i) as u5)) & 0xff, 8)); }
            },
            .gzip => {
                try self.put(self.check, 32);
                try self.put(#trunc(u32, self.total_in), 32);
            },
        }
    }

    // 容器的头（第一次写的时候）
    fn start(self: *Compressor) !void {
        if (self.header_done) return;
        self.header_done = true;
        switch (self.container) {
            .raw => {},
            .zlib => {
                // CMF：deflate、32 KiB 的窗口；FLG：压缩级别的提示 + 校验位
                const flevel: u32 = if (self.level < 2) 0 else if (self.level < 6) 1 else if (self.level == 6) 2 else 3;
                var flg = flevel << 6;
                flg += 31 - (0x78 * 256 + flg) % 31;
                try self.put(0x78, 8);
                try self.put(flg, 8);
            },
            .gzip => {
                // 魔数、deflate、没有标志、时间 0、XFL（最慢的 2、最快的 4）、系统未知
                const xfl: u32 = if (self.level == 9) 2 else if (self.level == 1) 4 else 0;
                try self.put(0x00088b1f, 32);
                try self.put(0, 32);
                try self.put(xfl, 8);
                try self.put(255, 8);
            },
        }
    }

    // ------------------------------------------------ 窗口

    // 后一半挪到前一半：位置都减 32 KiB，挪出去的链断开
    fn slide(self: *Compressor) !void {
        // 不压缩的块要用窗口里的原文，挪走以后就写不成了：压不动的（几乎全是字面量）趁还在先出掉
        const covered = (self.strstart as i64) - self.block_start;
        if (self.level == 0 or (self.block_start < window_len as i64 and (self.nsyms as i64) * 16 > covered * 15))
            (try self.flush_block(false));
        mem.copy(self.win[0..window_len], self.win[window_len..win_cap]);
        self.strstart -= window_len;
        self.block_start -= window_len as i64;
        for t in [_][]u16{ self.head, self.near, self.prev } { for *p in t { p.* -|= half; } }
    }

    // 同一个开头的前一个位置（0 是没有）：四个字节一样的那条链的头，三个字节一样的最近一个
    const Seen = struct { chain: usize, near: usize };

    // 四个字节的那张表里的哪一格、三个字节的那张里的哪一格
    fn spots(self: *const Compressor, p: usize) [2]usize {
        const w = mem.read(u32, self.win.ptr + p, .little);
        return .{
            ((w *% 0x9e3779b1) >> self.head_shift) as usize, (((w << 8) *% 0x9e3779b1) >> self.near_shift) as usize
        };
    }

    // 把位置 p 记进两张表，返回原来记着的。两张表比一级缓存大：过几个位置要用的先叫它取来
    fn insert(self: *Compressor, p: usize) Seen {
        const .{ a, b } = self.spots(p);
        const head = self.head.ptr;
        const near = self.near.ptr;
        const seen = Seen{ .chain = head[a], .near = near[b] };
        self.prev.ptr[p & wmask] = head[a];
        head[a] = p as u16;
        near[b] = p as u16;
        const .{ c, d } = self.spots(p + 4);
        #prefetch(head + c, .{ .rw = .write });
        #prefetch(near + d, .{ .rw = .write });
        return seen;
    }

    // 找比 best_in 长的匹配里最长的，至多走 steps 步：长度（没有更长的就是 best_in），起点放在 match_start。先看三个字节一样的那个。
    // 走一步先比四个字节：比当前最好的长一个的那个匹配，末尾这四个一定一样，绝大多数在这里就跳过
    fn longest(self: *Compressor, seen: Seen, best_in: u32, steps: u32) u32 {
        const s = self.strstart;
        const w: [*]const u8 = self.win.ptr;
        const prev: [*]const u16 = self.prev.ptr;
        const nice = #min(self.cfg.nice, self.lookahead as u32);
        const most = #min(max_match, self.lookahead as u32);
        const limit = if (s > max_dist) s - max_dist else 0;
        var best = best_in;
        if (best < min_match and seen.near != 0 and s - seen.near <= too_far) {
            const len = same(w + seen.near, w + s, most);
            if (len >= min_match) {
                self.match_start = seen.near;
                best = len;
                if (len >= nice) return best;
            }
        }
        var chain = steps;
        var cur = seen.chain;
        var from = (best -| 3) as usize; // 比哪四个：到第 best 个为止
        var tail = mem.read(u32, w + s + from, .little);
        while (cur > limit and chain != 0) : (chain -= 1) {
            if (mem.read(u32, w + cur + from, .little) == tail) {
                const len = same(w + cur, w + s, most);
                if (len > best) {
                    self.match_start = cur;
                    best = len;
                    if (len >= nice) break;
                    from = (best -| 3) as usize;
                    tail = mem.read(u32, w + s + from, .little);
                }
            }
            cur = prev[cur & wmask];
        }
        return best;
    }

    // ------------------------------------------------ 找匹配

    // 处理窗口里没处理的：all 为假时留下 min_lookahead 个（后面的数据可能接上更长的匹配）
    fn process(self: *Compressor, all: bool) !void {
        if (self.level == 0) {
            self.strstart += self.lookahead;
            self.lookahead = 0;
            return;
        }
        while (true) {
            if (self.lookahead < min_lookahead) {
                if (!all or self.lookahead == 0) return;
            }
            const covered = (self.strstart as i64) - self.block_start;
            if (covered >= self.recount) self.count_bytes(covered);
            const seen = self.note();
            const len = self.longest(seen, self.least - 1, self.cfg.chain);
            if (len < self.least) {
                self.tally_lit(self.win[self.strstart]);
                self.pass(1);
            } else self.take(len, self.strstart - self.match_start);
            const now = (self.strstart as i64) - self.block_start;
            if (self.nsyms >= max_syms - 1 or now >= max_block or (self.split.due() and self.split.changed(now)))
                (try self.flush_block(false));
        }
    }

    // 有个长 len、远 dist 的匹配从这里开始：先看下一个（再下一个）位置有没有更划算的，有就这里出字面量、换成它
    fn take(self: *Compressor, len0: u32, dist0: usize) void {
        var len = len0;
        var dist = dist0;
        var ahead: u32 = 0; // 已经往前看了几个位置
        again: while (len < self.cfg.nice and self.nsyms < max_syms - 4) {
            ahead = 0;
            for k in [1 .. self.cfg.wait + 1) {
                if (self.lookahead <= min_match + 1) break;
                self.pass(1);
                ahead = k;
                const next = self.longest(self.note(), len - 1, self.cfg.chain >> k as u5);
                if (next < len) continue;
                const far = self.strstart - self.match_start;
                // 多一个字节大约省四位，距离近一半省一位；为它多出的字面量也要算
                const gain = 4 * (next as i32 - len as i32) + (#clz(far as u32) as i32 - #clz(dist as u32) as i32);
                if (gain <= (if (k == 1) 2 else 6)) continue;
                for back in [0..k) { self.tally_lit(self.win[self.strstart - k as usize + back as usize]); }
                len = next;
                dist = far;
                ahead = 0;
                continue :again;
            }
            break;
        }
        self.tally_match(dist as u32, len);
        // 盖住的位置都记进表里（第 1 级图快：长的里面不记）
        const left = len - ahead;
        if (self.level == 1 and len > 6) return self.pass(left);
        self.pass(1);
        for _ in [1..left) { _ = self.note(); self.pass(1); }
    }

    // 眼前这个位置记进表里；剩下不到三个字节的不记
    fn note(self: *Compressor) Seen {
        return if (self.lookahead >= min_match) self.insert(self.strstart) else .{ .chain = 0, .near = 0 };
    }

    fn pass(self: *Compressor, n: u32) void {
        self.strstart += n;
        self.lookahead -= n;
    }

    // 这一块里用到几种字节：种类少的，短的匹配不如字面量。开头看后面 4 KB，写长了照已经出的字面量重算
    fn count_bytes(self: *Compressor, covered: i64) void {
        var kinds: u32 = 0;
        if (covered == 0) {
            var used = #splat([256]bool, false);
            for b in self.win[self.strstart .. self.strstart + #min(self.lookahead, 4096)] { used[b] = true; }
            for u in used { kinds += u as u32; }
            if (self.lookahead < 512) kinds = 256;
        } else {
            var all: u32 = 0;
            for f in self.litfreq[0..256] { all += f; }
            for f in self.litfreq[0..256] { kinds += (f > all >> 10) as u32; } // 千分之一都不到的不算
        }
        self.least = if (kinds < 6) 9
            else if (kinds < 8) 8
            else if (kinds < 10) 7
            else if (kinds < 16) 6
            else if (kinds < 45) 5
            else if (kinds < 80) 4 else min_match;
        if (self.cfg.chain < 16)
            self.least = #min(self.least, if (self.cfg.chain < 5) 4 else if (self.cfg.chain < 10) 5 else 7); // 走得少的找不着长的
        self.recount = #max(covered * 2, 10_000);
    }

    fn tally_lit(self: *Compressor, b: u8) void {
        self.syms[self.nsyms] = b;
        self.nsyms += 1;
        self.litfreq[b] += 1;
        self.split.fresh[(b >> 5 & 6 | b & 1) as usize] += 1;
        self.split.nfresh += 1;
    }

    fn tally_match(self: *Compressor, dist: u32, len: u32) void {
        self.syms[self.nsyms] = dist << 16 | (len - min_match);
        self.nsyms += 1;
        self.litfreq[257 + len_code[len - min_match] as usize] += 1;
        self.distfreq[dist_code(dist - 1)] += 1;
        self.split.fresh[if (len >= 9) 9 else 8] += 1;
        self.split.nfresh += 1;
    }

    // ------------------------------------------------ 出块

    // 这一块（block_start 到 strstart）用三种里最短的写出去
    fn flush_block(self: *Compressor, last: bool) !void {
        const stored_len = (self.strstart as i64) - self.block_start;
        if (!last and stored_len == 0 and self.nsyms == 0) return;
        if (self.level == 0) {
            try self.emit_stored(last);
            self.block_start = self.strstart as i64;
            return self.drain();
        }
        const bfinal: u32 = if (last) 1 else 0;
        self.litfreq[end_of_block] = 1;
        var lit = Code{};
        var dist = Code{};
        build_lengths(&self.litfreq, 15, &lit.lens);
        build_lengths(&self.distfreq, 15, &dist.lens);
        var hdr = Header{};
        hdr.prepare(&lit.lens, &dist.lens);
        const dyn_bits = 3 + hdr.bits + self.data_bits(&lit.lens, &dist.lens);
        const fixed_lit = fixed_litlen_lens();
        var fixed_dist: [30]u8 = undefined;
        for *l in &fixed_dist { l.* = 5; }
        const fixed_bits = 3 + self.data_bits(fixed_lit[0..286], &fixed_dist);
        const can_store = self.block_start >= 0;
        // 不压缩：每 65535 个字节一块，每块 3 位的头、对齐（最多 7 位）、LEN 和 NLEN
        const nstored = if (stored_len == 0) 1 else stored_len.div_ceil(65535);
        const stored_bits = (stored_len as u64) * 8 + (nstored as u64) * (3 + 7 + 32);
        if (can_store and stored_bits <= #min(dyn_bits, fixed_bits)) {
            try self.emit_stored(last);
        } else if (fixed_bits <= dyn_bits) {
            try self.put(bfinal | 1 << 1, 3);
            var fl = Code{};
            mem.copy(&fl.lens, &fixed_lit);
            var fd = Code{};
            for *l in fd.lens[0..32] { l.* = 5; }
            try self.emit_syms(&fl, &fd);
        } else {
            try self.put(bfinal | 2 << 1, 3);
            try hdr.emit(self);
            try self.emit_syms(&lit, &dist);
        }
        self.nsyms = 0;
        self.litfreq = #zero([286]u32);
        self.distfreq = #zero([30]u32);
        self.block_start = self.strstart as i64;
        self.recount = 0;
        self.split = .{};
        try self.drain();
    }

    // 这一块的符号用这两套码长要多少位（不含块头）
    fn data_bits(self: *const Compressor, lit: []const u8, dist: []const u8) u64 {
        var n: u64 = 0;
        for s in [0..286) {
            const extra: u64 = if (s >= 257) length_extra[s - 257] else 0;
            n += (self.litfreq[s] as u64) * ((lit[s] as u64) + extra);
        }
        for d in [0..30) { n += (self.distfreq[d] as u64) * ((dist[d] as u64) + dist_extra[d]); }
        return n;
    }

    fn emit_stored(self: *Compressor, last: bool) !void {
        var start = self.block_start as usize;
        const end = self.strstart;
        while (true) {
            const n = #min(end - start, 65535);
            const is_last = last and start + n == end;
            try self.put(if (is_last) 1 else 0, 3);
            self.align_byte();
            try self.put((n as u32) | (~(n as u32) & 0xffff) << 16, 32);
            try self.drain_bits();
            try self.out(self.win[start .. start + n]);
            start += n;
            if (start == end) break;
        }
    }

    fn emit_syms(self: *Compressor, lit: *Code, dist: *Code) !void {
        lit.make_codes();
        dist.make_codes();
        for s in self.syms[0..self.nsyms] {
            const d = s >> 16;
            if (d == 0) {
                try self.put(lit.codes[s & 0xff], lit.lens[s & 0xff]);
            } else {
                const l = s & 0xff;
                const lc = len_code[l] as u32;
                try self.put(lit.codes[257 + lc], lit.lens[257 + lc]);
                if (length_extra[lc] != 0) (try self.put(l + 3 - length_base[lc], length_extra[lc]));
                const dc = dist_code(d - 1);
                try self.put(dist.codes[dc], dist.lens[dc]);
                if (dist_extra[dc] != 0) (try self.put(d - dist_base[dc], dist_extra[dc]));
            }
            if (self.plen > self.pending.len - 16) (try self.drain());
        }
        try self.put(lit.codes[end_of_block], lit.lens[end_of_block]);
    }

    // ------------------------------------------------ 位

    // 低位先出的 n 位（n ≤ 32）
    fn put(self: *Compressor, v: u32, n: u32) !void {
        self.bitbuf |= (v as u64) << (self.bitcount as u6);
        self.bitcount += n;
        if (self.bitcount >= 32) {
            if (self.plen + 4 > self.pending.len) {
                try self.dst.write(self.pending[0..self.plen]);
                self.plen = 0;
            }
            #store(self.pending.ptr + self.plen, #bit_cast(#Vector(4, u8), #trunc(u32, self.bitbuf)));
            self.plen += 4;
            self.bitbuf >>= 32;
            self.bitcount -= 32;
        }
    }

    // 补 0 到字节边界
    fn align_byte(self: *Compressor) void {
        self.bitcount = (self.bitcount + 7) & ~(7 as u32);
    }

    // 位缓冲里的整字节放进 pending
    fn drain_bits(self: *Compressor) !void {
        while (self.bitcount >= 8) {
            if (self.plen == self.pending.len) {
                try self.dst.write(self.pending[0..self.plen]);
                self.plen = 0;
            }
            self.pending[self.plen] = #trunc(u8, self.bitbuf);
            self.plen += 1;
            self.bitbuf >>= 8;
            self.bitcount -= 8;
        }
    }

    // 原样的字节（先对齐）
    fn out(self: *Compressor, bytes: []const u8) !void {
        try self.drain();
        try self.dst.write(bytes);
    }

    // pending 连位缓冲里的整字节写给底下（不够一个字节的留着）
    fn drain(self: *Compressor) !void {
        try self.drain_bits();
        if (self.plen > 0) {
            try self.dst.write(self.pending[0..self.plen]);
            self.plen = 0;
        }
    }
};

// 一套码：码长和（低位先出的）码
const Code = struct {
    lens: [288]u8 = #zero([288]u8),
    codes: [288]u32 = #zero([288]u32),

    // 范式码，反过来（流里先出码的高位）
    fn make_codes(self: *Code) void {
        var count = #zero([16]u32);
        for l in self.lens { count[l] += 1; }
        count[0] = 0;
        var next = #zero([16]u32);
        var code: u32 = 0;
        for l in [1..16) {
            code = (code + count[l - 1]) << 1;
            next[l] = code;
        }
        for l, s in self.lens, [0..) {
            if (l != 0) {
                self.codes[s] = #bit_reverse(next[l]) >> ((32 - l) as u5);
                next[l] += 1;
            }
        }
    }
};

// 动态块的头：两套码长按游程编成码长的码（16 重复前一个 3～6 次、17 / 18 重复 0）
const Header = struct {
    nlit: u32 = 257,
    ndist: u32 = 1,
    npre: u32 = 4,
    items: [320]u16 = undefined, // 符号 | 额外位的值 << 8
    nitems: u32 = 0,
    pre: Code = .{},
    bits: u64 = 0,

    fn prepare(self: *Header, lit: []const u8, dist: []const u8) void {
        self.nlit = 286;
        while (self.nlit > 257 and lit[self.nlit - 1] == 0) self.nlit -= 1;
        self.ndist = 30;
        while (self.ndist > 1 and dist[self.ndist - 1] == 0) self.ndist -= 1;
        var lens: [316]u8 = undefined;
        mem.copy(lens[0..self.nlit], lit[0..self.nlit]);
        mem.copy(lens[self.nlit .. self.nlit + self.ndist], dist[0..self.ndist]);
        const n = self.nlit + self.ndist;
        var freq = #zero([19]u32);
        var i: u32 = 0;
        var prev: i32 = -1;
        while (i < n) {
            const cur = lens[i];
            var run: u32 = 1;
            while (i + run < n and lens[i + run] == cur) run += 1;
            i += run;
            if (cur == 0) {
                while (run >= 11) {
                    const r = #min(run, 138);
                    self.add(18, r - 11, &freq);
                    run -= r;
                }
                if (run >= 3) {
                    self.add(17, run - 3, &freq);
                    run = 0;
                }
            } else {
                if (cur as i32 != prev) {
                    self.add(cur, 0, &freq);
                    run -= 1;
                }
                while (run >= 3) {
                    const r = #min(run, 6);
                    self.add(16, r - 3, &freq);
                    run -= r;
                }
            }
            while (run > 0) : (run -= 1) self.add(cur, 0, &freq);
            prev = cur as i32;
        }
        build_lengths(&freq, 7, self.pre.lens[0..19]);
        self.npre = 19;
        while (self.npre > 4 and self.pre.lens[precode_order[self.npre - 1]] == 0) self.npre -= 1;
        self.bits = 5 + 5 + 4 + 3 * (self.npre as u64);
        for s in [0..19) { self.bits += (freq[s] as u64) * (self.pre.lens[s] as u64); }
        self.bits += (freq[16] as u64) * 2 + (freq[17] as u64) * 3 + (freq[18] as u64) * 7;
    }

    fn add(self: *Header, sym: u32, extra: u32, freq: *[19]u32) void {
        self.items[self.nitems] = (sym | extra << 8) as u16;
        self.nitems += 1;
        freq[sym] += 1;
    }

    fn emit(self: *Header, c: *Compressor) !void {
        try c.put(self.nlit - 257, 5);
        try c.put(self.ndist - 1, 5);
        try c.put(self.npre - 4, 4);
        for k in [0..self.npre) { (try c.put(self.pre.lens[precode_order[k]], 3)); }
        self.pre.make_codes();
        for it in self.items[0..self.nitems] {
            const sym = (it & 0xff) as u32;
            const extra = (it >> 8) as u32;
            try c.put(self.pre.codes[sym], self.pre.lens[sym]);
            if (sym == 16) (try c.put(extra, 2))
            else if (sym == 17) (try c.put(extra, 3))
            else if (sym == 18) (try c.put(extra, 7));
        }
    }
};

// 霍夫曼码长（不超过 max_len）：用到的符号按频率排好，两个队列建树（叶子一个、合并出来的一个，都是从小到大），
// 量出深度，超长的按 miniz 的办法调整（截到 max_len 再从短的里挪出码空间）。没有用到的符号码长是 0；
// 只用了一个符号（或者一个都没有，距离码）时给它长 1（解压的两边都认这种不完整的码）
pub fn build_lengths(freq: []const u32, max_len: u32, lens: []u8) void {
    for *l in lens { l.* = 0; }
    var syms: [288]u16 = undefined;
    var n: usize = 0;
    for f, s in freq, [0..) {
        if (f != 0) {
            syms[n] = s as u16;
            n += 1;
        }
    }
    if (n <= 1) {
        lens[if (n == 1) syms[0] as usize else 0] = 1;
        return;
    }
    // 按频率从小到大（插入排序：最多 286 个，几乎排好的居多）
    for i in [1..n) {
        const s = syms[i];
        var j = i;
        while (j > 0 and freq[syms[j - 1]] > freq[s]) : (j -= 1) syms[j] = syms[j - 1];
        syms[j] = s;
    }
    var weight: [576]u64 = undefined;
    var parent: [576]u16 = undefined;
    for i in [0..n) { weight[i] = freq[syms[i]]; }
    var leaf: usize = 0;
    var inner = n;
    var next = n;
    while (next < 2 * n - 1) : (next += 1) {
        var pick: [2]usize = undefined;
        for k in [0..2) {
            if (leaf < n and (inner >= next or weight[leaf] <= weight[inner])) {
                pick[k] = leaf;
                leaf += 1;
            } else {
                pick[k] = inner;
                inner += 1;
            }
        }
        weight[next] = weight[pick[0]] + weight[pick[1]];
        parent[pick[0]] = next as u16;
        parent[pick[1]] = next as u16;
    }
    // 深度：根在最后，往前每个节点比它的父节点深一层（weight 拿来存深度）
    var depth: [576]u32 = undefined;
    depth[2 * n - 2] = 0;
    var x = 2 * n - 2;
    while (x > 0) {
        x -= 1;
        depth[x] = depth[parent[x]] + 1;
    }
    // 每种码长几个；超过 max_len 的先算成 max_len，再从短的里挪码空间直到刚好铺满
    var num = #zero([33]u32);
    for i in [0..n) { num[#min(depth[i], 32)] += 1; }
    for l in [max_len + 1 .. 33) {
        num[max_len] += num[l];
        num[l] = 0;
    }
    var total: u64 = 0;
    for l in [1 .. max_len + 1) { total += (num[l] as u64) << ((max_len - l) as u6); }
    const full = (1 as u64) << (max_len as u6);
    while (total > full) {
        num[max_len] -= 1;
        var l = max_len - 1;
        while (l > 0) : (l -= 1) {
            if (num[l] != 0) {
                num[l] -= 1;
                num[l + 1] += 2;
                break;
            }
        }
        total -= 1;
    }
    // 频率高的给短的码长：从排好的最后一个往前
    var k = n;
    for l in [1 .. max_len + 1) {
        var c = num[l];
        while (c > 0) : (c -= 1) {
            k -= 1;
            lens[syms[k]] = l as u8;
        }
    }
}

const piece: usize = 256 * 1024; // 并行时一段多大

/// 一次压完：结果从 a 分配。给了 pool、有两段以上的分段一起压，解出来一样
@also_called("zlib", "gzip", "deflate", "gz_compress")
pub fn compress(a: mem.Allocator, data: []const u8, opts: Options) ![]u8 {
    if (opts.pool) |pool| { if (data.len >= 2 * piece) return compress_on(pool, a, data, opts); }
    var out: RawList(u8) = .{};
    errdefer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    var c = Compressor.sized(a, w.writer(), opts, data.len);
    defer c.deinit();
    c.write(data) catch return error.out_of_memory; // 写进 List 只会缺内存
    c.finish() catch return error.out_of_memory;
    return out.to_owned_slice(a);
}

// 分段压：每段是一截不带容器的流，前面的几段用 flush 收在字节边界上，首尾相接就是一条完整的
fn compress_on(pool: *Pool, a: mem.Allocator, data: []const u8, opts: Options) ![]u8 {
    const heap = mem.c_allocator(); // a 可能是一块区：几个线程不能一起用
    const parts = mem.try_alloc(heap, RawList(u8), data.len.div_ceil(piece)) catch return error.out_of_memory;
    defer mem.free(heap, parts);
    for *p in parts { p.* = .{}; }
    defer { for *p in parts { p.deinit(heap); } }
    var failed: u32 = 0;
    parallel_for(pool, parts.len + 1, .{}, |r| => {
        for i in [r.start..r.end) {
            if (i == parts.len) continue;
            const from = i * piece;
            var w = io.ListWriter{ .list = &parts[i], .a = heap };
            var c = Compressor.init(heap, w.writer(), .{ .level = opts.level });
            defer c.deinit();
            c.prime(data[0..from]);
            const last = i + 1 == parts.len;
            c.write(data[from..#min(from + piece, data.len)]) catch { #atomic_store(&failed, 1, .relaxed); };
            (if (last) c.finish() else c.flush()) catch { #atomic_store(&failed, 1, .relaxed); };
        }
    });
    if (failed != 0) return error.out_of_memory;
    // 容器的头和尾：借一个不写内容的 Compressor
    var out: RawList(u8) = .{};
    errdefer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    var c = Compressor.init(a, w.writer(), opts);
    defer c.deinit();
    c.start() catch return error.out_of_memory;
    c.drain() catch return error.out_of_memory;
    for *p in parts { out.append_slice(a, p.items); }
    c.check = switch (opts.container) {
        .raw => 0, .zlib => hash.adler32_update(1, data), .gzip => hash.crc32_update(0, data)
    };
    c.total_in = data.len;
    c.trailer() catch return error.out_of_memory;
    c.drain() catch return error.out_of_memory;
    return out.to_owned_slice(a);
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .inflate.{decompress, Decompressor};

test "分段并行压的解出来一样，只大一点点" {
    const a = testing.allocator();
    const pool = try Pool.init(a, .{ .threads = 4 });
    defer pool.deinit();
    const data = words(a, 3 * piece + 12345, 7);
    defer mem.free(a, data);
    for container in [_]Container{ .raw, .zlib, .gzip } {
        for level in [_]u8{ 0, 1, 6 } {
            const one = try compress(a, data, .{ .level, .container });
            defer mem.free(a, one);
            const many = try compress(a, data, .{ .level, .container, .pool });
            defer mem.free(a, many);
            const back = try decompress(a, many, container);
            defer mem.free(a, back);
            try #expect(back == data);
            try #expect(many.len < one.len + one.len / 50 + 64);
        }
    }
}

// 像文字的数据：小词表里按 LCG 挑词（重复多、远近都有），n 个字节
fn words(a: mem.Allocator, n: usize, seed: u64) []u8 {
    const vocab = [_][]const u8{
        "the ", "basalt ", "compiler ", "deflate ", "window ", "match ", "literal ", "huffman ", "block ", "编译器 ",
        "压缩 ", "stream ", "\n", ". ", "a ", "of "
    };
    var out: RawList(u8) = .{};
    var x = seed;
    while (out.items.len < n) {
        x = x *% 6364136223846793005 +% 1442695040888963407;
        out.append_slice(a, vocab[((x >> 33) % vocab.len) as usize]);
    }
    out.items = out.items[0..n];
    return out.to_owned_slice(a);
}

fn noise(a: mem.Allocator, n: usize) []u8 {
    const out = mem.alloc(a, u8, n);
    var x: u64 = 12345;
    for *b in out {
        x = x *% 6364136223846793005 +% 1442695040888963407;
        b.* = (x >> 56) as u8;
    }
    return out;
}

// 给完 data 以后再读就报错（代替“对面还没发，得等”）
const Gated = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn read(self: *Gated, buf: []u8) !usize {
        if (self.pos == self.data.len) return error.read_failed;
        const n = #min(buf.len, self.data.len - self.pos);
        mem.copy(buf[0..n], self.data[self.pos .. self.pos + n]);
        self.pos += n;
        return n;
    }
};

fn round_trip(a: mem.Allocator, data: []const u8, opts: Options) !usize {
    const packed = try compress(a, data, opts);
    defer mem.free(a, packed);
    const back = try decompress(a, packed, opts.container);
    defer mem.free(a, back);
    try #expect(back == data);
    return packed.len;
}

test "压缩：各级别、三种容器，空的、一个字节、文字、随机、长的重复、超过窗口的大输入，解回来一样" {
    const a = testing.allocator();
    const text = words(a, 24000, 1);
    defer mem.free(a, text);
    const big = words(a, 300000, 2);
    defer mem.free(a, big);
    const rnd = noise(a, 70000);
    defer mem.free(a, rnd);
    var runs: [9000]u8 = undefined;
    for i in [0..runs.len) { runs[i] = if (i < 3000) 'a' else if (i < 6000) "ab"[i % 2] else (i % 256) as u8; }
    const inputs = [_][]const u8{ "", "x", text, big, rnd, &runs };
    for level in [0..10) {
        for c in ([_]Container{ .raw, .zlib, .gzip }) {
            for data in inputs { _ = try round_trip(a, data, .{ .level = level as u8, .container = c }); }
        }
    }
    // 压得不比 zlib 差太多（同一段文字 zlib 9 级是 4833 字节，tools/gen/compress_fixtures.py）；随机的数据不变大多少
    const t2 = words(a, 24000, 1);
    defer mem.free(a, t2);
    try #expect((try round_trip(a, t2, .{ .level = 9 })) < 24000 / 3);
    try #expect((try round_trip(a, rnd, .{ .level = 6 })) < rnd.len + rnd.len / 100);
}

test "压缩：流式写（零碎的长度、中间 flush 几次），解回来一样；flush 以后的部分对面能先解出来" {
    const a = testing.allocator();
    const data = words(a, 100000, 3);
    defer mem.free(a, data);
    for level in ([_]u8{ 0, 1, 6, 9 }) {
        var out: RawList(u8) = .{};
        defer out.deinit(a);
        var w = io.ListWriter{ .list = &out, .a };
        var c = Compressor.init(a, w.writer(), .{ .level, .container = .zlib });
        defer c.deinit();
        var pos: usize = 0;
        var step: usize = 1;
        var flushed_at: usize = 0;
        var flushed_len: usize = 0;
        while (pos < data.len) {
            const n = #min(step, data.len - pos);
            try c.write(data[pos .. pos + n]);
            pos += n;
            step = step * 3 + 1;
            if (step > 20000) {
                step = 7;
                try c.flush();
                flushed_at = pos;
                flushed_len = out.items.len;
            }
        }
        try c.finish();
        const back = try decompress(a, out.items, .zlib);
        defer mem.free(a, back);
        try #expect(back == data);
        // 对面只发到 flush 为止、后面还没发（再读就是“得等”，这里当成出错）：到 flushed_at 为止的全部不用再读就解得出来
        var src = Gated{ .data = out.items[0..flushed_len] };
        var d = Decompressor.init(a, &src as io.Reader, .zlib);
        defer d.deinit();
        var got: usize = 0;
        var buf: [4096]u8 = undefined;
        while (got < flushed_at) {
            const n = try d.read(&buf);
            try #expect(n != 0);
            try #expect(buf[0..n] == data[got .. got + n]);
            got += n;
        }
        try #expect(got == flushed_at);
    }
}

// 任意数据按几个级别压了再解回来一样（第一个字节挑级别和容器）
fuzz "压缩：任意数据压了再解回来一样" |data| {
    const a = testing.allocator();
    if (data.len == 0) return;
    const opts = Options{
        .level = data[0] % 10,
        .container = if (data[0] / 10 % 3 == 0) .raw else if (data[0] / 10 % 3 == 1) .zlib else .gzip
    };
    _ = try round_trip(a, data[1..], opts);
}
