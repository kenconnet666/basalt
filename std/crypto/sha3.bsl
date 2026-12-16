//*
SHA-3 和 SHAKE（FIPS 202）：Keccak-f[1600] 的海绵。SHA3-224 / 256 / 384 / 512（这里叫 Hash224……，经 crypto.sha3 用，
和 SHA-2 的 Sha256 分开）是定长的，SHAKE128 / 256 能挤出任意长。

    const d = crypto.sha3.Hash256.hash("abc");    // SHA3-256
    var x = crypto.sha3.Shake128.init();
    x.update(seed);
    x.squeeze(&out);    // 想要多长挤多长，可以挤几次
*//

const rc = [24]u64{
    0x0000000000000001, 0x0000000000008082, 0x800000000000808a, 0x8000000080008000, 0x000000000000808b, 0x0000000080000001,
    0x8000000080008081, 0x8000000000008009, 0x000000000000008a, 0x0000000000000088, 0x0000000080008009, 0x000000008000000a,
    0x000000008000808b, 0x800000000000008b, 0x8000000000008089, 0x8000000000008003, 0x8000000000008002, 0x8000000000000080,
    0x000000000000800a, 0x800000008000000a, 0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
};

// ρ 的转动位数和 π 的位置（按 FIPS 202 第 3.2 节的顺序走一圈）
const rotc = [24]u32{ 1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14, 27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44 };
const piln = [24]u32{ 10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4, 15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1 };

fn rotl(x: u64, n: u32) u64 {
    return #rotl(x, n as u64);
}

pub fn keccak_f(s: *[25]u64) void {
    for round in [0..24) {
        // θ
        var c: [5]u64 = undefined;
        for x in [0..5) { c[x] = s[x] ^ s[x + 5] ^ s[x + 10] ^ s[x + 15] ^ s[x + 20]; }
        for x in [0..5) {
            const d = c[(x + 4) % 5] ^ rotl(c[(x + 1) % 5], 1);
            for y in [0..5) { s[x + 5 * y] ^= d; }
        }
        // ρ 和 π
        var t = s[1];
        for i in [0..24) {
            const j = piln[i];
            const tmp = s[j];
            s[j] = rotl(t, rotc[i]);
            t = tmp;
        }
        // χ
        for y in [0..5) {
            var row: [5]u64 = undefined;
            for x in [0..5) { row[x] = s[x + 5 * y]; }
            for x in [0..5) { s[x + 5 * y] = row[x] ^ (~row[(x + 1) % 5] & row[(x + 2) % 5]); }
        }
        // ι
        s[0] ^= rc[round];
    }
}

// 海绵：rate 个字节一块（小端地异或进状态），pad 是域分隔的字节（SHA-3 是 0x06、SHAKE 是 0x1f）
pub const Sponge(V: type) = struct {
    pub const rate: usize = V.rate;

    s: [25]u64 = #zero([25]u64),
    pos: usize = 0, // 吸收时这一块里到哪了；挤的时候这一块里挤到哪了
    squeezing: bool = false,

    pub fn init() Self {
        return .{};
    }

    fn xor_byte(self: *Self, i: usize, b: u8) void {
        self.s[i / 8] ^= (b as u64) << ((8 * (i % 8)) as u6);
    }

    fn get_byte(self: *const Self, i: usize) u8 {
        return #trunc(u8, self.s[i / 8] >> ((8 * (i % 8)) as u6));
    }

    pub fn update(self: *Self, data: []const u8) void {
        for b in data {
            self.xor_byte(self.pos, b);
            self.pos += 1;
            if (self.pos == V.rate) {
                keccak_f(&self.s);
                self.pos = 0;
            }
        }
    }

    fn finish_absorb(self: *Self) void {
        self.xor_byte(self.pos, V.pad);
        self.xor_byte(V.rate - 1, 0x80);
        keccak_f(&self.s);
        self.pos = 0;
        self.squeezing = true;
    }

    // 挤出 out.len 个字节（第一次挤之前补位；之后能接着挤）
    pub fn squeeze(self: *Self, out: []u8) void {
        if (!self.squeezing) self.finish_absorb();
        for *o in out {
            if (self.pos == V.rate) {
                keccak_f(&self.s);
                self.pos = 0;
            }
            o.* = self.get_byte(self.pos);
            self.pos += 1;
        }
    }
};

// 定长的 SHA-3：输出 V.out 个字节
pub const Sha3(V: type) = struct {
    pub const digest_len: usize = V.out;
    pub const block_len: usize = V.rate;

    sponge: Sponge(V) = .{},

    pub fn init() Self {
        return .{};
    }

    pub fn update(self: *Self, data: []const u8) void {
        self.sponge.update(data);
    }

    pub fn final(self: *Self) [V.out]u8 {
        var out: [V.out]u8 = undefined;
        self.sponge.squeeze(&out);
        return out;
    }

    pub fn hash(data: []const u8) [V.out]u8 {
        var h = Self.init();
        h.update(data);
        return h.final();
    }
};

const V224 = struct {
    pub const rate: usize = 144;
    pub const out: usize = 28;
    pub const pad: u8 = 0x06;
};
const V256 = struct {
    pub const rate: usize = 136;
    pub const out: usize = 32;
    pub const pad: u8 = 0x06;
};
const V384 = struct {
    pub const rate: usize = 104;
    pub const out: usize = 48;
    pub const pad: u8 = 0x06;
};
const V512 = struct {
    pub const rate: usize = 72;
    pub const out: usize = 64;
    pub const pad: u8 = 0x06;
};
const VShake128 = struct {
    pub const rate: usize = 168;
    pub const pad: u8 = 0x1f;
};
const VShake256 = struct {
    pub const rate: usize = 136;
    pub const pad: u8 = 0x1f;
};

pub const Hash224 = Sha3(V224);
pub const Hash256 = Sha3(V256);
pub const Hash384 = Sha3(V384);
pub const Hash512 = Sha3(V512);
pub const Shake128 = Sponge(VShake128);
pub const Shake256 = Sponge(VShake256);

// ---------------------------------------------------------------- 测试

import .kdf.{unhex};

test "SHA-3 / SHAKE：和 hashlib 一样（定长的、挤两次和一次挤完一样）" {
    var b: [128]u8 = undefined;
    const d1 = Hash256.hash("abc");
    #expect(d1[0..] == unhex(&b, "3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532")) catch |err| return err;
    const d2 = Hash512.hash("");
    #expect(d2[0..] == unhex(&b, "a69f73cca23a9ac5c8b567dc185a756e97c982164fe25859e0d1dcc1475c80a615b2123af1f5f94c11e3e9402c3ac558f500199d95b6d3e301758586281dcd26")) catch |err| return err;
    var x = Shake128.init();
    var out: [64]u8 = undefined;
    x.squeeze(out[0..10]);
    x.squeeze(out[10..32]);
    #expect(out[0..32] == unhex(&b, "7f9c2ba4e88f827d616045507605853ed73b8093f6efbc88eb1a6eacfa66ef26")) catch |err| return err;
    var y = Shake256.init();
    y.update("abc");
    y.squeeze(&out);
    #expect(out[0..] == unhex(&b, "483366601360a8771c6863080cc4114d8db44530f8f1e1ee4f94ea37e78b5739d5a15bef186a5386c75744c0527e1faa9f8726e462a12a4feb06bd8801e751e4")) catch |err| return err;
}
