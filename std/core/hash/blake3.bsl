//*
BLAKE3：密码学的哈希，照官方的参考实现写（github.com/BLAKE3-team/BLAKE3 的 reference_impl/reference_impl.rs，
原作者 Jack O'Connor 等，CC0-1.0 / Apache-2.0）。
三种用法：普通的哈希（init）、带 32 字节密钥的 MAC（init_keyed）、按上下文派生密钥（init_derive_key）；输出可以任意长（final 给多长写多长）。
后面还有数据的完整分块几个一起压（一个向量寄存器装几个 u32 就几个：SSE / NEON 4 个、AVX2 8 个、AVX-512 16 个，
每个分量算一个分块；同官方 C 版的 hash_many），剩下的一次压一个块（64 字节）。g / round 对类型泛型：标量和向量是同一份代码。
*//

import std.core.mem;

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
const par_steps: usize = comptime log2(par); // 转置要几步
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
    for (0..6) |_| {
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
    for (0..8) |i| {
        s[i] ^= s[i + 8];
        s[i + 8] ^= cv[i];
    }
    return s;
}

// par × par 的字转置：第 l 行的第 j 个 → 第 j 行的第 l 个。按位交换行号和列号：第 k 步把 2^k 见方的小块对角互换
// （行 i 和 i + 2^k 配对，掩码编译期算），步数是 log2(par)；块小的先做——AVX2 / AVX-512 上前两步不跨 128 位的半边
fn transpose(r: [par]Lanes) [par]Lanes {
    var x = r;
    inline for (0..par_steps) |k| {
        const b: usize = 1 << k;
        for (0..par) |i| {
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
    for (0..par) |c| {
        if (!lower) {
            m[c] = (if (c & b == 0) c else par + c - b) as u32;
        } else {
            m[c] = (if (c & b == 0) c + b else par + c) as u32;
        }
    }
    return m;
}

fn log2(n: usize) usize {
    var k: usize = 0;
    while ((1 as usize) << k < n) k += 1;
    return k;
}

// p 开始挨着的 par 个完整分块（编号从 counter 起，都不是根）一起压，得到它们各自的链接值
fn compress_chunks(key: [8]u32, p: [*]const u8, counter: u64, flags: u32) [par][8]u32 {
    var cv: [8]Lanes = undefined;
    for (0..8) |i| cv[i] = #splat(Lanes, key[i]);
    var lo: Lanes = undefined;
    var hi: Lanes = undefined;
    for (0..par) |l| {
        lo[l] = #trunc(u32, counter + l);
        hi[l] = #trunc(u32, (counter + l) >> 32);
    }
    for (0..16) |b| {
        var m: [16]Lanes = undefined; // 第 b 块的字：第 l 个分块的放在分量 l
        for (0 .. 16 / par) |part| { // 一块 16 个字分 16 / par 段：每个分块读一段（par 个字），再转置
            var rows: [par]Lanes = undefined;
            for (0..par) |l| rows[l] = load_lanes(p + l * chunk_len + b * block_len + part * par * 4);
            const cols = transpose(rows);
            for (0..par) |j| m[part * par + j] = cols[j];
        }
        const f = flags | (if (b == 0) chunk_start else 0) | (if (b == 15) chunk_end else 0);
        var s = [16]Lanes{
            cv[0], cv[1], cv[2], cv[3], cv[4], cv[5], cv[6], cv[7],
            #splat(Lanes, iv[0]), #splat(Lanes, iv[1]), #splat(Lanes, iv[2]), #splat(Lanes, iv[3]),
            lo, hi, #splat(Lanes, block_len as u32), #splat(Lanes, f),
        };
        rounds(Lanes, &s, m);
        for (0..8) |i| cv[i] = s[i] ^ s[i + 8];
    }
    var out: [par][8]u32 = undefined;
    for (0..par) |l| {
        for (0..8) |i| out[l][i] = cv[i][l];
    }
    return out;
}

fn first8(w: [16]u32) [8]u32 {
    return .{ w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7] };
}

// 4 × par 个小端的字节 → par 个字（大端的目标上每个分量换一下字节；小端上 mem.le 什么都不做，循环删掉）
fn load_lanes(p: [*]const u8) Lanes {
    var v = #bit_cast(Lanes, #load(#Vector(4 * par, u8), p));
    for (0..par) |k| v[k] = mem.le(v[k]);
    return v;
}

// 小端的字节 → 字（n 个字，b 里至少有 4n 个字节）
fn load_words(comptime n: usize, b: [*]const u8) [n]u32 {
    var w: [n]u32 = undefined;
    for (0..n) |i| w[i] = mem.read(u32, b + 4 * i, .little);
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
            for (0..n) |i| out[at + i] = #trunc(u8, w[i / 4] >> #trunc(u32, 8 * (i % 4)));
            at += n;
            counter += 1;
        }
    }
};

fn parent_output(left: [8]u32, right: [8]u32, key: [8]u32, flags: u32) Output {
    var block: [16]u32 = undefined;
    for (0..8) |i| {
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
            for (0..take) |i| self.block[self.block_len + i] = rest[i];
            self.block_len += take;
            rest = rest[take..];
        }
    }

    fn compress_block(self: *ChunkState, b: [*]const u8) void {
        self.cv = first8(compress(self.cv, load_words(16, b), self.counter, block_len as u32, self.flags | self.start_flag()));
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
    // 还没合进父节点的子树的链接值：2^54 个分块 × 1024 字节 = 2^64 字节
    stack: [54][8]u32 = undefined,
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
                const cv = self.chunk.output().chaining_value();
                const total = self.chunk.counter + 1;
                self.add_chunk(cv, total);
                self.chunk = .{ .cv = self.key, .counter = total, .flags = self.flags };
            }
            // 分块是空的、后面还有超过 par 个分块：par 个一起压
            while (par_on and self.chunk.len() == 0 and rest.len > par * chunk_len) {
                const cvs = compress_chunks(self.key, rest.ptr, self.chunk.counter, self.flags);
                for (0..par) |l| self.add_chunk(cvs[l], self.chunk.counter + l + 1);
                self.chunk.counter += par;
                rest = rest[par * chunk_len ..];
            }
            const take = #min(chunk_len - self.chunk.len(), rest.len);
            self.chunk.update(rest[0..take]);
            rest = rest[take..];
        }
    }

    // 新的分块补全了几棵子树（个数是 total 末尾 0 的个数）：每棵的左边是栈顶，和右边合成父节点，最后压栈
    fn add_chunk(self: *Blake3, cv: [8]u32, total: u64) void {
        var right = cv;
        var n = total;
        while (n & 1 == 0) {
            self.stack_len -= 1;
            right = parent_output(self.stack[self.stack_len], right, self.key, self.flags).chaining_value();
            n >>= 1;
        }
        self.stack[self.stack_len] = right;
        self.stack_len += 1;
    }

    // 写出 out.len 个字节的结果（平常 32 个，短一点的是长的前缀）
    pub fn final(self: *const Blake3, out: []u8) void {
        var o = self.chunk.output(); // 从当前分块沿树的右边往上合，到根
        var i = self.stack_len;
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
