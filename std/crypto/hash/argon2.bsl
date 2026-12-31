//*
Argon2（RFC 9106，2026-12-30 自己定的）：把人想的口令变成存得进数据库的一串、变成加密用的钥匙。故意又慢又占内存，偷走数据库的人
拿显卡也试不快；SHA-256 这些太快，不能拿来存口令。

    const stored = crypto.hash_password(a, password);              // "$argon2id$v=19$m=19456,t=2,p=1$盐$值"，盐是新的，都在这一串里
    if (!crypto.verify_password(a, stored, given)) return error.wrong_password;

    var key: [32]u8 = undefined;                                   // 口令 → 钥匙（加密文件）：盐自己存在密文旁边
    crypto.Argon2.derive(&key, a, password, &salt, .{ .memory_kib = 65536, .passes = 3 });

算一次十来到几十毫秒：在事件循环里（http.serve 的处理函数）交给常驻线程，别的请求才不等它——
    const stored = io.run_blocking(req.fs, crypto.hash_password, .{ mem.c_allocator(), password, .{} });

自己定的：默认的费用照 OWASP（19 MiB、两遍、一条道，这台机器十来毫秒）；费用、种类在 Options 里；几条道是一条条算的（结果和一起算的一样）。
内存从 a 要，算完清零再还。
*//

import std.core.fmt;
import std.core.mem;
import std.core.base64;
import .blake2.{Blake2b};
import ..kdf.{random_bytes, timing_safe_eql};

pub const Argon2 = struct {
    /// id：存口令、派生钥匙都用它（头半遍不看口令挑位置，后面看）；i 全不看、d 全看，只为和别处的对得上
    pub const Kind = enum(u32) { d = 0, i = 1, id = 2 };

    pub const Options = struct {
        memory_kib: u32 = 19456, // 占多少内存（KiB），少于 8 × lanes 的按那么多算
        passes: u32 = 2, // 过几遍
        lanes: u32 = 1, // 几条道
        kind: Kind = .id,
        secret: []const u8 = "", // 服务器自己的一段，不和数据库放一起
        context: []const u8 = "", // 连着算进去的别的内容
    };

    /// 填满 out（4 个字节以上）
    pub fn derive(out: []u8, a: mem.Allocator, password: []const u8, salt: []const u8, o: Options) void {
        if (out.len < 4 or salt.len < 8 or o.passes == 0 or o.lanes == 0 or o.lanes >= 1 << 24)
            #panic("Argon2.derive: needs 4 bytes of out, 8 of salt, a pass and a lane at least");
        const lanes = o.lanes as usize;
        const part = #max(o.memory_kib as usize / (4 * lanes), 2); // 一条道分四段，一段几块
        const blocks = mem.alloc(a, Block, 4 * lanes * part);
        defer mem.free(a, blocks);
        defer mem.wipe(mem.as_bytes(blocks));

        var seed: [72]u8 = undefined; // H0，后面留八个字节写是第几块、第几条道
        first_hash(seed[0..64], out.len, password, salt, &o);
        for lane in [0..lanes) {
            for k in [0 .. (2 as usize)) {
                mem.set_int_at(u32, &seed, 64, k as u32, .little);
                mem.set_int_at(u32, &seed, 68, lane as u32, .little);
                var bytes: [1024]u8 = undefined;
                stretch(&bytes, &seed);
                for *w, i in &blocks[lane * 4 * part + k], [0..) { w.* = mem.int_at(u64, &bytes, i * 8, .little); }
            }
        }
        mem.wipe(&seed);
        for pass in [0..o.passes) {
            for slice in [0 .. (4 as usize)) {
                for lane in [0..lanes) { fill(blocks, &o, part, pass, slice, lane); }
            }
        }

        var last = blocks[4 * part - 1];
        for lane in [1..lanes) { for *w, x in &last, blocks[(lane + 1) * 4 * part - 1] { w.* ^= x; } }
        var bytes: [1024]u8 = undefined;
        for w, i in last, [0..) { mem.set_int_at(u64, &bytes, i * 8, w, .little); }
        stretch(out, &bytes);
        mem.wipe(&bytes);
        mem.wipe(mem.as_bytes(&last));
    }
};

/// 口令 → 存进数据库的一串（PHC 的写法，别的语言的库也认）：盐是新的，费用、盐、值都在里面；从 a 分配
@also_called(
    "password_hash", "hash_pw", "bcrypt", "scrypt", "argon2", "argon2id", "PasswordHasher", "generate_from_password",
    "hash_pwd"
)
pub fn hash_password(a: mem.Allocator, password: []const u8, o: Argon2.Options = .{}) []u8 {
    var salt: [16]u8 = undefined;
    random_bytes(&salt);
    var value: [32]u8 = undefined;
    Argon2.derive(&value, a, password, &salt, o);
    var s: [24]u8 = undefined;
    var v: [44]u8 = undefined;
    return fmt.alloc_print(
        a,
        $"$argon2{o.kind}$v=19$m={o.memory_kib},t={o.passes},p={o.lanes}${bare(base64.encode(&s, &salt))}${bare(base64.encode(&v, &value))}"
    );
}

/// 口令对不对得上存着的那一串（hash_password 给的，或者别处存的 argon2）。存的不是这种串也是 false
@also_called(
    "check_password", "password_verify", "compare_password", "compare_hash_and_password", "verify_pw", "check_pw"
)
pub fn verify_password(a: mem.Allocator, stored: []const u8, password: []const u8, secret: []const u8 = "") bool {
    const p = Stored.parse(stored) ?? return false;
    var o = p.o;
    o.secret = secret;
    var value: [64]u8 = undefined;
    const got = value[0..p.value_len];
    Argon2.derive(got, a, password, p.salt[0..p.salt_len], o);
    return timing_safe_eql(got, p.value[0..p.value_len]);
}

/// 存着的那一串是不是照 o 的费用算的：费用调高以后，人登录成功时重算一份存回去
@also_called("password_needs_rehash", "needs_update", "check_needs_rehash")
pub fn needs_rehash(stored: []const u8, o: Argon2.Options = .{}) bool {
    const p = Stored.parse(stored) ?? return true;
    return p.o.kind != o.kind or p.o.memory_kib != o.memory_kib or p.o.passes != o.passes or p.o.lanes != o.lanes;
}

// "$argon2id$v=19$m=…,t=…,p=…$盐$值"
const Stored = struct {
    o: Argon2.Options,
    salt: [64]u8 = undefined,
    salt_len: usize = 0,
    value: [64]u8 = undefined,
    value_len: usize = 0,

    fn parse(s: []const u8) ?Stored {
        var parts = s.split("$");
        if ((parts.next() ?? return null).len != 0) return null;
        const name = parts.next() ?? return null;
        const kind: Argon2.Kind = switch (name) {
            "argon2id" => .id,
            "argon2i" => .i,
            "argon2d" => .d,
            else => return null
        };
        if ((parts.next() ?? return null) != "v=19") return null;
        var out = Stored{ .o = .{ .kind } };
        var costs = (parts.next() ?? return null).split(",");
        while (costs.next()) |c| {
            const x = c.split_once("=") ?? return null;
            const n = fmt.parse_int(u32, x.tail) catch return null;
            switch (x.head) {
                "m" => out.o.memory_kib = n, "t" => out.o.passes = n, "p" => out.o.lanes = n,
                else => return null,
            }
        }
        // 数据库里的也不能全信：坏的一串不许要走几十 GB、算上几个钟头
        if (out.o.passes == 0 or out.o.passes > 1000 or out.o.lanes == 0 or out.o.lanes > 255) return null;
        if (out.o.memory_kib > 4 << 20) return null;
        out.salt_len = unpack(&out.salt, parts.next() ?? return null) ?? return null;
        out.value_len = unpack(&out.value, parts.next() ?? return null) ?? return null;
        return if (parts.next() != null or out.salt_len < 8 or out.value_len < 4) null else out;
    }
};

// 没有末尾 = 的 base64
fn bare(s: []const u8) []const u8 {
    return s.trim_end("=");
}

fn unpack(out: *[64]u8, s: []const u8) ?usize {
    if (s.len > 86) return null;
    var padded: [88]u8 = #splat([88]u8, '=');
    mem.copy(padded[0..s.len], s);
    var whole: [66]u8 = undefined;
    const n = base64.decode(&whole, padded[0 .. (s.len + 3) / 4 * 4]) catch return null;
    if (n > out.len) return null;
    mem.copy(out, whole[0..n]);
    return n;
}

// ---------------------------------------------------------------- 里面

const Block = [128]u64; // 1 KiB

fn first_hash(out: []u8, tag_len: usize, password: []const u8, salt: []const u8, o: *const Argon2.Options) void {
    var h = Blake2b.init(64, "");
    for n in [_]u32{ o.lanes, tag_len as u32, o.memory_kib, o.passes, 0x13, o.kind as u32 } { h.update(&little(n)); }
    for s in [_][]const u8{ password, salt, o.secret, o.context } {
        h.update(&little(s.len as u32));
        h.update(s);
    }
    h.final(out);
}

fn little(n: u32) [4]u8 {
    var b: [4]u8 = undefined;
    mem.set_int_at(u32, &b, 0, n, .little);
    return b;
}

// H'：BLAKE2b 接成想要多长就多长
fn stretch(out: []u8, input: []const u8) void {
    var h = Blake2b.init(#min(out.len, 64), "");
    h.update(&little(out.len as u32));
    h.update(input);
    if (out.len <= 64) return h.final(out);
    var v: [64]u8 = undefined;
    h.final(&v);
    var at: usize = 0;
    while (out.len - at > 64) {
        mem.copy(out[at .. at + 32], v[0..32]);
        at += 32;
        const left = out.len - at;
        var next = Blake2b.init(#min(left, 64), "");
        next.update(&v);
        next.final(&v);
        if (left <= 64) mem.copy(out[at..], v[0..left]);
    }
}

// 一条道的一段：每块由前一块和前面挑出来的一块搅成
fn fill(blocks: []Block, o: *const Argon2.Options, part: usize, pass: u32, slice: usize, lane: usize) void {
    const row = 4 * part; // 一条道几块
    const lanes = o.lanes as usize;
    const blind = o.kind == .i or o.kind == .id and pass == 0 and slice < 2; // 挑哪一块不看内容：旁边的人看内存怎么走也猜不出口令
    var input = #zero(Block);
    var picks: Block = undefined;
    if (blind) {
        const about = [_]u64{
            pass as u64, lane as u64, slice as u64, blocks.len as u64, o.passes as u64, o.kind as u32 as u64
        };
        mem.copy(input[0..6], &about);
    }
    const from: usize = if (pass == 0 and slice == 0) 2 else 0;
    for k in [from..part) {
        if (blind and (k == from or k % 128 == 0)) {
            input[6] += 1;
            const none = #zero(Block);
            mix(&picks, &none, &input, false);
            const once = picks;
            mix(&picks, &none, &once, false);
        }
        const here = lane * row + slice * part + k;
        const before = if (slice == 0 and k == 0) here + row - 1 else here - 1;
        const pick = if (blind) picks[k % 128] else blocks[before][0];
        const other = if (pass == 0 and slice == 0) lane else (pick >> 32) as usize % lanes;
        // 能挑的：这条道上做好的（除了前一块），别的道上做完的段
        const done = if (pass == 0) slice * part else row - part;
        const area = if (other == lane) done + k - 1 else if (k == 0) done - 1 else done;
        const x = pick & 0xffff_ffff;
        const back = (area as u64 * (x * x >> 32) >> 32) as usize; // 越近的越常挑到
        const start = if (pass == 0 or slice == 3) 0 else (slice + 1) * part;
        const there = other * row + (start + area - 1 - back) % row;
        mix(&blocks[here], &blocks[before], &blocks[there], pass != 0);
    }
}

const V = #Vector(4, u64);

// 压缩函数 G：两块异或，横着八行、竖着八列各搅一遍，再和没搅的异或（keep：第二遍起还和原来的异或）
fn mix(out: *Block, x: *const Block, y: *const Block, keep: bool) void {
    var r: Block = undefined;
    for *w, p, q in &r, x, y { w.* = p ^ q; }
    var z = r;
    for i in [0 .. (8 as usize)) {
        const at = z[16 * i ..];
        const s = permute(#load(V, at), #load(V, at[4..]), #load(V, at[8..]), #load(V, at[12..]));
        for v, k in s, [0..) { #store(at[4 * k ..], v); }
    }
    for i in [0 .. (8 as usize)) {
        const c = 2 * i;
        const four: Fn(usize) V = |k| => V{ z[c + 32 * k], z[c + 32 * k + 1], z[c + 32 * k + 16], z[c + 32 * k + 17] };
        const s = permute(four(0), four(1), four(2), four(3));
        for v, k in s, [0..) {
            z[c + 32 * k] = v[0];
            z[c + 32 * k + 1] = v[1];
            z[c + 32 * k + 16] = v[2];
            z[c + 32 * k + 17] = v[3];
        }
    }
    if (keep) { for *w, p, q in out, z, r { w.* ^= p ^ q; } }
    else for *w, p, q in out, z, r { w.* = p ^ q; }
}

// BLAKE2b 的一轮，加法里多一项乘法（BlaMka：显卡、专用电路上乘法不便宜）；四个 G 一起算
fn permute(a0: V, b0: V, c0: V, d0: V) [4]V {
    var a = a0;
    var b = b0;
    var c = c0;
    var d = d0;
    quarter(&a, &b, &c, &d);
    b = #shuffle(b, .{ 1, 2, 3, 0 }); // 列换成斜线
    c = #shuffle(c, .{ 2, 3, 0, 1 });
    d = #shuffle(d, .{ 3, 0, 1, 2 });
    quarter(&a, &b, &c, &d);
    return .{ a, #shuffle(b, .{ 3, 0, 1, 2 }), #shuffle(c, .{ 2, 3, 0, 1 }), #shuffle(d, .{ 1, 2, 3, 0 }) };
}

fn quarter(a: *V, b: *V, c: *V, d: *V) void {
    a.* = heavy(a.*, b.*);
    d.* = #rotr(d.* ^ a.*, 32);
    c.* = heavy(c.*, d.*);
    b.* = #rotr(b.* ^ c.*, 24);
    a.* = heavy(a.*, b.*);
    d.* = #rotr(d.* ^ a.*, 16);
    c.* = heavy(c.*, d.*);
    b.* = #rotr(b.* ^ c.*, 63);
}

fn heavy(x: V, y: V) V {
    const low: V = #splat(V, 0xffff_ffff);
    return x +% y +% ((x & low) *% (y & low) << 1);
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.hex;

test "Argon2：RFC 9106 的三个例子（四条道，带 secret、context）" {
    const want = [_][]const u8{
        "512b391b6f1162975371d30919734294f868e3be3984f3c1a13a4db9fabe4acb",
        "c814d9d1dc7f37aa13f0d77f2494bda1c8de6b016dd388d29952a4c4672b6ce8",
        "0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659",
    };
    for w, kind in want, [_]Argon2.Kind{ .d, .i, .id } {
        var out: [32]u8 = undefined;
        Argon2.derive(&out, testing.allocator(), &#splat([32]u8, 1), &#splat([16]u8, 2), .{
            .memory_kib = 32, .passes = 3, .lanes = 4, .kind,
            .secret = &#splat([8]u8, 3), .context = &#splat([12]u8, 4)
        });
        var buf: [64]u8 = undefined;
        try #expect(hex.encode(&buf, &out) == w);
    }
}

test "口令：存的一串认得出对的、认不出错的；每次的盐不一样；坏的串是 false；费用变了说要重算" {
    const a = testing.allocator();
    const cheap = Argon2.Options{ .memory_kib = 64, .passes = 1 };
    const one = hash_password(a, "correct horse", cheap);
    defer mem.free(a, one);
    const two = hash_password(a, "correct horse", cheap);
    defer mem.free(a, two);
    try #expect(one != two and one.starts_with("$argon2id$v=19$m=64,t=1,p=1$") and one.len == two.len);
    try #expect(verify_password(a, one, "correct horse") and verify_password(a, two, "correct horse"));
    try #expect(!verify_password(a, one, "correct horsf") and !verify_password(a, one, ""));
    try #expect(!verify_password(a, one, "correct horse", "pepper"));
    for bad in [_][]const u8{
        "", "$", "plain", "$2b$10$abc", "$argon2id$v=19$m=64,t=1,p=1$", one[0 .. one.len - 1],
        "$argon2id$v=19$m=99999999,t=1,p=1$AAAAAAAAAAA$AAAAAAA",
        "$argon2id$v=19$m=64,t=0,p=1$AAAAAAAAAAA$AAAAAAA", "$argon2id$v=19$m=64,t=1,p=1$!!!!!!!!!!!$AAAAAAA"
    } { try #expect(!verify_password(a, bad, "correct horse")); }
    try #expect(!needs_rehash(one, cheap) and needs_rehash(one) and needs_rehash("x"));
    // Python 的 argon2-cffi 文档里的例子
    try #expect(verify_password(
        a, "$argon2id$v=19$m=65536,t=3,p=4$MIIRqgvgQbgj220jfp0MPA$YfwJSVjtjSU0zzV/P3S9nnQ/USre2wvJMjfCIjrTQbg",
        "correct horse battery staple"
    ));
}
