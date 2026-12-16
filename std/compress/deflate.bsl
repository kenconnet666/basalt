//*
压缩成 deflate（RFC 1951），外面可以包 zlib / gzip。Compressor 包在一个 io.Writer 外面，自己也是 io.Writer：
写进来的攒在窗口里边找匹配边出块；flush 把到现在为止的都推出去（同 zlib 的 Z_SYNC_FLUSH：结束当前块、补一个空的不压缩块，
对面能解出到这里为止的全部）；finish 写最后一块和容器的尾，之后不能再写。

    var c = try compress.Compressor.init(a, file_writer, .{ .container = .gzip, .level = 6 });
    // 用完后调用 c.deinit()，提前返回也要释放。
    try c.writer().print($"…");
    try c.finish();

做法照 zlib（自己写的）：哈希链找匹配（窗口 32 KiB，级别 1～3 贪心、4～9 惰性求值，各级的参数同 zlib 的表）；
符号攒满一块（16K 个）出一块：动态码、固定码、不压缩三种算出位数挑最短的；码长限到 15 位（码长的码 7 位）用 miniz 的调整法。
级别 0 只出不压缩的块。
*//

import std.io;
import std.core.mem;
import std.core.hash;
import std.core.collections.{List};
import .format.{Container, window_len, min_match, max_match, end_of_block, length_base, length_extra, dist_base, dist_extra, precode_order, fixed_litlen_lens};

pub const Options = struct {
    level: u8 = 6, // 0（不压缩）～ 9（最慢、最小）
    container: Container = .raw,
};

// 各级的参数（同 zlib 的 configuration_table）：比这个长就少找一些、比这个短才试下一个位置更好、找到这么长就停、链最多走几步
const Config = struct { good: u32, lazy: u32, nice: u32, chain: u32, lazy_eval: bool };

const configs = [10]Config{
    .{ .good = 0, .lazy = 0, .nice = 0, .chain = 0, .lazy_eval = false },
    .{ .good = 4, .lazy = 4, .nice = 8, .chain = 4, .lazy_eval = false },
    .{ .good = 4, .lazy = 5, .nice = 16, .chain = 8, .lazy_eval = false },
    .{ .good = 4, .lazy = 6, .nice = 32, .chain = 32, .lazy_eval = false },
    .{ .good = 4, .lazy = 4, .nice = 16, .chain = 16, .lazy_eval = true },
    .{ .good = 8, .lazy = 16, .nice = 32, .chain = 32, .lazy_eval = true },
    .{ .good = 8, .lazy = 16, .nice = 128, .chain = 128, .lazy_eval = true },
    .{ .good = 8, .lazy = 32, .nice = 128, .chain = 256, .lazy_eval = true },
    .{ .good = 32, .lazy = 128, .nice = 258, .chain = 1024, .lazy_eval = true },
    .{ .good = 32, .lazy = 258, .nice = 258, .chain = 4096, .lazy_eval = true },
};

const wmask: usize = window_len - 1;
const half: u16 = 32768; // 滑窗时位置减掉的
const min_lookahead: usize = max_match + min_match + 1; // 找匹配要往后看这么多
const max_dist: usize = window_len - min_lookahead; // 再远的不找（滑窗以后还在窗口里）
const win_cap: usize = 2 * window_len;
const hash_bits: u32 = 15;
const hash_size: usize = 1 << 15;
const too_far: usize = 4096; // 长 3 的匹配比这还远就不如字面量
const max_syms: usize = 16384 - 1; // 一块最多这么多个符号
const pending_cap: usize = 64 * 1024;
const win_slack: usize = max_match + 16; // 输入快完时找匹配先比 strstart + 最好的长度那个字节、一次比 8 个，会读过窗口的末尾

// 长度 - 3 → 长度符号的序号（0..28）
const len_code = comptime make_len_code();

fn make_len_code() [256]u8 {
    var t: [256]u8 = undefined;
    for (0..29) |c| {
        const base = length_base[c] - 3;
        const n = (1 as u32) << (length_extra[c] as u5);
        for (0..n) |k| {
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
    head: []u16, // 哈希 → 最近的位置（0 是没有）
    prev: []u16, // 位置 → 同一个哈希的前一个位置
    // 惰性求值的状态
    match_len: u32 = min_match - 1,
    match_start: usize = 0,
    match_available: bool = false,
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

    pub fn init(a: mem.Allocator, dst: io.Writer, opts: Options) mem.Error!Compressor {
        const level = #min(opts.level, 9);
        const win = mem.alloc(a, u8, win_cap + win_slack) catch |err| return err; // 找匹配时会读过头（见 win_slack）
        const head = mem.alloc(a, u16, hash_size) catch |err| { mem.free(a, win); return err; };
        const prev = mem.alloc(a, u16, window_len) catch |err| { mem.free(a, head); mem.free(a, win); return err; };
        const syms = mem.alloc(a, u32, max_syms + 1) catch |err| { mem.free(a, prev); mem.free(a, head); mem.free(a, win); return err; };
        const pending = mem.alloc(a, u8, pending_cap) catch |err| { mem.free(a, syms); mem.free(a, prev); mem.free(a, head); mem.free(a, win); return err; };
        for (head) |*h| h.* = 0;
        mem.set(win, 0);
        return .{
            .a, .dst, .level, .cfg = configs[level], .container = opts.container,
            .check = if (opts.container == .zlib) 1 else 0, .win, .head, .prev, .syms, .pending,
        };
    }

    pub fn deinit(self: *Compressor) void {
        mem.free(self.a, self.win);
        mem.free(self.a, self.head);
        mem.free(self.a, self.prev);
        mem.free(self.a, self.syms);
        mem.free(self.a, self.pending);
    }

    // 当 io.Writer 用
    pub fn writer(self: *Compressor) io.Writer {
        return self as io.Writer;
    }

    pub fn write(self: *Compressor, bytes: []const u8) io.Error!void {
        if (self.finished) return error.write_failed;
        self.start() catch |err| return err;
        switch (self.container) {
            .raw => {},
            .zlib => self.check = hash.adler32_update(self.check, bytes),
            .gzip => self.check = hash.crc32_update(self.check, bytes),
        }
        self.total_in += bytes.len;
        var rest = bytes;
        while (rest.len > 0) {
            if (self.strstart + self.lookahead == win_cap) (self.slide() catch |err| return err);
            const n = #min(rest.len, win_cap - (self.strstart + self.lookahead));
            mem.copy(self.win[self.strstart + self.lookahead .. self.strstart + self.lookahead + n], rest[0..n]);
            self.lookahead += n;
            rest = rest[n..];
            self.process(false) catch |err| return err;
        }
    }

    // 到现在为止写进来的都推出去（结束当前块、补一个空的不压缩块），再让底下的 flush
    pub fn flush(self: *Compressor) io.Error!void {
        if (self.finished) return;
        self.start() catch |err| return err;
        self.process(true) catch |err| return err;
        self.flush_block(false) catch |err| return err;
        self.put(0, 3) catch |err| return err; // 空的不压缩块
        self.align_byte();
        self.put(0xffff0000, 32) catch |err| return err;
        self.drain() catch |err| return err;
        self.dst.flush() catch |err| return err;
    }

    // 写最后一块和容器的尾、推出去；之后不能再写
    pub fn finish(self: *Compressor) io.Error!void {
        if (self.finished) return;
        self.start() catch |err| return err;
        self.process(true) catch |err| return err;
        self.flush_block(true) catch |err| return err;
        self.align_byte();
        switch (self.container) {
            .raw => {},
            .zlib => {
                for (0..4) |i| (self.put((self.check >> ((24 - 8 * i) as u5)) & 0xff, 8) catch |err| return err);
            },
            .gzip => {
                self.put(self.check, 32) catch |err| return err;
                self.put(#trunc(u32, self.total_in), 32) catch |err| return err;
            },
        }
        self.drain() catch |err| return err;
        self.dst.flush() catch |err| return err;
        self.finished = true;
    }

    // 容器的头（第一次写的时候）
    fn start(self: *Compressor) io.Error!void {
        if (self.header_done) return;
        self.header_done = true;
        switch (self.container) {
            .raw => {},
            .zlib => {
                // CMF：deflate、32 KiB 的窗口；FLG：压缩级别的提示 + 校验位
                const flevel: u32 = if (self.level < 2) 0 else if (self.level < 6) 1 else if (self.level == 6) 2 else 3;
                var flg = flevel << 6;
                flg += 31 - (0x78 * 256 + flg) % 31;
                self.put(0x78, 8) catch |err| return err;
                self.put(flg, 8) catch |err| return err;
            },
            .gzip => {
                // 魔数、deflate、没有标志、时间 0、XFL（最慢的 2、最快的 4）、系统未知
                const xfl: u32 = if (self.level == 9) 2 else if (self.level == 1) 4 else 0;
                self.put(0x00088b1f, 32) catch |err| return err;
                self.put(0, 32) catch |err| return err;
                self.put(xfl, 8) catch |err| return err;
                self.put(255, 8) catch |err| return err;
            },
        }
    }

    // ------------------------------------------------ 窗口

    // 后一半挪到前一半：位置都减 32 KiB，挪出去的链断开
    fn slide(self: *Compressor) io.Error!void {
        if (self.level == 0) (self.flush_block(false) catch |err| return err); // 不压缩的块要用窗口里的原文
        mem.copy(self.win[0..window_len], self.win[window_len..win_cap]);
        self.strstart -= window_len;
        self.match_start -|= window_len;
        self.block_start -= window_len as i64;
        for (self.head) |*h| h.* = if (h.* >= half) h.* - half else 0;
        for (self.prev) |*p| p.* = if (p.* >= half) p.* - half else 0;
    }

    fn hash_at(self: *const Compressor, p: usize) usize {
        const w = mem.read(u32, self.win.ptr + p, .little) & 0xffffff; // 前 3 个字节
        return ((w *% 0x9e3779b1) >> (32 - hash_bits)) as usize;
    }

    // 把位置 p 插进它的哈希链，返回链上前一个位置（0 是没有）
    fn insert(self: *Compressor, p: usize) usize {
        const h = self.hash_at(p);
        const before = self.head[h];
        self.prev[p & wmask] = before;
        self.head[h] = p as u16;
        return before;
    }

    // 从 cur 起沿链找最长的匹配（比 best 长才算）：长度，起点放在 match_start
    fn longest(self: *Compressor, cur_in: usize, best_in: u32) u32 {
        var cur = cur_in;
        var best = best_in;
        var chain = self.cfg.chain;
        if (best >= self.cfg.good) chain >>= 2;
        const nice = #min(self.cfg.nice, self.lookahead as u32);
        const most = #min(max_match, self.lookahead as u32);
        const limit = if (self.strstart > max_dist) self.strstart - max_dist else 0;
        const w: [*]const u8 = self.win.ptr;
        const s = self.strstart;
        while (true) {
            // 先看最后一个字节：比当前最好的长不了的跳过
            if (w[cur + best] == w[s + best] and w[cur] == w[s] and w[cur + 1] == w[s + 1]) {
                var len: u32 = 0;
                while (len < most) {
                    const x = mem.read(u64, w + cur + len, .little) ^ mem.read(u64, w + s + len, .little); // 按小端：第一个不同的字节在低位
                    if (x != 0) {
                        len += (#ctz(x) / 8) as u32;
                        break;
                    }
                    len += 8;
                }
                if (len > most) len = most;
                if (len > best) {
                    self.match_start = cur;
                    best = len;
                    if (len >= nice) break;
                }
            }
            cur = self.prev[cur & wmask];
            chain -= 1;
            if (cur <= limit or chain == 0) break;
        }
        return best;
    }

    // ------------------------------------------------ 找匹配

    // 处理窗口里没处理的：all 为假时留下 min_lookahead 个（后面的数据可能接上更长的匹配）
    fn process(self: *Compressor, all: bool) io.Error!void {
        if (self.level == 0) {
            self.strstart += self.lookahead;
            self.lookahead = 0;
            return;
        }
        if (self.cfg.lazy_eval) return self.process_lazy(all);
        return self.process_greedy(all);
    }

    // 级别 1～3：找到匹配就用；短的匹配里的位置也插进链
    fn process_greedy(self: *Compressor, all: bool) io.Error!void {
        while (true) {
            if (self.lookahead < min_lookahead) {
                if (!all or self.lookahead == 0) return;
            }
            var head: usize = 0;
            if (self.lookahead >= min_match) head = self.insert(self.strstart);
            var len: u32 = 0;
            if (head != 0 and self.strstart - head <= max_dist) len = self.longest(head, min_match - 1);
            var full = false;
            if (len >= min_match) {
                full = self.tally_match((self.strstart - self.match_start) as u32, len);
                self.lookahead -= len;
                if (len <= self.cfg.lazy and self.lookahead >= min_match) {
                    for (1..len) |_| {
                        self.strstart += 1;
                        _ = self.insert(self.strstart);
                    }
                    self.strstart += 1;
                } else {
                    self.strstart += len;
                }
            } else {
                full = self.tally_lit(self.win[self.strstart]);
                self.lookahead -= 1;
                self.strstart += 1;
            }
            if (full) (self.flush_block(false) catch |err| return err);
        }
    }

    // 级别 4～9：找到匹配先不用，看下一个位置有没有更长的（惰性求值）
    fn process_lazy(self: *Compressor, all: bool) io.Error!void {
        while (true) {
            if (self.lookahead < min_lookahead) {
                if (!all or self.lookahead == 0) break;
            }
            var head: usize = 0;
            if (self.lookahead >= min_match) head = self.insert(self.strstart);
            const prev_len = self.match_len;
            const prev_start = self.match_start;
            self.match_len = min_match - 1;
            if (head != 0 and prev_len < self.cfg.lazy and self.strstart - head <= max_dist) {
                self.match_len = self.longest(head, prev_len);
                if (self.match_len == min_match and self.strstart - self.match_start > too_far) self.match_len = min_match - 1;
            }
            if (prev_len >= min_match and self.match_len <= prev_len) {
                // 前一个位置的匹配更好：用它，它覆盖的位置都插进链
                const max_insert = self.strstart + self.lookahead - min_match;
                const full = self.tally_match((self.strstart - 1 - prev_start) as u32, prev_len);
                self.lookahead -= prev_len - 1;
                var left = prev_len - 2;
                while (left > 0) : (left -= 1) {
                    self.strstart += 1;
                    if (self.strstart <= max_insert) _ = self.insert(self.strstart);
                }
                self.match_available = false;
                self.match_len = min_match - 1;
                self.strstart += 1;
                if (full) (self.flush_block(false) catch |err| return err);
            } else if (self.match_available) {
                // 前一个位置不如这一个：它出字面量（块到 strstart 为止，含它、不含这一个）
                if (self.tally_lit(self.win[self.strstart - 1])) (self.flush_block(false) catch |err| return err);
                self.strstart += 1;
                self.lookahead -= 1;
            } else {
                self.match_available = true;
                self.strstart += 1;
                self.lookahead -= 1;
            }
        }
        if (all and self.match_available) {
            _ = self.tally_lit(self.win[self.strstart - 1]); // 调用方接着出块
            self.match_available = false;
        }
    }

    // 记一个字面量；块满了是真（调用方把 strstart 挪过去以后出块：块的范围要含它）
    fn tally_lit(self: *Compressor, b: u8) bool {
        self.syms[self.nsyms] = b;
        self.nsyms += 1;
        self.litfreq[b] += 1;
        return self.nsyms == max_syms;
    }

    fn tally_match(self: *Compressor, dist: u32, len: u32) bool {
        self.syms[self.nsyms] = dist << 16 | (len - min_match);
        self.nsyms += 1;
        self.litfreq[257 + len_code[len - min_match] as usize] += 1;
        self.distfreq[dist_code(dist - 1)] += 1;
        return self.nsyms == max_syms;
    }

    // ------------------------------------------------ 出块

    // 这一块（block_start 到 strstart）用三种里最短的写出去
    fn flush_block(self: *Compressor, last: bool) io.Error!void {
        const stored_len = (self.strstart as i64) - self.block_start;
        if (!last and stored_len == 0 and self.nsyms == 0) return;
        if (self.level == 0) {
            self.emit_stored(last) catch |err| return err;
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
        for (&fixed_dist) |*l| l.* = 5;
        const fixed_bits = 3 + self.data_bits(fixed_lit[0..286], &fixed_dist);
        const can_store = self.block_start >= 0;
        // 不压缩：每 65535 个字节一块，每块 3 位的头、对齐（最多 7 位）、LEN 和 NLEN
        const nstored = if (stored_len == 0) 1 else stored_len.div_ceil(65535);
        const stored_bits = (stored_len as u64) * 8 + (nstored as u64) * (3 + 7 + 32);
        if (can_store and stored_bits <= #min(dyn_bits, fixed_bits)) {
            self.emit_stored(last) catch |err| return err;
        } else if (fixed_bits <= dyn_bits) {
            self.put(bfinal | 1 << 1, 3) catch |err| return err;
            var fl = Code{};
            mem.copy(&fl.lens, &fixed_lit);
            var fd = Code{};
            for (fd.lens[0..32]) |*l| l.* = 5;
            self.emit_syms(&fl, &fd) catch |err| return err;
        } else {
            self.put(bfinal | 2 << 1, 3) catch |err| return err;
            hdr.emit(self) catch |err| return err;
            self.emit_syms(&lit, &dist) catch |err| return err;
        }
        self.nsyms = 0;
        self.litfreq = #zero([286]u32);
        self.distfreq = #zero([30]u32);
        self.block_start = self.strstart as i64;
        self.drain() catch |err| return err;
    }

    // 这一块的符号用这两套码长要多少位（不含块头）
    fn data_bits(self: *const Compressor, lit: []const u8, dist: []const u8) u64 {
        var n: u64 = 0;
        for (0..286) |s| {
            const extra: u64 = if (s >= 257) length_extra[s - 257] else 0;
            n += (self.litfreq[s] as u64) * ((lit[s] as u64) + extra);
        }
        for (0..30) |d| n += (self.distfreq[d] as u64) * ((dist[d] as u64) + dist_extra[d]);
        return n;
    }

    fn emit_stored(self: *Compressor, last: bool) io.Error!void {
        var start = self.block_start as usize;
        const end = self.strstart;
        while (true) {
            const n = #min(end - start, 65535);
            const is_last = last and start + n == end;
            self.put(if (is_last) 1 else 0, 3) catch |err| return err;
            self.align_byte();
            self.put((n as u32) | (~(n as u32) & 0xffff) << 16, 32) catch |err| return err;
            self.drain_bits() catch |err| return err;
            self.out(self.win[start .. start + n]) catch |err| return err;
            start += n;
            if (start == end) break;
        }
    }

    fn emit_syms(self: *Compressor, lit: *Code, dist: *Code) io.Error!void {
        lit.make_codes();
        dist.make_codes();
        for (self.syms[0..self.nsyms]) |s| {
            const d = s >> 16;
            if (d == 0) {
                self.put(lit.codes[s & 0xff], lit.lens[s & 0xff]) catch |err| return err;
            } else {
                const l = s & 0xff;
                const lc = len_code[l] as u32;
                self.put(lit.codes[257 + lc], lit.lens[257 + lc]) catch |err| return err;
                if (length_extra[lc] != 0) (self.put(l + 3 - length_base[lc], length_extra[lc]) catch |err| return err);
                const dc = dist_code(d - 1);
                self.put(dist.codes[dc], dist.lens[dc]) catch |err| return err;
                if (dist_extra[dc] != 0) (self.put(d - dist_base[dc], dist_extra[dc]) catch |err| return err);
            }
            if (self.plen > pending_cap - 16) (self.drain() catch |err| return err);
        }
        self.put(lit.codes[end_of_block], lit.lens[end_of_block]) catch |err| return err;
    }

    // ------------------------------------------------ 位

    // 低位先出的 n 位（n ≤ 32）
    fn put(self: *Compressor, v: u32, n: u32) io.Error!void {
        self.bitbuf |= (v as u64) << (self.bitcount as u6);
        self.bitcount += n;
        if (self.bitcount >= 32) {
            if (self.plen + 4 > pending_cap) {
                self.dst.write(self.pending[0..self.plen]) catch |err| return err;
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
    fn drain_bits(self: *Compressor) io.Error!void {
        while (self.bitcount >= 8) {
            if (self.plen == pending_cap) {
                self.dst.write(self.pending[0..self.plen]) catch |err| return err;
                self.plen = 0;
            }
            self.pending[self.plen] = #trunc(u8, self.bitbuf);
            self.plen += 1;
            self.bitbuf >>= 8;
            self.bitcount -= 8;
        }
    }

    // 原样的字节（先对齐）
    fn out(self: *Compressor, bytes: []const u8) io.Error!void {
        self.drain() catch |err| return err;
        self.dst.write(bytes) catch |err| return err;
    }

    // pending 连位缓冲里的整字节写给底下（不够一个字节的留着）
    fn drain(self: *Compressor) io.Error!void {
        self.drain_bits() catch |err| return err;
        if (self.plen > 0) {
            self.dst.write(self.pending[0..self.plen]) catch |err| return err;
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
        for (self.lens) |l| count[l] += 1;
        count[0] = 0;
        var next = #zero([16]u32);
        var code: u32 = 0;
        for (1..16) |l| {
            code = (code + count[l - 1]) << 1;
            next[l] = code;
        }
        for (self.lens, 0..) |l, s| {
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
        for (0..19) |s| self.bits += (freq[s] as u64) * (self.pre.lens[s] as u64);
        self.bits += (freq[16] as u64) * 2 + (freq[17] as u64) * 3 + (freq[18] as u64) * 7;
    }

    fn add(self: *Header, sym: u32, extra: u32, freq: *[19]u32) void {
        self.items[self.nitems] = (sym | extra << 8) as u16;
        self.nitems += 1;
        freq[sym] += 1;
    }

    fn emit(self: *Header, c: *Compressor) io.Error!void {
        c.put(self.nlit - 257, 5) catch |err| return err;
        c.put(self.ndist - 1, 5) catch |err| return err;
        c.put(self.npre - 4, 4) catch |err| return err;
        for (0..self.npre) |k| (c.put(self.pre.lens[precode_order[k]], 3) catch |err| return err);
        self.pre.make_codes();
        for (self.items[0..self.nitems]) |it| {
            const sym = (it & 0xff) as u32;
            const extra = (it >> 8) as u32;
            c.put(self.pre.codes[sym], self.pre.lens[sym]) catch |err| return err;
            if (sym == 16) (c.put(extra, 2) catch |err| return err) else if (sym == 17) (c.put(extra, 3) catch |err| return err) else if (sym == 18) (c.put(extra, 7) catch |err| return err);
        }
    }
};

// 霍夫曼码长（不超过 max_len）：用到的符号按频率排好，两个队列建树（叶子一个、合并出来的一个，都是从小到大），
// 量出深度，超长的按 miniz 的办法调整（截到 max_len 再从短的里挪出码空间）。没有用到的符号码长是 0；
// 只用了一个符号（或者一个都没有，距离码）时给它长 1（解压的两边都认这种不完整的码）
fn build_lengths(freq: []const u32, max_len: u32, lens: []u8) void {
    for (lens) |*l| l.* = 0;
    var syms: [288]u16 = undefined;
    var n: usize = 0;
    for (freq, 0..) |f, s| {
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
    for (1..n) |i| {
        const s = syms[i];
        var j = i;
        while (j > 0 and freq[syms[j - 1]] > freq[s]) : (j -= 1) syms[j] = syms[j - 1];
        syms[j] = s;
    }
    var weight: [576]u64 = undefined;
    var parent: [576]u16 = undefined;
    for (0..n) |i| weight[i] = freq[syms[i]];
    var leaf: usize = 0;
    var inner = n;
    var next = n;
    while (next < 2 * n - 1) : (next += 1) {
        var pick: [2]usize = undefined;
        for (0..2) |k| {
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
    for (0..n) |i| num[#min(depth[i], 32)] += 1;
    for (max_len + 1 .. 33) |l| {
        num[max_len] += num[l];
        num[l] = 0;
    }
    var total: u64 = 0;
    for (1 .. max_len + 1) |l| total += (num[l] as u64) << ((max_len - l) as u6);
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
    for (1 .. max_len + 1) |l| {
        var c = num[l];
        while (c > 0) : (c -= 1) {
            k -= 1;
            lens[syms[k]] = l as u8;
        }
    }
}

// 一次压完：结果从 a 分配
pub fn compress(a: mem.Allocator, data: []const u8, opts: Options) mem.Error![]u8 {
    var out: List(u8) = .{};
    var w = io.ListWriter{ .list = &out, .a };
    var c = Compressor.init(a, w.writer(), opts) catch |err| { out.deinit(a); return err; };
    const outcome: mem.Error![]u8 = finish_value: {
        c.write(data) catch break :finish_value error.out_of_memory; // 写进 List 只会缺内存
        c.finish() catch break :finish_value error.out_of_memory;
        break :finish_value out.to_owned_slice(a);
    };
    c.deinit();
    if (outcome) |_| {} else |_| { out.deinit(a); }
    return outcome;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .inflate.{decompress, Decompressor};

// 像文字的数据：小词表里按 LCG 挑词（重复多、远近都有），n 个字节
fn words(a: mem.Allocator, n: usize, seed: u64) mem.Error![]u8 {
    const vocab = [_][]const u8{ "the ", "basalt ", "compiler ", "deflate ", "window ", "match ", "literal ", "huffman ", "block ", "编译器 ", "压缩 ", "stream ", "\n", ". ", "a ", "of " };
    var out: List(u8) = .{};
    const outcome: mem.Error![]u8 = finish_value: {
        var x = seed;
        while (out.items.len < n) {
            x = x *% 6364136223846793005 +% 1442695040888963407;
            out.append_slice(a, vocab[((x >> 33) % vocab.len) as usize]) catch |err| break :finish_value err;
        }
        out.items = out.items[0..n];
        break :finish_value out.to_owned_slice(a);
    };
    if (outcome) |_| {} else |_| { out.deinit(a); }
    return outcome;
}

fn noise(a: mem.Allocator, n: usize) mem.Error![]u8 {
    const out = mem.alloc(a, u8, n) catch |err| return err;
    var x: u64 = 12345;
    for (out) |*b| {
        x = x *% 6364136223846793005 +% 1442695040888963407;
        b.* = (x >> 56) as u8;
    }
    return out;
}

// 给完 data 以后再读就报错（代替“对面还没发，得等”）
const Gated = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn read(self: *Gated, buf: []u8) io.Error!usize {
        if (self.pos == self.data.len) return error.read_failed;
        const n = #min(buf.len, self.data.len - self.pos);
        mem.copy(buf[0..n], self.data[self.pos .. self.pos + n]);
        self.pos += n;
        return n;
    }
};

fn round_trip(a: mem.Allocator, data: []const u8, opts: Options) anyerror!usize {
    const packed = compress(a, data, opts) catch |err| return err;
    const back = decompress(a, packed, opts.container) catch |err| { mem.free(a, packed); return err; };
    const outcome: anyerror!usize = finish_value: {
        #expect(back == data) catch |err| break :finish_value err;
        break :finish_value packed.len;
    };
    mem.free(a, back);
    mem.free(a, packed);
    return outcome;
}

test "压缩：各级别、三种容器，空的、一个字节、文字、随机、长的重复、超过窗口的大输入，解回来一样" {
    const a = testing.allocator();
    const text = words(a, 24000, 1) catch |err| return err;
    const big = words(a, 300000, 2) catch |err| { mem.free(a, text); return err; };
    const rnd = noise(a, 70000) catch |err| { mem.free(a, big); mem.free(a, text); return err; };
    var runs: [9000]u8 = undefined;
    for (0..runs.len) |i| runs[i] = if (i < 3000) 'a' else if (i < 6000) "ab"[i % 2] else (i % 256) as u8;
    const inputs = [_][]const u8{ "", "x", text, big, rnd, &runs };
    for (0..10) |level| {
        for ([_]Container{ .raw, .zlib, .gzip }) |c| {
            for (inputs) |data| _ = round_trip(a, data, .{ .level = level as u8, .container = c }) catch |err| { mem.free(a, rnd); mem.free(a, big); mem.free(a, text); return err; };
        }
    }
    // 压得不比 zlib 差太多（同一段文字 zlib 9 级是 4833 字节，tools/compress_fixtures.py）；随机的数据不变大多少
    const t2 = words(a, 24000, 1) catch |err| { mem.free(a, rnd); mem.free(a, big); mem.free(a, text); return err; };
    const failed_with: ?anyerror = finish_value: {
        #expect((round_trip(a, t2, .{ .level = 9 }) catch |err| break :finish_value err) < 24000 / 3) catch |err| break :finish_value err;
        #expect((round_trip(a, rnd, .{ .level = 6 }) catch |err| break :finish_value err) < rnd.len + rnd.len / 100) catch |err| break :finish_value err;
        break :finish_value null;
    };
    mem.free(a, t2);
    mem.free(a, rnd);
    mem.free(a, big);
    mem.free(a, text);
    if (failed_with) |failure| return failure;
}

test "压缩：流式写（零碎的长度、中间 flush 几次），解回来一样；flush 以后的部分对面能先解出来" {
    const a = testing.allocator();
    const data = words(a, 100000, 3) catch |err| return err;
    const failed_with: ?anyerror = finish_value: {
        for ([_]u8{ 0, 1, 6, 9 }) |level| {
            var out: List(u8) = .{};
            var w = io.ListWriter{ .list = &out, .a };
            var c = Compressor.init(a, w.writer(), .{ .level, .container = .zlib }) catch |err| { out.deinit(a); break :finish_value err; };
            var pos: usize = 0;
            var step: usize = 1;
            var flushed_at: usize = 0;
            var flushed_len: usize = 0;
            while (pos < data.len) {
                const n = #min(step, data.len - pos);
                c.write(data[pos .. pos + n]) catch |err| { c.deinit(); out.deinit(a); break :finish_value err; };
                pos += n;
                step = step * 3 + 1;
                if (step > 20000) {
                    step = 7;
                    c.flush() catch |err| { c.deinit(); out.deinit(a); break :finish_value err; };
                    flushed_at = pos;
                    flushed_len = out.items.len;
                }
            }
            c.finish() catch |err| { c.deinit(); out.deinit(a); break :finish_value err; };
            const back = decompress(a, out.items, .zlib) catch |err| { c.deinit(); out.deinit(a); break :finish_value err; };
            #expect(back == data) catch |err| { mem.free(a, back); c.deinit(); out.deinit(a); break :finish_value err; };
            // 对面只发到 flush 为止、后面还没发（再读就是“得等”，这里当成出错）：到 flushed_at 为止的全部不用再读就解得出来
            var src = Gated{ .data = out.items[0..flushed_len] };
            var d = Decompressor.init(a, &src as io.Reader, .zlib) catch |err| { mem.free(a, back); c.deinit(); out.deinit(a); break :finish_value err; };
            var got: usize = 0;
            var buf: [4096]u8 = undefined;
            while (got < flushed_at) {
                const n = d.read(&buf) catch |err| { d.deinit(); mem.free(a, back); c.deinit(); out.deinit(a); break :finish_value err; };
                #expect(n != 0) catch |err| { d.deinit(); mem.free(a, back); c.deinit(); out.deinit(a); break :finish_value err; };
                #expect(buf[0..n] == data[got .. got + n]) catch |err| { d.deinit(); mem.free(a, back); c.deinit(); out.deinit(a); break :finish_value err; };
                got += n;
            }
            #expect(got == flushed_at) catch |err| { d.deinit(); mem.free(a, back); c.deinit(); out.deinit(a); break :finish_value err; };
            d.deinit();
            mem.free(a, back);
            c.deinit();
            out.deinit(a);
        }
        break :finish_value null;
    };
    mem.free(a, data);
    if (failed_with) |failure| return failure;
}

// 任意数据按几个级别压了再解回来一样（第一个字节挑级别和容器）
fuzz "压缩：任意数据压了再解回来一样" |data| {
    const a = testing.allocator();
    if (data.len == 0) return;
    const opts = Options{ .level = data[0] % 10, .container = if (data[0] / 10 % 3 == 0) .raw else if (data[0] / 10 % 3 == 1) .zlib else .gzip };
    _ = round_trip(a, data[1..], opts) catch |err| return err;
}
