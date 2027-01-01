//*
SHA-2（FIPS 180-4）：SHA-224 / SHA-256（32 位的字、64 轮）和 SHA-384 / SHA-512（64 位的字、80 轮）。
同一族的只差初值和输出的长度，两族只差字长和几个移位的数：都是一个泛型的核 Sha2(W, V)，V 给初值和输出长度。

    var h = Sha256.init();
    h.update("abc");
    const digest = h.final();          // [32]u8
    const d2 = Sha256.hash("abc");     // 一次算完

快慢（2027-01-01，没有 SHA 指令的 Broadwell）：SHA-256 286 MB/s、SHA-512 453 MB/s，原来逐字写的是 171、259；
OpenSSL 3 的汇编是 314、451。
*//
import std.core.mem;

const V224 = struct {
    pub const out: usize = 28;
    pub const iv = [8]u32{
        0xc1059ed8, 0x367cd507, 0x3070dd17, 0xf70e5939, 0xffc00b31, 0x68581511, 0x64f98fa7, 0xbefa4fa4
    };
};
const V256 = struct {
    pub const out: usize = 32;
    pub const iv = [8]u32{
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
    };
};
const V384 = struct {
    pub const out: usize = 48;
    pub const iv = [8]u64{
        0xcbbb9d5dc1059ed8, 0x629a292a367cd507, 0x9159015a3070dd17, 0x152fecd8f70e5939, 0x67332667ffc00b31,
        0x8eb44a8768581511, 0xdb0c2e0d64f98fa7, 0x47b5481dbefa4fa4
    };
};
const V512 = struct {
    pub const out: usize = 64;
    pub const iv = [8]u64{
        0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1, 0x510e527fade682d1,
        0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179
    };
};

pub const Sha224 = Sha2(u32, V224);
pub const Sha256 = Sha2(u32, V256);
pub const Sha384 = Sha2(u64, V384);
pub const Sha512 = Sha2(u64, V512);

const k32 = [64]u32{
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

const k64 = [80]u64{
    0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc, 0x3956c25bf348b538,
    0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118,
    0xd807aa98a3030242, 0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2, 0x72be5d74f27b896f,
    0x80deb1fe3b1696b1, 0x9bdc06a725c71235, 0xc19bf174cf692694,
    0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65, 0x2de92c6f592b0275,
    0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
    0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4, 0xc6e00bf33da88fc2,
    0xd5a79147930aa725, 0x06ca6351e003826f, 0x142929670a0e6e70,
    0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df, 0x650a73548baf63de,
    0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
    0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30, 0xd192e819d6ef5218,
    0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
    0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8, 0x391c0cb3c5c95a63,
    0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3,
    0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec, 0x90befffa23631e28,
    0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b,
    0xca273eceea26619c, 0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178, 0x06f067aa72176fba,
    0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
    0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc, 0x431d67c49c100d4c, 0x4cc5d4becb3e42b6,
    0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817,
};

// 一族的几个数：几轮；大写的 Σ 转哪三下，小写的 σ 转哪两下、移哪一下
const Shape = struct { rounds: usize, big0: [3]u32, big1: [3]u32, small0: [3]u32, small1: [3]u32 };
const shape32 = Shape{
    .rounds = 64, .big0 = .{ 2, 13, 22 }, .big1 = .{ 6, 11, 25 }, .small0 = .{ 7, 18, 3 }, .small1 = .{ 17, 19, 10 }
};
const shape64 = Shape{
    .rounds = 80, .big0 = .{ 28, 34, 39 }, .big1 = .{ 14, 18, 41 }, .small0 = .{ 1, 8, 7 }, .small1 = .{ 19, 61, 6 }
};

pub const Sha2(W: type, V: type) = struct {
    pub const digest_len: usize = V.out;
    pub const block_len: usize = 16 * #size_of(W);

    h: [8]W = V.iv,
    buf: [16 * #size_of(W)]u8 = undefined,
    buf_len: usize = 0,
    total: u64 = 0, // 字节数（2^61 以上的长度用不到）

    pub fn init() Self {
        return .{};
    }

    pub fn update(self: *Self, data: []const u8) void {
        self.total += data.len;
        absorb([8]W, &self.h, &self.buf, &self.buf_len, data, Core(W).compress);
    }

    pub fn final(self: *Self) [V.out]u8 {
        const bits = self.total * 8;
        const tail = 2 * #size_of(W); // 长度占的地方；SHA-512 是 128 位的，高 64 位是 0
        var pad = #zero([144]u8);
        pad[0] = 0x80;
        const n = (if (self.buf_len < block_len - tail) block_len else 2 * block_len) - tail - self.buf_len;
        mem.write(u64, pad[n + tail - 8 ..], bits, .big);
        self.update(pad[0 .. n + tail]);
        var out: [V.out]u8 = undefined;
        for i in [0 .. V.out / #size_of(W)) { mem.write(W, out[i * #size_of(W) ..], self.h[i], .big); }
        return out;
    }

    pub fn hash(data: []const u8) [V.out]u8 {
        var h = Self.init();
        h.update(data);
        return h.final();
    }
};

@inline(.always)
fn sigma(x: $T, comptime by: [3]u32) T { return #rotr(x, by[0]) ^ #rotr(x, by[1]) ^ x >> by[2]; }

// 正在压的一块：八个变量不搬，第 t 轮的 a 在 v[-t]、b 在 v[1 - t]……（都按 8 绕）。t 编译期就知道，出来的都在寄存器里。
// bc 是上一轮的 a ^ b，也就是这一轮的 b ^ c：三取二少算一次异或
const Rounds(W: type) = struct {
    const s: Shape = if (W == u32) shape32 else shape64;

    v: [8]W,
    bc: W,

    fn of(h: *const [8]W) Self { return .{ .v = h.*, .bc = h[1] ^ h[2] }; }

    @inline(.always)
    fn step(self: *Self, comptime t: usize, kw: W) void {
        const a = self.v[(8 - t % 8) % 8];
        const b = self.v[(9 - t % 8) % 8];
        const e = self.v[(12 - t % 8) % 8];
        const ab = a ^ b;
        var h = self.v[(15 - t % 8) % 8] +% kw;
        h +%= (e & self.v[(13 - t % 8) % 8]) +% (~e & self.v[(14 - t % 8) % 8]);
        h +%= #rotr(e, s.big1[0]) ^ #rotr(e, s.big1[1]) ^ #rotr(e, s.big1[2]);
        self.v[(11 - t % 8) % 8] +%= h;
        h +%= b ^ (ab & self.bc);
        h +%= #rotr(a, s.big0[0]) ^ #rotr(a, s.big0[1]) ^ #rotr(a, s.big0[2]);
        self.v[(15 - t % 8) % 8] = h;
        self.bc = ab;
    }

    fn add_to(self: *const Self, h: *[8]W) void { for *x, y in h, self.v { x.* +%= y; } }
};

const Core(W: type) = struct {
    const s: Shape = if (W == u32) shape32 else shape64;
    const k: []const W = if (W == u32) &k32 else &k64;
    const block = 16 * #size_of(W);
    const n = 16 / #size_of(W); // 128 位里放几个字：每块占一半，两块拼成一个向量，重排都在自己那半里
    const m = 16 / n; // 十六个字是几个向量
    const V = #Vector(2 * n, W);

    fn compress(h: *[8]W, data: []const u8) void {
        var p = data;
        if (comptime #lanes(u32) >= 4) while (p.len >= 2 * block) {
            pair(h, p);
            p = p[2 * block ..];
        }
        while (p.len >= block) {
            one(h, p);
            p = p[block..];
        }
    }

    fn one(h: *[8]W, p: []const u8) void {
        var w: [s.rounds]W = undefined;
        for i in [0..16) { w[i] = mem.read(W, p[i * #size_of(W) ..], .big); }
        for i in [16..s.rounds) {
            w[i] = w[i - 16] +% sigma(w[i - 15], s.small0) +% w[i - 7] +% sigma(w[i - 2], s.small1);
        }
        var r = Rounds(W).of(h);
        var t: usize = 0;
        while (t < s.rounds) : (t += 8) {
            for j in comptime [0 as usize .. 8) { r.step(j, w[t + j] +% k[t + j]); }
        }
        r.add_to(h);
    }

    // 两块的消息一起排（互不相干）。头一块的轮跟着排好的走：轮是一条长链子，排消息的向量活正好填在它等的空里；第二块随后
    fn pair(h: *[8]W, p: []const u8) void {
        var kw: [2 * s.rounds]W = undefined; // 一个个向量挨着：前一半是头一块的，后一半是第二块的
        var x: [m]V = undefined;
        var r = Rounds(W).of(h);
        for g in [0 as usize .. s.rounds / 16) {
            for i in comptime [0 as usize .. m) {
                if (g == 0) x[i] = load(p, i) else extend(&x, i);
                const at = (g * m + i) * 2 * n;
                #store(kw[at..], x[i] +% constants(g * m + i));
                for j in comptime [0 as usize .. n) { r.step(i * n + j, kw[at + j]); }
            }
        }
        r.add_to(h);
        r = .of(h);
        var t: usize = 0;
        while (t < s.rounds) : (t += 8) {
            for j in comptime [0 as usize .. 8) { r.step(j, kw[2 * t + j / n * 2 * n + j % n + n]); }
        }
        r.add_to(h);
    }

    // 第 i 个向量换成十六个字以后的那几个
    @inline(.always)
    fn extend(x: *[m]V, comptime i: usize) void {
        const last = x[(i + m - 1) % m];
        var r = x[i] +% sigma(shifted(x[i], x[(i + 1) % m]), s.small0)
            +% shifted(x[(i + 9 / n) % m], x[(i + 9 / n + 1) % m]);
        if (comptime n == 2) r +%= sigma(last, s.small1)
        else { // 后两个字要用前两个刚算出来的
            const none = #zero(V);
            r +%= sigma(#shuffle(last, none, .{ 2, 3, 8, 8, 6, 7, 8, 8 }), s.small1);
            r +%= sigma(#shuffle(none, r, .{ 0, 0, 8, 9, 0, 0, 12, 13 }), s.small1);
        }
        x[i] = r;
    }

    // 往后挪一个字：各自那半里，末尾接上 hi 的头一个
    @inline(.always)
    fn shifted(lo: V, hi: V) V {
        return if (comptime n == 2) #shuffle(lo, hi, .{ 1, 4, 3, 6 })
            else #shuffle(lo, hi, .{ 1, 2, 3, 8, 5, 6, 7, 12 });
    }

    // 两块的第 i 组字（大端的）
    @inline(.always)
    fn load(p: []const u8, i: usize) V {
        const a = #bit_cast(#Vector(n, W), #load(#Vector(16, u8), p[i * 16 ..]));
        const b = #bit_cast(#Vector(n, W), #load(#Vector(16, u8), p[block + i * 16 ..]));
        const both = doubled(a, b);
        return if (comptime mem.native == .little) #byte_swap(both) else both;
    }

    @inline(.always)
    fn constants(i: usize) V {
        const c = #load(#Vector(n, W), k[i * n ..]);
        return doubled(c, c);
    }

    @inline(.always)
    fn doubled(a: #Vector(n, W), b: #Vector(n, W)) V {
        return if (comptime n == 2) #shuffle(a, b, .{ 0, 1, 2, 3 }) else #shuffle(a, b, .{ 0, 1, 2, 3, 4, 5, 6, 7 });
    }
};

test "一口气算和一个字节一个字节喂的一样：两块一起排的、单块的是两条路" {
    var data: [1100]u8 = undefined;
    for *b, i in &data, [0..) { b.* = #trunc(u8, i * 31 + i / 7); }
    for n in [0 as usize .. 1100) {
        if (n > 300 and n % 37 != 0) continue;
        for H in comptime [_]type{ Sha256, Sha512 } {
            var slow = H.init();
            for i in [0..n) { slow.update(data[i .. i + 1]); }
            try #expect(slow.final() == H.hash(data[0..n]));
        }
    }
}
