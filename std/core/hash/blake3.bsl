//*
BLAKE3：密码学的哈希，照官方的参考实现写（github.com/BLAKE3-team/BLAKE3 的 reference_impl/reference_impl.rs，
原作者 Jack O'Connor 等，CC0-1.0 / Apache-2.0）。
三种用法：普通的哈希（init）、带 32 字节密钥的 MAC（init_keyed）、按上下文派生密钥（init_derive_key）；输出可以任意长（final 给多长写多长）。
连着的完整分块凑成一棵棵子树（2 的幂个）一起压：一个向量寄存器装几个 u32 就几个分块一起（SSE / NEON 4 个、AVX2 8 个、AVX-512
16 个，每个分量算一个；同官方 C 版的 hash_many），上面的父节点也这样几个一起压，只剩最上面两个。剩下的一次压一个块（64 字节）。g / round 对类型泛型：标量和向量是同一份代码。
*//

import std.core.mem;
import std.core.random.{Random};
import std.core.testing;

// 默认的输出长度、密钥的长度（字节）
pub const out_len: usize = 32;
pub const key_len: usize = 32;

const block_len: usize = 64;
const chunk_len: usize = 1024; // 一个分块 16 个块：分块各自压完，再两两合成一棵二叉树

// 压缩时带的标志
const chunk_start: u32 = 1 << 0;
const chunk_end: u32 = 1 << 1;
const parent: u32 = 1 << 2;
const root: u32 = 1 << 3;
const keyed_hash: u32 = 1 << 4;
const derive_key_context: u32 = 1 << 5;
const derive_key_material: u32 = 1 << 6;

const iv = [8]u32{ 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 };

// 几个分块一起压：目标的向量宽度（#lanes(u32)）；不到 4 个（Cortex-M 这种没有 SIMD 的）不一起压，一个个分块压
const par: usize = #lanes(u32);
const par_on = par >= 4;
const par_steps: usize = #ctz(par); // 转置要几步（par 是 2 的幂）
// 几个分块一起压时的一个字：分量 l 是第 l 个分块的
const Lanes = #Vector(par, u32);

// 循环右移：标量、向量都用（LLVM 认得出是旋转；向量的 16 / 8 位落成字节重排）
@inline(.always)
fn rotr(V: type, x: V, comptime n: u32) V {
    return (x >> n) | (x << (32 - n));
}

// 混合函数：混一列或者一条对角线（g、round 强制内联：状态和消息才都留在寄存器里，同官方 C 版的 INLINE）
@inline(.always)
fn g(V: type, s: *[16]V, a: usize, b: usize, c: usize, d: usize, x: V, y: V) void {
    s[a] = s[a] +% s[b] +% x;
    s[d] = rotr(V, s[d] ^ s[a], 16);
    s[c] = s[c] +% s[d];
    s[b] = rotr(V, s[b] ^ s[c], 12);
    s[a] = s[a] +% s[b] +% y;
    s[d] = rotr(V, s[d] ^ s[a], 8);
    s[c] = s[c] +% s[d];
    s[b] = rotr(V, s[b] ^ s[c], 7);
}

// 一轮：先混四列，再混四条对角线
@inline(.always)
fn round(V: type, s: *[16]V, m: *const [16]V) void {
    g(V, s, 0, 4, 8, 12, m[0], m[1]);
    g(V, s, 1, 5, 9, 13, m[2], m[3]);
    g(V, s, 2, 6, 10, 14, m[4], m[5]);
    g(V, s, 3, 7, 11, 15, m[6], m[7]);
    g(V, s, 0, 5, 10, 15, m[8], m[9]);
    g(V, s, 1, 6, 11, 12, m[10], m[11]);
    g(V, s, 2, 7, 8, 13, m[12], m[13]);
    g(V, s, 3, 4, 9, 14, m[14], m[15]);
}

// 七轮，每轮之间按同一个置换重排消息（下标都是常量：消息和状态都留在寄存器里，比按表取字快）
@inline(.always)
fn rounds(V: type, s: *[16]V, block: [16]V) void {
    var m = block;
    round(V, s, &m);
    for _ in [0..6) {
        m = .{ m[2], m[6], m[3], m[10], m[7], m[0], m[4], m[13], m[1], m[11], m[12], m[5], m[9], m[14], m[15], m[8] };
        round(V, s, &m);
    }
}

// 压缩函数：链接值 cv 和一个块的 16 个字 → 16 个字（前 8 个是下一个链接值，全部 16 个是根节点的一段输出）
fn compress(cv: [8]u32, block: [16]u32, counter: u64, len: u32, flags: u32) [16]u32 {
    var s = [16]u32{
        cv[0], cv[1], cv[2], cv[3], cv[4], cv[5], cv[6], cv[7],
        iv[0], iv[1], iv[2], iv[3], #trunc(u32, counter), #trunc(u32, counter >> 32), len, flags,
    };
    rounds(u32, &s, block);
    for i in [0..8) {
        s[i] ^= s[i + 8];
        s[i + 8] ^= cv[i];
    }
    return s;
}

// par × par 的字转置：第 l 行的第 j 个 → 第 j 行的第 l 个。按位交换行号和列号：第 k 步把 2^k 见方的小块对角互换
// （行 i 和 i + 2^k 配对，掩码编译期算），步数是 log2(par)；块小的先做——AVX2 / AVX-512 上前两步不跨 128 位的半边
fn transpose(r: [par]Lanes) [par]Lanes {
    var x = r;
    for k in comptime [0..par_steps) {
        const b: usize = 1 << k;
        for i in [0..par) {
            if (i & b == 0) {
                const lo = #shuffle(x[i], x[i + b], comptime swap_mask(k, false));
                const hi = #shuffle(x[i], x[i + b], comptime swap_mask(k, true));
                x[i] = lo;
                x[i + b] = hi;
            }
        }
    }
    return x;
}

// 第 k 步的掩码（b = 2^k）：上面那行（i）列号这一位是 0 的留自己的、是 1 的换成下面那行左边 b 个；下面那行（i + b）反过来
fn swap_mask(k: usize, lower: bool) [par]u32 {
    const b = (1 as usize) << k;
    var m: [par]u32 = undefined;
    for c in [0..par) {
        if (!lower) {
            m[c] = (if (c & b == 0) c else par + c - b) as u32;
        } else {
            m[c] = (if (c & b == 0) c + b else par + c) as u32;
        }
    }
    return m;
}

// par 个一样长的输入一起压，得到各自的链接值：分块是 16 个块（blocks）、编号从 counter 接着走；父节点是 1 个块（两个子节点的
// 链接值）、编号都是 0。都不是根
@inline(.never)
fn hash_many(comptime blocks: usize, key: [8]u32, at: *const [par][*]const u8, counter: u64, flags: u32) [par][8]u32 {
    const is_parent = blocks == 1;
    var cv: [8]Lanes = undefined;
    for i in [0..8) { cv[i] = #splat(Lanes, key[i]); }
    var lo: Lanes = #splat(Lanes, 0);
    var hi: Lanes = #splat(Lanes, 0);
    if (!is_parent) for l in [0..par) {
        lo[l] = #trunc(u32, counter + l);
        hi[l] = #trunc(u32, (counter + l) >> 32);
    }
    for b in [0..blocks) {
        var m: [16]Lanes = undefined; // 第 b 块的字：第 l 个输入的放在分量 l
        for part in [0 .. 16 / par) { // 一块 16 个字分 16 / par 段：每个输入读一段（par 个字），再转置
            var rows: [par]Lanes = undefined;
            for l in [0..par) { rows[l] = load_lanes(at[l] + b * block_len + part * par * 4, is_parent); }
            const cols = transpose(rows);
            for j in [0..par) { m[part * par + j] = cols[j]; }
        }
        const f = flags
            | (if (is_parent) parent else (if (b == 0) chunk_start else 0) | (if (b == blocks - 1) chunk_end else 0));
        var s = [16]Lanes{
            cv[0], cv[1], cv[2], cv[3], cv[4], cv[5], cv[6], cv[7],
            #splat(Lanes, iv[0]), #splat(Lanes, iv[1]), #splat(Lanes, iv[2]), #splat(Lanes, iv[3]),
            lo, hi, #splat(Lanes, block_len as u32), #splat(Lanes, f),
        };
        rounds(Lanes, &s, m);
        for i in [0..8) { cv[i] = s[i] ^ s[i + 8]; }
    }
    var out: [par][8]u32 = undefined;
    for l in [0..par) {
        for i in [0..8) { out[l][i] = cv[i][l]; }
    }
    return out;
}

// 一棵子树最多几个分块一起来：再多不更快，链接值放在栈上
const wide: usize = 8 * par;

// p 开始的 n 个完整分块（2 的幂，2 到 wide 个；编号从 counter 起，是 n 的倍数）压成一棵子树，给最上面两个子节点的链接值：
// 它们的父节点可能就是根，留给后面合（push、final）
fn compress_subtree(key: [8]u32, p: [*]const u8, n: usize, counter: u64, flags: u32) [2][8]u32 {
    var cvs: [wide][8]u32 = undefined;
    var at: [par][*]const u8 = undefined;
    var i: usize = 0;
    while (i < n) : (i += par) { // 不满 par 个的，空着的分量陪着算最后那个
        for l in [0..par) { at[l] = p + #min(i + l, n - 1) * chunk_len; }
        const got = hash_many(16, key, &at, counter + i, flags);
        for l in [0..#min(par, n - i)) { cvs[i + l] = got[l]; }
    }
    var left = n / 2; // 这一层几个父节点
    while (left > 1) : (left /= 2) {
        i = 0;
        while (i < left) : (i += par) { // 结果放回前面：读的总在写的后面
            for l in [0..par) { at[l] = &cvs[2 * #min(i + l, left - 1)] as [*]const u8; }
            const got = hash_many(1, key, &at, 0, flags);
            for l in [0..#min(par, left - i)) { cvs[i + l] = got[l]; }
        }
    }
    return .{ cvs[0], cvs[1] };
}

fn first8(w: [16]u32) [8]u32 {
    return .{ w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7] };
}

// 4 × par 个字节 → par 个字：输入是小端的（大端的目标上每个分量换一下字节；小端上 mem.le 什么都不做，循环删得掉），
// 父节点读的是算出来的链接值，本来就是字（words）
@inline(.always)
fn load_lanes(p: [*]const u8, comptime words: bool) Lanes {
    var v = #bit_cast(Lanes, #load(#Vector(4 * par, u8), p));
    if (!words) for k in [0..par) { v[k] = mem.le(v[k]); }
    return v;
}

// 小端的字节 → 字（n 个字，b 里至少有 4n 个字节）
fn load_words(comptime n: usize, b: [*]const u8) [n]u32 {
    var w: [n]u32 = undefined;
    for i in [0..n) { w[i] = mem.read(u32, b + 4 * i, .little); }
    return w;
}

// 一个分块或者父节点压缩前的样子：压出来要么是 8 个字的链接值，要么（带上 root）是任意长的输出
const Output = struct {
    cv: [8]u32,
    block: [16]u32,
    counter: u64,
    len: u32,
    flags: u32,

    fn chaining_value(self: Output) [8]u32 {
        return first8(compress(self.cv, self.block, self.counter, self.len, self.flags));
    }

    // 根节点的输出：一次压出 64 字节，计数器数第几段
    fn root_bytes(self: Output, out: []u8) void {
        var at: usize = 0;
        var counter: u64 = 0;
        while (at < out.len) {
            const w = compress(self.cv, self.block, counter, self.len, self.flags | root);
            const n = #min(out.len - at, block_len);
            for i in [0..n) { out[at + i] = #trunc(u8, w[i / 4] >> #trunc(u32, 8 * (i % 4))); }
            at += n;
            counter += 1;
        }
    }
};

fn parent_output(left: [8]u32, right: [8]u32, key: [8]u32, flags: u32) Output {
    var block: [16]u32 = undefined;
    for i in [0..8) {
        block[i] = left[i];
        block[i + 8] = right[i];
    }
    return .{ .cv = key, .block, .counter = 0, .len = block_len as u32, .flags = parent | flags };
}

// 正在压的一个分块：满一个块先不压（不知道它是不是分块的最后一块），来了更多的字节再压
const ChunkState = struct {
    cv: [8]u32,
    counter: u64, // 第几个分块
    block: [64]u8 = #zero([64]u8),
    block_len: usize = 0,
    blocks_done: usize = 0,
    flags: u32,

    fn len(self: *const ChunkState) usize {
        return block_len * self.blocks_done + self.block_len;
    }

    fn start_flag(self: *const ChunkState) u32 {
        return if (self.blocks_done == 0) chunk_start else 0;
    }

    fn update(self: *ChunkState, input: []const u8) void {
        var rest = input;
        while (rest.len > 0) {
            if (self.block_len == block_len) { // 块满了、后面还有：压掉（不是分块的最后一块）
                self.compress_block(&self.block);
                self.block = #zero([64]u8);
                self.block_len = 0;
            }
            while (self.block_len == 0 and rest.len > block_len) { // 缓冲是空的、这块后面还有：直接从输入压，不拷进缓冲
                self.compress_block(rest.ptr);
                rest = rest[block_len..];
            }
            const take = #min(block_len - self.block_len, rest.len);
            for i in [0..take) { self.block[self.block_len + i] = rest[i]; }
            self.block_len += take;
            rest = rest[take..];
        }
    }

    fn compress_block(self: *ChunkState, b: [*]const u8) void {
        self.cv = first8(compress(
            self.cv, load_words(16, b), self.counter, block_len as u32, self.flags | self.start_flag()
        ));
        self.blocks_done += 1;
    }

    fn output(self: *const ChunkState) Output {
        return .{
            .cv = self.cv,
            .block = load_words(16, &self.block),
            .counter = self.counter,
            .len = self.block_len as u32,
            .flags = self.flags | self.start_flag() | chunk_end,
        };
    }
};

// 增量的 BLAKE3：init / init_keyed / init_derive_key 起头，update 喂任意多次，final 写出任意长的结果。
// final 不改状态：之后还能接着 update、再 final。值在栈上（约 1.9 KB），不分配
pub const Blake3 = struct {
    key: [8]u32,
    flags: u32,
    chunk: ChunkState,
    // 还没合进父节点的子树的链接值：2^54 个分块 × 1024 字节 = 2^64 字节；合并拖到后面又来了东西才做（最后那次是根，标志不一样），多一格
    stack: [55][8]u32 = undefined,
    stack_len: usize = 0,

    // 普通的哈希
    pub fn init() Blake3 {
        return Blake3.with_key(iv, 0);
    }

    // 带密钥的哈希（MAC）：密钥 32 字节，要是均匀随机的（密码之类的先用 init_derive_key 派生）
    pub fn init_keyed(key: *const [32]u8) Blake3 {
        return Blake3.with_key(load_words(8, key), keyed_hash);
    }

    // 派生密钥：context 是写死在程序里、全局唯一、说明用途的字符串（"myapp 2026-12-10 session tokens"），
    // 喂进去的是密钥材料，final 出来的是派生的密钥
    pub fn init_derive_key(context: []const u8) Blake3 {
        var h = Blake3.with_key(iv, derive_key_context);
        h.update(context);
        var k: [32]u8 = undefined;
        h.final(&k);
        return Blake3.with_key(load_words(8, &k), derive_key_material);
    }

    fn with_key(key: [8]u32, flags: u32) Blake3 {
        return .{ .key, .flags, .chunk = .{ .cv = key, .counter = 0, .flags } };
    }

    pub fn update(self: *Blake3, data: []const u8) void {
        var rest = data;
        while (rest.len > 0) {
            if (self.chunk.len() == chunk_len) { // 分块满了、后面还有：它不是根，压成链接值合进树里
                self.push(self.chunk.output().chaining_value(), 1);
            }
            if (par_on and self.chunk.len() == 0) {
                const n = self.fitting(rest.len / chunk_len);
                if (n >= 2) {
                    const two = compress_subtree(self.key, rest.ptr, n, self.chunk.counter, self.flags);
                    self.push(two[0], n / 2);
                    self.push(two[1], n / 2);
                    rest = rest[n * chunk_len ..];
                    continue;
                }
            }
            if (self.chunk.len() == 0) self.merge();
            const take = #min(chunk_len - self.chunk.len(), rest.len);
            self.chunk.update(rest[0..take]);
            rest = rest[take..];
        }
    }

    // 后面有 have 个完整分块：从这里起能一起压的一棵子树多大（2 的幂，起点的编号得是它的倍数）
    fn fitting(self: *const Blake3, have: usize) usize {
        if (have < 2) return 0;
        const most = #min(have, wide);
        const n = 1 as usize << #trunc(u6, #size_of(usize) * 8 - 1 - #clz(most));
        const at = self.chunk.counter;
        return if (at == 0) n else #min(n as u64, at & (0 -% at)) as usize;
    }

    // 又有一棵子树（chunks 个分块）的链接值：前面该合的先合，再放上去，分块从头来
    fn push(self: *Blake3, cv: [8]u32, chunks: usize) void {
        self.merge();
        self.stack[self.stack_len] = cv;
        self.stack_len += 1;
        self.chunk = .{ .cv = self.key, .counter = self.chunk.counter + chunks, .flags = self.flags };
    }

    // 后面还有东西：栈里补全了的子树都不是根，合起来。剩几棵就是分块个数的二进制里几个 1
    fn merge(self: *Blake3) void {
        const want = #pop_count(self.chunk.counter) as usize;
        while (self.stack_len > want) {
            const top = self.stack_len;
            self.stack[top - 2] = parent_output(self.stack[top - 2], self.stack[top - 1], self.key, self.flags)
                .chaining_value();
            self.stack_len -= 1;
        }
    }

    // 写出 out.len 个字节的结果（平常 32 个，短一点的是长的前缀）
    pub fn final(self: *const Blake3, out: []u8) void {
        var i = self.stack_len;
        var o = self.chunk.output(); // 从当前分块沿树的右边往上合，到根
        if (self.chunk.len() == 0 and i != 0) { // 正好到一棵子树的末尾：最上面两个还没合
            i -= 2;
            o = parent_output(self.stack[i], self.stack[i + 1], self.key, self.flags);
        }
        while (i > 0) {
            i -= 1;
            o = parent_output(self.stack[i], o.chaining_value(), self.key, self.flags);
        }
        o.root_bytes(out);
    }
};

// 一段数据的 BLAKE3（32 字节）
pub fn blake3(data: []const u8) [32]u8 {
    var h = Blake3.init();
    h.update(data);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

test "BLAKE3：几块一起压、合并往后拖——怎么切开喂都一样，长的和官方的值一样" {
    const a = testing.allocator();
    const data = mem.alloc(a, u8, 1_000_000);
    defer mem.free(a, data);
    for *x, i in data, [0..) { x.* = (i % 251) as u8; } // 官方测试向量的输入
    const Known = struct { len: usize, head: [8]u8 };
    for k in [_]Known{
        .{ .len = 2048, .head = .{ 0xe7, 0x76, 0xb6, 0x02, 0x8c, 0x7c, 0xd2, 0x2a } },
        .{ .len = 65_536, .head = .{ 0x68, 0xd6, 0x47, 0xe6, 0x19, 0xa9, 0x30, 0xe7 } },
        .{ .len = 65_537, .head = .{ 0x7c, 0x99, 0xf9, 0x84, 0x0a, 0x73, 0xdf, 0xcb } },
        .{ .len = 1_000_000, .head = .{ 0x5e, 0x82, 0xc6, 0x63, 0xd1, 0x64, 0xc5, 0x4e } }
    } {
        const whole = blake3(data[0..k.len]);
        try #expect(whole[0..8] == k.head[0..]);
        var r = Random.init(k.len as u64);
        for _ in [0..6) {
            var h = Blake3.init();
            var rest: []const u8 = data[0..k.len];
            while (rest.len != 0) {
                const n = #min(rest.len, r.range(usize, 1, 40_000));
                h.update(rest[0..n]);
                rest = rest[n..];
            }
            var out: [32]u8 = undefined;
            h.final(&out);
            try #expect(out == whole);
        }
    }
}
