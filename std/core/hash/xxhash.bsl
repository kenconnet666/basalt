// XXH64（xxHash 的 64 位版，Yann Collet）：快、不是密码学的；zstd 的帧校验用它的低 32 位。
// 一次算完 xxh64(data, seed)，或者 Xxh64.init(seed) / update / final 接着算。

const p1: u64 = 0x9e3779b185ebca87;
const p2: u64 = 0xc2b2ae3d27d4eb4f;
const p3: u64 = 0x165667b19e3779f9;
const p4: u64 = 0x85ebca77c2b2ae63;
const p5: u64 = 0x27d4eb2f165667c5;

fn read64(b: []const u8) u64 {
    var x: u64 = 0;
    for (0..8) |i| x |= (b[i] as u64) << ((8 * i) as u6);
    return x;
}

fn read32(b: []const u8) u64 {
    var x: u64 = 0;
    for (0..4) |i| x |= (b[i] as u64) << ((8 * i) as u6);
    return x;
}

fn round(acc: u64, lane: u64) u64 {
    return #rotl(acc +% lane *% p2, 31) *% p1;
}

fn merge(h: u64, v: u64) u64 {
    return (h ^ round(0, v)) *% p1 +% p4;
}

pub const Xxh64 = struct {
    v: [4]u64,
    seed: u64,
    buf: [32]u8 = undefined,
    buf_len: usize = 0,
    total: u64 = 0,

    pub fn init(seed: u64) Xxh64 {
        return .{ .v = .{ seed +% p1 +% p2, seed +% p2, seed, seed -% p1 }, .seed = seed };
    }

    fn stripe(self: *Xxh64, b: []const u8) void {
        for (0..4) |i| self.v[i] = round(self.v[i], read64(b[8 * i .. 8 * i + 8]));
    }

    pub fn update(self: *Xxh64, data: []const u8) void {
        var p = data;
        self.total += p.len;
        if (self.buf_len > 0) {
            const n = #min(32 - self.buf_len, p.len);
            for (0..n) |i| self.buf[self.buf_len + i] = p[i];
            self.buf_len += n;
            p = p[n..];
            if (self.buf_len < 32) return;
            const b = self.buf;
            self.stripe(&b);
            self.buf_len = 0;
        }
        while (p.len >= 32) {
            self.stripe(p[0..32]);
            p = p[32..];
        }
        for (0..p.len) |i| self.buf[i] = p[i];
        self.buf_len = p.len;
    }

    pub fn final(self: *const Xxh64) u64 {
        var h: u64 = 0;
        if (self.total >= 32) {
            h = #rotl(self.v[0], 1) +% #rotl(self.v[1], 7) +% #rotl(self.v[2], 12) +% #rotl(self.v[3], 18);
            for (0..4) |i| h = merge(h, self.v[i]);
        } else {
            h = self.seed +% p5;
        }
        h +%= self.total;
        var p = self.buf[0..self.buf_len];
        while (p.len >= 8) {
            h ^= round(0, read64(p[0..8]));
            h = #rotl(h, 27) *% p1 +% p4;
            p = p[8..];
        }
        if (p.len >= 4) {
            h ^= read32(p[0..4]) *% p1;
            h = #rotl(h, 23) *% p2 +% p3;
            p = p[4..];
        }
        for (p) |b| {
            h ^= (b as u64) *% p5;
            h = #rotl(h, 11) *% p1;
        }
        h ^= h >> 33;
        h *%= p2;
        h ^= h >> 29;
        h *%= p3;
        h ^= h >> 32;
        return h;
    }
};

pub fn xxh64(data: []const u8, seed: u64) u64 {
    var h = Xxh64.init(seed);
    h.update(data);
    return h.final();
}

test "XXH64：官方的值（空的、短的、过 32 字节的）、分段接着算一样" {
    try #expect(xxh64("", 0) == 0xef46db3751d8e999);
    try #expect(xxh64("a", 0) == 0xd24ec4f1a98c6e5b);
    try #expect(xxh64("abc", 0) == 0x44bc2cf5ad770999);
    try #expect(xxh64("Nobody inspects the spammish repetition", 0) == 0xfbcea83c8a378bf1);
    var big: [1000]u8 = undefined;
    for (0..1000) |i| big[i] = #trunc(u8, i * 31);
    var h = Xxh64.init(7);
    h.update(big[0..13]);
    h.update(big[13..600]);
    h.update(big[600..]);
    try #expect(h.final() == xxh64(&big, 7));
}
