//*
解压 deflate（RFC 1951），外面可以包 zlib / gzip。Decompressor 包在一个 io.Reader 外面，自己也是 io.Reader：要多少解多少，
需要输入时从里面读（阻塞版、协程里都行）。读到坏数据时 read 报 error.read_failed，原因在 failure 里（Error 的哪一种）。

    var d = try compress.Decompressor.init(a, file_reader, .gzip);
    // 用完后调用 d.deinit()，提前返回也要释放。
    const n = try d.reader().read(&buf);

做法（参考 libdeflate，自己写的）：64 位的位缓冲、输入够 8 个字节时一次载入 8 个（不分支）；霍夫曼表一级主表加子表，
表项里带着码长、额外位数和基数，一次查表出字面量 / 长度 / 距离；输出窗口里够放一个最长的匹配才开始解下一个符号
（匹配不会拆开，不用记解到一半的状态），匹配按 16 / 8 字节一拷（距离够远时），超出的几个字节落在窗口的余量里。
*//

import std.io;
import std.core.mem;
import std.core.hash;
import std.core.collections.{List, RawList};
import .lz.{copy_match};
import .format.{
    Container, window_len, max_match, length_base, length_extra, dist_base, dist_extra, precode_order,
    fixed_litlen_lens, gzip_fhcrc, gzip_fextra, gzip_fname, gzip_fcomment
};

// 表项（u32）：
//   0..3   这一项吃掉的位数（码长；子表指针是主表的位数，子表里的是码长减去主表的位数）
//   4..7   额外位数（子表指针是子表的位数）
//   8..10  种类
//   16..31 值：字面量、长度 / 距离的基数、码长的码的符号、子表的起点
const k_literal: u32 = 0;
const k_base: u32 = 1; // 长度或者距离：基数 + 额外位
const k_end: u32 = 2;
const k_sub: u32 = 3;
const k_bad: u32 = 4;

fn entry(kind: u32, value: u32, len: u32, extra: u32) u32 {
    return value << 16 | kind << 8 | extra << 4 | len;
}

fn kind_of(e: u32) u32 {
    return (e >> 8) & 7;
}

// x 的低 n 位（n ≤ 32）
fn low(x: u64, n: u32) u32 {
    return (x & (((1 as u64) << (n as u6)) - 1)) as u32;
}

// 主表的位数和带上子表最多要几项（zlib 的 enough 算的：288 个符号、最长 15 位）
const litlen_bits: u32 = 11;
const litlen_enough: usize = 2342;
const dist_bits: u32 = 8;
const dist_enough: usize = 402;
const precode_bits: u32 = 7;

const Tables = struct {
    litlen: [litlen_enough]u32,
    dist: [dist_enough]u32,
    precode: [128]u32,
};

const Code = enum { precode, litlen, dist };

// 符号 sym 的表项（码长先填 0，建表时填上）
fn sym_entry(comptime code: Code, sym: u32) u32 {
    switch (code) {
        .precode => return entry(k_literal, sym, 0, 0),
        .litlen => {
            if (sym < 256) return entry(k_literal, sym, 0, 0);
            if (sym == 256) return entry(k_end, 0, 0, 0);
            if (sym < 286) return entry(k_base, length_base[sym - 257], 0, length_extra[sym - 257]);
            return entry(k_bad, 0, 0, 0);
        },
        .dist => {
            if (sym < 30) return entry(k_base, dist_base[sym], 0, dist_extra[sym]);
            return entry(k_bad, 0, 0, 0);
        },
    }
}

// 按码长建解码表：主表 2^bits 项，码长超过 bits 的同一个前缀接一张子表（放在主表后面）。
// 码超额都不行；不完整的只在全空（距离码全是 0）、或者只有一个长 1 的码时可以，而且码长的码不行（同 zlib）
fn build(comptime code: Code, table: []u32, lens: []const u8, bits: u32) !void {
    var count = #zero([16]u32);
    for l in lens { count[l] += 1; }
    count[0] = 0;
    var left: i32 = 1;
    var max_len: u32 = 0;
    for l in [1..16) {
        left = left * 2 - (count[l] as i32);
        if (left < 0) return error.bad_code_lengths;
        if (count[l] != 0) max_len = l as u32;
    }
    const main_len = (1 as usize) << (bits as u6);
    if (left > 0) {
        if (code == .precode or max_len > 1) return error.bad_code_lengths;
        for *t in table[0..main_len] { t.* = entry(k_bad, 0, 1, 0); } // 全空，或者一个长 1 的码占一半
    }
    // 按（码长，符号）排好：范式码就是按这个顺序一个个加一
    var offs = #zero([17]u32);
    for l in [1..16) { offs[l + 1] = offs[l] + count[l]; }
    var sorted: [288]u16 = undefined;
    for l, sym in lens, [0..) {
        if (l != 0) {
            sorted[offs[l]] = sym as u16;
            offs[l] += 1;
        }
    }
    var remain = count; // 每种码长还没放的
    var codeword: u32 = 0; // 范式码（高位在前）
    var cur_len: u32 = 0;
    var sub_prefix: u32 = 0xFFFFFFFF;
    var sub_start: u32 = 0;
    var sub_bits: u32 = 0;
    var next_free = main_len as u32;
    const n = (count[1]
        + count[2]
        + count[3]
        + count[4]
        + count[5]
        + count[6]
        + count[7]
        + count[8]
        + count[9]
        + count[10]
        + count[11]
        + count[12]
        + count[13]
        + count[14]
        + count[15]);
    for sym16 in sorted[0..n] {
        const sym = sym16 as u32;
        const len = lens[sym] as u32;
        if (cur_len != 0) codeword += 1;
        if (len > cur_len) {
            codeword <<= (len - cur_len) as u5;
            cur_len = len;
        }
        const rev = reverse_bits(codeword, len); // 流里先来的是码的高位：表按低位在前的位查
        const e = sym_entry(code, sym);
        if (len <= bits) {
            var j = rev;
            while (j < main_len) : (j += (1 as u32) << (len as u5)) table[j] = e | len;
        } else {
            const prefix = rev & ((main_len as u32) - 1);
            if (prefix != sub_prefix) {
                // 新的子表：这个前缀底下的码正好铺满它，位数从剩下的各种码长算
                sub_prefix = prefix;
                sub_bits = len - bits;
                var used = remain[len];
                while (used < ((1 as u32) << (sub_bits as u5))) {
                    sub_bits += 1;
                    used = (used << 1) + remain[bits + sub_bits];
                }
                sub_start = next_free;
                next_free += (1 as u32) << (sub_bits as u5);
                if (next_free as usize > table.len) return error.bad_code_lengths; // 不会发生（enough 够）
                table[prefix] = entry(k_sub, sub_start, bits, sub_bits);
            }
            var j = rev >> (bits as u5);
            while (j < ((1 as u32) << (sub_bits as u5))) : (j += (1 as u32) << ((len - bits) as u5))
                table[sub_start + j] = e | (len - bits);
        }
        remain[len] -= 1;
    }
}

fn reverse_bits(code: u32, len: u32) u32 {
    return #bit_reverse(code) >> ((32 - len) as u5);
}

// 状态：头、块头、不压缩的块、霍夫曼编码的块、尾、（gzip）看后面还有没有成员、完了
const State = enum { header, block_header, stored, huffman, trailer, next_member, done };

// 慢路解一个符号的结果：接着解、块结束了、先停下（要等底下读）
const Step = enum { next, end, wait };

const in_len: usize = 64 * 1024;
const keep_back: usize = 8; // 换输入缓冲时留下前一段最后 8 个字节（位缓冲里最多 8 个，流结束时要退回去）
const slack: usize = 32; // 匹配按块拷，最多多写这么多
const win_room: usize = max_match + slack; // 窗口末尾空着的：放得下一个最长的匹配
const win_len: usize = 128 * 1024 + win_room;
// 输入缓冲、窗口都从小的开始，不够再长：几百字节的一段（git 的对象、PNG 的小块、HTTP 的小回应）不必为它要两百 KB
const first_in: usize = 4 * 1024;
const first_win: usize = 8 * 1024;
const slide_at: usize = 2 * window_len; // 开始解之前超过这里就把最后 32 KiB 挪到前面

pub const Decompressor = struct {
    a: mem.Allocator,
    src: ?io.Reader, // 没有：整个流就在 in_buf 里（from_bytes）
    container: Container,
    failure: ?anyerror = null, // 读到坏数据（read 报了 read_failed）的原因
    own_in: []u8, // 自己的输入缓冲；from_bytes 的没有
    in_buf: []const u8, // 从这里读
    in_pos: usize = keep_back,
    in_end: usize = keep_back,
    in_eof: bool = false,
    bitbuf: u64 = 0, // 低位先用；bitsleft 以上的位可能是预先载入的后面的字节（同样的值，再或上去不变）
    bitsleft: u32 = 0,
    overread: u32 = 0, // 输入完了以后垫进位缓冲的 0 字节数：吃到它们就是数据没完
    win: []u8, // 输出窗口：[rpos, wpos) 解了还没给出去，前面留着往回找的历史
    limit: usize, // 解到窗口的这里就停：后面留着 win_room
    wpos: usize = 0,
    rpos: usize = 0,
    hist_floor: usize = 0, // 这个成员从窗口里这一位开始，距离不能指到它前面
    summed: usize = 0, // 校验和算到窗口的这一位
    member_out: u64 = 0, // 这个成员解出了多少（gzip 的尾要对）
    check: u32 = 0, // zlib 的 Adler-32 / gzip 的 CRC-32
    state: State = .header,
    last_block: bool = false,
    stored_left: u32 = 0,
    fixed_built: bool = false, // 表里现在是固定码的
    tables: *Tables,

    pub fn init(a: mem.Allocator, src: io.Reader, container: Container) Decompressor {
        const in_buf = mem.alloc(a, u8, first_in);
        return .{
            .a, .src, .container, .own_in = in_buf, .in_buf,
            .win = mem.alloc(a, u8, first_win + win_room), .limit = first_win, .tables = mem.create(a, Tables)
        };
    }

    /// 压缩的流整个在内存里：直接从那里读，不抄一遍（data 要一直在）。expect：知道解开有多大的话写上，窗口一次给够
    @also_called("from_slice", "init_bytes", "of")
    pub fn from_bytes(a: mem.Allocator, data: []const u8, container: Container, expect: usize = 0) Decompressor {
        const size = if (expect == 0) first_win else #min(expect + 1, win_len - win_room);
        return .{
            .a,
            .src = null,
            .container,
            .own_in = &.{},
            .in_buf = data,
            .in_pos = 0,
            .in_end = data.len,
            .in_eof = true,
            .win = mem.alloc(a, u8, size + win_room), .limit = size, .tables = mem.create(a, Tables)
        };
    }

    @arena // 只放内存
    pub fn deinit(self: *Decompressor) void {
        mem.free(self.a, self.own_in);
        mem.free(self.a, self.win);
        mem.destroy(self.a, self.tables);
    }

    // 当 io.Reader 用
    pub fn reader(self: *Decompressor) io.Reader {
        return self as io.Reader;
    }

    // 读进 buf；0 是流完了。坏数据是 error.read_failed（原因在 failure）
    pub fn read(self: *Decompressor, buf: []u8) !usize {
        if (buf.len == 0) return 0;
        while (self.rpos == self.wpos) {
            if (self.failure != null) return error.read_failed;
            if (self.state == .done) return 0;
            self.fill() catch |e| {
                self.failure = e;
                return if (e == error.out_of_memory) error.out_of_memory else error.read_failed;
            };
        }
        const n = #min(buf.len, self.wpos - self.rpos);
        mem.copy(buf[0..n], self.win[self.rpos .. self.rpos + n]);
        self.rpos += n;
        return n;
    }

    // 流结束以后底下的 Reader 里多读进来、还没用的字节（流后面接着别的数据时用）
    pub fn rest(self: *const Decompressor) []const u8 {
        return self.in_buf[self.in_pos..self.in_end];
    }

    // 解一段（给出去的都给完了才调）：窗口后面不够就把最后 32 KiB 挪到前面
    fn fill(self: *Decompressor) !void {
        if (self.wpos >= slide_at) {
            const shift = self.wpos - window_len;
            mem.copy(self.win[0..window_len], self.win[shift..self.wpos]);
            self.wpos = window_len;
            self.rpos = window_len;
            self.summed = window_len;
            self.hist_floor = if (self.hist_floor > shift) self.hist_floor - shift else 0;
        } else if (self.wpos >= self.limit) { // 小窗口满了：换大的
            const win = try mem.try_alloc(self.a, u8, #min(self.limit * 4 + win_room, win_len));
            mem.copy(win[0..self.wpos], self.win[0..self.wpos]);
            mem.free(self.a, self.win);
            self.win = win;
            self.limit = win.len - win_room;
        }
        // 在能停下的地方（块头、符号开头、不压缩的块里、成员之间），要等底下读、窗口里又有解出来的：先停下交出去
        // （对面 sync flush 过的数据后面可能还没发：不能为了多看几位卡在 read 上）
        while (self.wpos < self.limit) {
            switch (self.state) {
                .header => try self.header(),
                .block_header => {
                    if (!self.last_block and self.wpos > self.rpos and self.would_block(3)) break;
                    try self.block_header();
                },
                .stored => if (!(try self.stored())) break,
                .huffman => if (!(try self.huffman())) break,
                .trailer => try self.trailer(),
                .next_member => {
                    if (self.wpos > self.rpos and self.would_block(1)) break;
                    try self.next_member();
                },
                .done => break,
            }
        }
        self.sum();
    }

    // 位缓冲里不够 n 位、输入缓冲里的也不够，底下又还没读完：再要就得等 read
    fn would_block(self: *const Decompressor, n: u32) bool {
        return !self.in_eof and (self.bitsleft as usize) + 8 * (self.in_end - self.in_pos) < n as usize;
    }

    // 校验和算到 wpos
    fn sum(self: *Decompressor) void {
        const out = self.win[self.summed..self.wpos];
        self.member_out += out.len;
        switch (self.container) {
            .raw => {},
            .zlib => self.check = hash.adler32_update(self.check, out),
            .gzip => self.check = hash.crc32_update(self.check, out),
        }
        self.summed = self.wpos;
    }

    // ------------------------------------------------ 位

    // 输入缓冲用完了：留下最后 8 个字节，后面从底下读
    fn refill_input(self: *Decompressor) !void {
        if (self.in_eof) return;
        const last = self.in_buf[self.in_end - keep_back .. self.in_end];
        if (self.in_end == self.own_in.len and self.own_in.len < in_len) { // 上一次读满了，后面多半还长：换大的
            const more = try mem.try_alloc(self.a, u8, in_len);
            mem.copy(more[0..keep_back], last);
            mem.free(self.a, self.own_in);
            self.own_in = more;
        } else mem.move(self.own_in[0..keep_back], last);
        self.in_buf = self.own_in;
        const n = self.src.!.read(self.own_in[keep_back..]) catch return error.read_failed;
        self.in_pos = keep_back;
        self.in_end = keep_back + n;
        if (n == 0) self.in_eof = true;
    }

    // 位缓冲里至少 n 位（n ≤ 56）；输入完了垫 0（吃到垫的由 check_overread 查出来）
    fn need(self: *Decompressor, n: u32) !void {
        while (self.bitsleft < n) (try self.pull_byte());
    }

    // 补一个字节进位缓冲（输入缓冲空了从底下读，读完了垫 0）
    fn pull_byte(self: *Decompressor) !void {
        if (self.in_pos == self.in_end) (try self.refill_input());
        if (self.in_pos < self.in_end) {
            self.bitbuf |= (self.in_buf[self.in_pos] as u64) << (self.bitsleft as u6);
            self.in_pos += 1;
        } else {
            self.overread += 1;
            if (self.overread > 8) return error.truncated;
        }
        self.bitsleft += 8;
    }

    fn check_overread(self: *const Decompressor) !void {
        if (self.bitsleft < self.overread * 8) return error.truncated;
    }

    // 取 n 位（n ≤ 32，先 need 过）
    fn take(self: *Decompressor, n: u32) u32 {
        const v = low(self.bitbuf, n);
        self.bitbuf >>= n as u6;
        self.bitsleft -= n;
        return v;
    }

    fn bits(self: *Decompressor, n: u32) !u32 {
        try self.need(n);
        const v = self.take(n);
        try self.check_overread();
        return v;
    }

    fn byte(self: *Decompressor) !u8 {
        return (try self.bits(8)) as u8;
    }

    // 跳到字节边界
    fn align_byte(self: *Decompressor) void {
        _ = self.take(self.bitsleft & 7);
    }

    // ------------------------------------------------ 容器

    fn header(self: *Decompressor) !void {
        self.hist_floor = self.wpos;
        self.member_out = 0;
        switch (self.container) {
            .raw => {},
            .zlib => {
                const cmf = try self.byte();
                const flg = try self.byte();
                // 方法 8（deflate）、窗口不超过 32 KiB、校验位、不用预设字典
                if (cmf & 15 != 8 or cmf >> 4 > 7 or ((cmf as u32) * 256 + flg) % 31 != 0 or flg & 0x20 != 0)
                    return error.bad_header;
                self.check = 1;
            },
            .gzip => try self.gzip_header(),
        }
        self.state = .block_header;
    }

    fn gzip_header(self: *Decompressor) !void {
        var crc: u32 = 0;
        var head: [10]u8 = undefined;
        for i in [0..10) {
            head[i] = try self.byte();
            if (i < 2 and head[i] != ([2]u8{ 0x1f, 0x8b })[i]) return error.bad_header; // 短得读不满十个的别说成缺一截
        }
        crc = hash.crc32_update(crc, &head);
        if (head[2] != 8 or head[3] & 0xe0 != 0) return error.bad_header;
        const flags = head[3];
        var one: [1]u8 = undefined; // 头里后面的字节一个个读、一个个算进校验
        if (flags & gzip_fextra != 0) {
            var n: u32 = 0;
            for i in [0..2) {
                one[0] = try self.byte();
                crc = hash.crc32_update(crc, &one);
                n |= (one[0] as u32) << ((8 * i) as u5);
            }
            while (n > 0) : (n -= 1) {
                one[0] = try self.byte();
                crc = hash.crc32_update(crc, &one);
            }
        }
        for f in ([_]u8{ gzip_fname, gzip_fcomment }) {
            if (flags & f != 0) {
                while (true) {
                    one[0] = try self.byte();
                    crc = hash.crc32_update(crc, &one);
                    if (one[0] == 0) break;
                }
            }
        }
        if (flags & gzip_fhcrc != 0) {
            const lo = (try self.byte()) as u32;
            const hi = (try self.byte()) as u32;
            if ((lo | hi << 8) != crc & 0xffff) return error.bad_header;
        }
        self.check = 0;
    }

    fn trailer(self: *Decompressor) !void {
        self.sum();
        self.align_byte();
        switch (self.container) {
            .raw => {},
            .zlib => {
                var want: u32 = 0;
                for _ in [0..4) { want = want << 8 | ((try self.byte()) as u32); }
                if (want != self.check) return error.checksum_mismatch;
            },
            .gzip => {
                var crc: u32 = 0;
                var size: u32 = 0;
                for i in [0..4) { crc |= ((try self.byte()) as u32) << ((8 * i) as u5); }
                for i in [0..4) { size |= ((try self.byte()) as u32) << ((8 * i) as u5); }
                if (crc != self.check) return error.checksum_mismatch;
                if (size != #trunc(u32, self.member_out)) return error.size_mismatch;
            },
        }
        // 位缓冲里还有的整字节退回输入缓冲（换缓冲时留了 8 个字节，退得回去）
        const back = self.bitsleft / 8 - self.overread;
        self.in_pos -= back;
        self.bitbuf = 0;
        self.bitsleft = 0;
        self.overread = 0;
        self.state = if (self.container == .gzip) .next_member else .done;
    }

    // gzip 后面还有数据就是下一个成员；补的零跳过（磁带、按块存的会补齐，gzip 命令也跳）
    fn next_member(self: *Decompressor) !void {
        if (self.in_pos == self.in_end) (try self.refill_input());
        while (self.in_pos < self.in_end and self.in_buf[self.in_pos] == 0) self.in_pos += 1;
        if (self.in_pos == self.in_end and !self.in_eof) return; // 这一段全是零：再要一段
        if (self.in_pos < self.in_end) {
            self.state = .header;
            self.last_block = false;
        } else {
            self.state = .done;
        }
    }

    // ------------------------------------------------ 块

    fn block_header(self: *Decompressor) !void {
        if (self.last_block) {
            self.state = .trailer;
            return;
        }
        const h = try self.bits(3);
        self.last_block = h & 1 != 0;
        switch (h >> 1) {
            0 => {
                self.align_byte();
                const len = try self.bits(16);
                const nlen = try self.bits(16);
                if (len != ~nlen & 0xffff) return error.bad_stored_length;
                self.stored_left = len;
                self.state = .stored;
            },
            1 => {
                if (!self.fixed_built) {
                    const lens = fixed_litlen_lens();
                    try build(.litlen, &self.tables.litlen, &lens, litlen_bits);
                    var dlens: [32]u8 = undefined;
                    for *l in &dlens { l.* = 5; }
                    try build(.dist, &self.tables.dist, &dlens, dist_bits);
                    self.fixed_built = true;
                }
                self.state = .huffman;
            },
            2 => {
                try self.dynamic_header();
                self.fixed_built = false;
                self.state = .huffman;
            },
            else => return error.bad_block_type,
        }
    }

    fn dynamic_header(self: *Decompressor) !void {
        const nlit = 257 + (try self.bits(5));
        const ndist = 1 + (try self.bits(5));
        const npre = 4 + (try self.bits(4));
        if (nlit > 286 or ndist > 30) return error.bad_code_lengths;
        var pre = #zero([19]u8);
        for i in [0..npre) { pre[precode_order[i]] = (try self.bits(3)) as u8; }
        try build(.precode, &self.tables.precode, &pre, precode_bits);
        var lens = #zero([320]u8);
        const total = nlit + ndist;
        var i: u32 = 0;
        while (i < total) {
            try self.need(7 + 7);
            const e = self.tables.precode[(self.bitbuf & 127) as usize];
            _ = self.take(e & 15);
            const sym = e >> 16;
            if (sym < 16) {
                lens[i] = sym as u8;
                i += 1;
            } else {
                var rep: u32 = 0;
                var val: u8 = 0;
                if (sym == 16) {
                    if (i == 0) return error.bad_code_lengths;
                    val = lens[i - 1];
                    rep = 3 + self.take(2);
                } else if (sym == 17) {
                    rep = 3 + self.take(3);
                } else {
                    rep = 11 + self.take(7);
                }
                if (i + rep > total) return error.bad_code_lengths;
                for *l in lens[i .. i + rep] { l.* = val; }
                i += rep;
            }
            try self.check_overread();
        }
        if (lens[256] == 0) return error.bad_code_lengths;
        try build(.litlen, &self.tables.litlen, lens[0..nlit], litlen_bits);
        try build(.dist, &self.tables.dist, lens[nlit..total], dist_bits);
    }

    // 不压缩的块：先拿位缓冲里的整字节，再直接从输入缓冲拷。假：先停下（要等底下读）
    fn stored(self: *Decompressor) !bool {
        while (self.stored_left > 0 and self.wpos < self.limit) {
            if (self.bitsleft >= 8) {
                self.win[self.wpos] = self.take(8) as u8;
                self.wpos += 1;
                self.stored_left -= 1;
                try self.check_overread();
                continue;
            }
            self.bitbuf = 0; // 预先载入的位不要了：后面直接从 in_pos 拷
            if (self.in_pos == self.in_end) {
                if (!self.in_eof and self.wpos > self.rpos) return false;
                try self.refill_input();
                if (self.in_pos == self.in_end) return error.truncated;
            }
            const n = #min(#min(self.stored_left as usize, self.limit - self.wpos), self.in_end - self.in_pos);
            mem.copy(self.win[self.wpos .. self.wpos + n], self.in_buf[self.in_pos .. self.in_pos + n]);
            self.wpos += n;
            self.in_pos += n;
            self.stored_left -= n as u32;
        }
        if (self.stored_left == 0) self.state = .block_header;
        return true;
    }

    // 霍夫曼编码的块：一直解到块结束或者窗口满；假：先停下（要等底下读）。输入缓冲里够 8 个字节走快路：
    // 一次补满位缓冲、不查；不够了走慢路 slow_symbol。快路的位缓冲、位置放在局部变量里
    // （写输出的字节可能和任何字段重叠，放在字段里每写一个字节都要重新读）
    fn huffman(self: *Decompressor) !bool {
        const lit: [*]const u32 = &self.tables.litlen;
        const dt: [*]const u32 = &self.tables.dist;
        const out: [*]u8 = self.win.ptr;
        const limit = self.limit;
        var inp: [*]const u8 = self.in_buf.ptr;
        var bb = self.bitbuf;
        var bl = self.bitsleft;
        var in_pos = self.in_pos;
        var in_end = self.in_end;
        var wpos = self.wpos;
        const floor = self.hist_floor;
        while (wpos < limit) {
            if (in_end - in_pos < 8) {
                self.bitbuf = bb;
                self.bitsleft = bl;
                self.in_pos = in_pos;
                self.wpos = wpos;
                switch (try self.slow_symbol()) {
                    .next => {},
                    .end => {
                        self.state = .block_header;
                        return true;
                    },
                    .wait => return false,
                }
                bb = self.bitbuf;
                bl = self.bitsleft;
                in_pos = self.in_pos;
                in_end = self.in_end;
                inp = self.in_buf.ptr; // 换过缓冲了
                wpos = self.wpos;
                continue;
            }
            // 位缓冲补到至少 56 位：一个符号连额外位、距离连额外位最多 48 位
            bb |= mem.read(u64, inp + in_pos, .little) << (bl as u6);
            in_pos += ((63 - bl) >> 3) as usize;
            bl |= 56;
            var e = lit[(bb & 0x7ff) as usize];
            if (kind_of(e) == k_sub) {
                bb >>= litlen_bits as u6;
                bl -= litlen_bits;
                e = lit[((e >> 16) + low(bb, (e >> 4) & 15)) as usize];
            }
            const clen = e & 15;
            bb >>= clen as u6;
            bl -= clen;
            const kind = kind_of(e);
            if (kind == k_literal) {
                out[wpos] = (e >> 16) as u8;
                wpos += 1;
            } else if (kind == k_base) {
                const lextra = (e >> 4) & 15;
                const len = (e >> 16) + low(bb, lextra);
                bb >>= lextra as u6;
                bl -= lextra;
                var d = dt[(bb & 0xff) as usize];
                if (kind_of(d) == k_sub) {
                    bb >>= dist_bits as u6;
                    bl -= dist_bits;
                    d = dt[((d >> 16) + low(bb, (d >> 4) & 15)) as usize];
                }
                if (kind_of(d) != k_base) return error.bad_symbol;
                const dlen = d & 15;
                bb >>= dlen as u6;
                bl -= dlen;
                const dextra = (d >> 4) & 15;
                const dist = ((d >> 16) + low(bb, dextra)) as usize;
                bb >>= dextra as u6;
                bl -= dextra;
                if (dist > wpos - floor) return error.bad_distance;
                copy_match(out, wpos, dist, len as usize);
                wpos += len as usize;
            } else if (kind == k_end) {
                self.state = .block_header;
                self.bitbuf = bb;
                self.bitsleft = bl;
                self.in_pos = in_pos;
                self.wpos = wpos;
                return true;
            } else {
                return error.bad_symbol;
            }
        }
        self.bitbuf = bb;
        self.bitsleft = bl;
        self.in_pos = in_pos;
        self.wpos = wpos;
        return true;
    }

    // 慢路解一个符号：先按位缓冲里现有的位查（更高的位不知道），这个符号连额外位、距离要的位都在里面才解，
    // 不够就补一个字节再查——只补这个符号真要的（sync flush 的数据后面对面可能还没发，多要几位会卡在 read 上）。
    // 要补的得等底下读、窗口里又有解出来还没交出去的：先不解（.wait）
    fn slow_symbol(self: *Decompressor) !Step {
        const lit = &self.tables.litlen;
        const dt = &self.tables.dist;
        while (true) {
            var b = self.bitbuf;
            var used: u32 = 0;
            var e = lit[(b & 0x7ff) as usize];
            if (kind_of(e) == k_sub) {
                used = litlen_bits;
                e = lit[((e >> 16) + low(b >> (litlen_bits as u6), (e >> 4) & 15)) as usize];
            }
            used += e & 15;
            const kind = kind_of(e);
            var len: u32 = 0;
            var dist: u32 = 0;
            if (kind == k_base) {
                const lextra = (e >> 4) & 15;
                len = (e >> 16) + low(b >> (used as u6), lextra);
                used += lextra;
                b = self.bitbuf >> (#min(used, 63) as u6);
                var d = dt[(b & 0xff) as usize];
                var dused: u32 = 0;
                if (kind_of(d) == k_sub) {
                    dused = dist_bits;
                    d = dt[((d >> 16) + low(b >> (dist_bits as u6), (d >> 4) & 15)) as usize];
                }
                dused += d & 15;
                if (kind_of(d) == k_base) {
                    const dextra = (d >> 4) & 15;
                    dist = (d >> 16) + low(b >> (dused as u6), dextra);
                    dused += dextra;
                } else if (used + dused <= self.bitsleft) {
                    return error.bad_symbol;
                }
                used += dused;
            }
            if (used <= self.bitsleft) {
                _ = self.take_wide(used);
                try self.check_overread();
                if (kind == k_literal) {
                    self.win[self.wpos] = (e >> 16) as u8;
                    self.wpos += 1;
                    return .next;
                }
                if (kind == k_base) {
                    if (dist as usize > self.wpos - self.hist_floor) return error.bad_distance;
                    copy_match(self.win.ptr, self.wpos, dist as usize, len as usize);
                    self.wpos += len as usize;
                    return .next;
                }
                if (kind == k_end) return .end;
                return error.bad_symbol;
            }
            if (self.in_pos == self.in_end and !self.in_eof and self.wpos > self.rpos) return .wait;
            try self.pull_byte();
        }
    }

    // 丢掉 n 位（n ≤ 56）
    fn take_wide(self: *Decompressor, n: u32) void {
        self.bitbuf >>= n as u6;
        self.bitsleft -= n;
    }
};

/// 一次解完：data 整个是压缩的流，结果从 a 分配。expect：知道解开有多大的话写上，一次分配够、不用边解边搬家（猜错了也对）；
/// gzip 的末尾自己写着
@also_called("inflate", "gunzip", "uncompress")
pub fn decompress(a: mem.Allocator, data: []const u8, container: Container, expect: usize = 0) ![]u8 {
    var out: RawList(u8) = .{};
    errdefer out.deinit(a);
    // 压缩比最多一千来倍：末尾写得离谱的不信
    const told = if (container == .gzip and data.len > 18) mem.read(u32, data[data.len - 4 ..].ptr, .little) as usize
        else 0;
    const size = #max(expect, #min(told, data.len *| 1032));
    var d = Decompressor.from_bytes(a, data, container, size);
    defer d.deinit();
    if (size != 0) out.ensure_capacity(a, size + 1); // 多一个字节：读到头时不用再扩
    while (true) {
        if (out.cap == out.items.len) out.ensure_capacity(a, out.items.len + 64 * 1024);
        const n = d.read(out.items.ptr[out.items.len..out.cap]) catch return d.failure ?? error.out_of_memory;
        if (n == 0) break;
        out.items = out.items.ptr[0 .. out.items.len + n];
    }
    return out.to_owned_slice(a);
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.fmt;
import std.core.random;
import .deflate;

// tools/gen/compress_fixtures.py 用 zlib 压的：解出来的长度和 CRC32
const Fixture = struct {
    data: []const u8,
    container: Container,
    len: usize,
    crc: u32,
};

const fixtures = [_]Fixture{
    .{ .data = #embed_file("testdata/text_l1.raw"), .container = .raw, .len = 24000, .crc = 0x794ee658 },
    .{ .data = #embed_file("testdata/text_l9.raw"), .container = .raw, .len = 24000, .crc = 0x794ee658 },
    .{ .data = #embed_file("testdata/text_fixed.raw"), .container = .raw, .len = 24000, .crc = 0x794ee658 },
    .{ .data = #embed_file("testdata/text_huffman.raw"), .container = .raw, .len = 24000, .crc = 0x794ee658 },
    .{ .data = #embed_file("testdata/text_stored.raw"), .container = .raw, .len = 3000, .crc = 0x7c6f83be },
    .{ .data = #embed_file("testdata/noise.raw"), .container = .raw, .len = 2000, .crc = 0x102e713d },
    .{ .data = #embed_file("testdata/runs.raw"), .container = .raw, .len = 6024, .crc = 0x17b1a07a },
    .{ .data = #embed_file("testdata/empty.raw"), .container = .raw, .len = 0, .crc = 0x00000000 },
    .{ .data = #embed_file("testdata/text.zlib"), .container = .zlib, .len = 24000, .crc = 0x794ee658 },
    .{ .data = #embed_file("testdata/text.gz"), .container = .gzip, .len = 24000, .crc = 0x794ee658 },
    .{ .data = #embed_file("testdata/fields.gz"), .container = .gzip, .len = 6024, .crc = 0x17b1a07a },
    .{ .data = #embed_file("testdata/two_members.gz"), .container = .gzip, .len = 11024, .crc = 0x754cb11d },
};

test "gzip：末尾补的零跳过，零后面还有一个成员的接着解，别的东西是错" {
    const a = testing.allocator();
    const one = try deflate.compress(a, "abcabcabcabcabcabc", .{ .container = .gzip });
    defer mem.free(a, one);
    const zeros = mem.alloc(a, u8, 200_000); // 比输入的缓冲大
    defer mem.free(a, zeros);
    zeros.fill(0);
    const padded = [_][]const u8{ one, zeros, one, zeros[0..3] }.concat(a);
    defer mem.free(a, padded);
    for n in ([_]usize{ one.len + 1, one.len + 300, one.len + zeros.len, padded.len }) {
        const want = if (n == padded.len) "abcabcabcabcabcabcabcabcabcabcabcabc" else "abcabcabcabcabcabc";
        const whole = try decompress(a, padded[0..n], .gzip);
        defer mem.free(a, whole);
        try #expect(whole.eql(want));
        var src = io.BytesReader.init(padded[0..n]);
        var d = Decompressor.init(a, src.reader(), .gzip);
        defer d.deinit();
        var out: [100]u8 = undefined;
        var got: usize = 0;
        while (true) { const k = try d.read(out[got..]); if (k == 0) break; got += k; }
        try #expect(out[0..got].eql(want));
    }
    const junk = [_][]const u8{ one, "garbage!" }.concat(a);
    defer mem.free(a, junk);
    try #expect_error(error.bad_header, decompress(a, junk, .gzip));
}

test "解压：zlib 压的固定码、动态码、不压缩、只有霍夫曼的块，三种容器，带全部字段的 gzip 头，两个成员" {
    const a = testing.allocator();
    for f in fixtures {
        const out = try decompress(a, f.data, f.container);
        defer mem.free(a, out);
        try #expect(out.len == f.len);
        try #expect(hash.crc32(out) == f.crc);
    }
}

test "解压：当 Reader 一次读一个字节、一次读 7 个，和一次解完一样；流后面多的字节留在 rest 里" {
    const a = testing.allocator();
    const f = fixtures[9];
    const whole = try decompress(a, f.data, .gzip);
    defer mem.free(a, whole);
    for step in ([_]usize{ 1, 7 }) {
        var src = io.BytesReader.init(f.data);
        var d = Decompressor.init(a, src.reader(), .gzip);
        defer d.deinit();
        var got = List(u8).init(a);
        defer got.deinit();
        var buf: [7]u8 = undefined;
        while (true) {
            const n = try d.read(buf[0..step]);
            if (n == 0) break;
            got.append_slice(buf[0..n]);
        }
        try #expect(got.items == whole);
    }
    // raw 流后面接着别的：读完以后 rest 是后面那段
    const tail = "after the stream";
    var joined = List(u8).init(a);
    defer joined.deinit();
    joined.append_slice(fixtures[6].data);
    joined.append_slice(tail);
    var src = io.BytesReader.init(joined.items);
    var d = Decompressor.init(a, src.reader(), .raw);
    defer d.deinit();
    var sink: [8192]u8 = undefined;
    while ((try d.read(&sink)) != 0) {}
    try #expect(d.rest() == tail);
}

// 解压出错的名字；没出错是 "ok"
test "解压：窗口从小的长大，长在哪儿都一样；整段在内存里的、一点点读的、说了多大的、说错了的" {
    const a = testing.allocator();
    var rng = random.Random.init(11);
    for size in [_]usize{ 0, 1, 700, 8191, 8192, 8193, 8300, 32768, 40000, 65536, 66000, 131072, 140000, 400000 } {
        const data = mem.alloc(a, u8, size);
        defer mem.free(a, data);
        for *x, i in data, [0..) {
            x.* = if (i > 40 and rng.chance(0.7)) data[i - 1 - rng.below(40) as usize] else rng.below(256) as u8;
        }
        const packed = try deflate.compress(a, data, .{ .container = .zlib });
        defer mem.free(a, packed);
        for told in [_]usize{ 0, size, size / 3, size + 5000 } {
            const got = try decompress(a, packed, .zlib, told);
            defer mem.free(a, got);
            try #expect(got.eql(data));
        }
        var src = io.BytesReader.init(packed);
        var d = Decompressor.init(a, src.reader(), .zlib);
        defer d.deinit();
        var got = List(u8).init(a);
        defer got.deinit();
        var buf: [3000]u8 = undefined;
        while (true) {
            const n = try d.read(&buf);
            if (n == 0) break;
            got.append_slice(buf[0..n]);
        }
        try #expect(got.items.eql(data));
    }
    // 流后面接着的别的数据留在 rest 里
    const two = try deflate.compress(a, "hello hello hello", .{ .container = .zlib });
    defer mem.free(a, two);
    const joined = fmt.alloc_print(a, $"{two}tail");
    defer mem.free(a, joined);
    var d = Decompressor.from_bytes(a, joined, .zlib, 17);
    defer d.deinit();
    var out: [17]u8 = undefined;
    try d.reader().read_exact(&out);
    try #expect(try d.read(&out) == 0 and d.rest() == "tail");
}

fn fails(data: []const u8, container: Container) []const u8 {
    const out = decompress(testing.allocator(), data, container) catch |e| return #error_name(e);
    mem.free(testing.allocator(), out);
    return "ok";
}

test "解压：坏数据报对原因" {
    const gz = fixtures[9].data;
    try #expect(fails(gz[0 .. gz.len / 2], .gzip) == "truncated");
    try #expect(fails(gz[0..^1], .gzip) == "truncated");
    try #expect(fails("", .raw) == "truncated");
    var bad: [5000]u8 = undefined;
    const z = fixtures[8].data;
    mem.copy(bad[0..z.len], z);
    bad[z.len - 1] ^= 1;
    try #expect(fails(bad[0..z.len], .zlib) == "checksum_mismatch");
    mem.copy(bad[0..gz.len], gz);
    bad[gz.len - 1] ^= 1; // 长度的最高字节
    try #expect(fails(bad[0..gz.len], .gzip) == "size_mismatch");
    bad[0] = 0x1e;
    try #expect(fails(bad[0..gz.len], .gzip) == "bad_header");
    try #expect(fails(&.{ 0x78, 0x9d, 0x03, 0x00 }, .zlib) == "bad_header"); // 校验位不对
    try #expect(fails(&.{0x07}, .raw) == "bad_block_type");
    try #expect(fails(&.{ 0x01, 0x05, 0x00, 0x00, 0x00 }, .raw) == "bad_stored_length");
    // 固定码的块，开头就是长度 3、距离 1 的匹配：前面什么都没有
    try #expect(fails(&.{ 0x03, 0x02, 0x00 }, .raw) == "bad_distance");
    // 动态块：码长的码只有一个长 1 的（不完整）
    try #expect(fails(&.{ 0x05, 0x00, 0x08, 0x00 }, .raw) == "bad_code_lengths");
}

// 任意字节当三种容器解都不崩（坏数据报错就行），测试分配器里不漏
fuzz "解压：任意字节不崩" |data| {
    const a = testing.allocator();
    for c in ([_]Container{ .raw, .zlib, .gzip }) {
        const out = decompress(a, data, c) catch continue;
        mem.free(a, out);
    }
}
