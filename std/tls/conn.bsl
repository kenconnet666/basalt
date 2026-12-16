//*
TLS 1.3（RFC 8446）和 TLS 1.2（RFC 5246）的连接：包在一个 io.Reader / io.Writer 外面，握手完了自己也是 io.Reader / io.Writer（明文）。
connect 是客户端的握手、accept 是服务器的；之后两边一样（记录层、KeyUpdate、关闭）。
TLS 1.3 的套件：TLS_AES_128_GCM_SHA256、TLS_AES_256_GCM_SHA384、TLS_CHACHA20_POLY1305_SHA256；密钥交换：X25519、secp256r1（客户端的
ClientHello 里都给了密钥，省一次 HelloRetryRequest）、secp384r1；签名：ECDSA P-256 / P-384、RSA-PSS、Ed25519（RSA PKCS#1 v1.5 只在 1.2 里）。
TLS 1.2 只做 ECDHE + AEAD 的套件（ECDHE_ECDSA / ECDHE_RSA × AES-128-GCM、AES-256-GCM、ChaCha20-Poly1305，同 Mozilla 的 intermediate 配置；
没有前向保密的 RSA 密钥交换、CBC 的不做），认扩展主密钥（RFC 7627，对面不给时照旧算）、安全的重协商（RFC 5746，不重协商）。
对面只说 1.2 时客户端照样连（Options.tls12 能关掉），ServerHello 的随机数里有降级的标记（RFC 8446 第 4.1.3 节）报 illegal_parameter。
客户端把证书链验到给的根（x509.verify_chain）、主机名对 subjectAltName。

    var store = try tls.RootStore.system(a);
    // 用完后调用 store.deinit()，提前返回也要释放。
    const roots = store.roots();
    var conn = io.stream(sock, fs);
    var t = try tls.Conn.connect(a, conn.reader(), conn.writer(), .{ .host = "example.com", .roots = &roots });
    // 用完后调用 t.deinit()，提前返回也要释放。
    try t.writer().write("GET / HTTP/1.1\r\n…");
    const n = try t.reader().read(&buf);

    // 服务器：证书链（DER，叶子在前）和私钥（PEM 读的）
    var t = try tls.Conn.accept(a, conn.reader(), conn.writer(), .{ .cert_chain = &chain, .key = try tls.ServerKey.from_pem(pem) });

读到坏数据、对面发了警报时 read / write 报 read_failed / write_failed，原因在 failure（和 alert）。没做的：会话恢复（PSK、0-RTT、
1.2 的会话 ID 和票据）、客户端证书（客户端：服务器要时回一个空的；服务器：不要）、1.2 的重协商。
*//

import std.io;
import std.core.mem;
import std.core.time;
import std.core.collections.{List};
import std.core.base64;
import std.crypto;
import .x509;

pub const Error = error{
    protocol_version, // 对面不说 TLS 1.3，也不说 1.2（或者关了 1.2）
    unexpected_message,
    decode_error, // 消息写错了
    handshake_failure, // 套件、组、签名算法对不上
    illegal_parameter,
    bad_certificate, // 证书链、主机名、签名不对（具体的原因在 cert_failure）
    decrypt_error, // 记录解不开、Finished 对不上
    record_overflow,
    alert, // 对面发了警报（是哪个在 alert）
    truncated, // 没有 close_notify 连接就断了
    read_failed,
    write_failed,
    out_of_memory,
};

pub const Options = struct {
    host: []const u8, // SNI 和对证书的主机名
    roots: *const x509.Roots,
    alpn: []const []const u8 = &.{}, // 想用的应用层协议（"h2"、"http/1.1"）
    now: ?i64 = null, // 验证书的时间（Unix 秒；不给是现在）
    diagnostics: ?*Diagnostics = null, // 握手失败时具体的原因填在这里
    tls12: bool = true, // 对面只说 TLS 1.2 时也连（自己定的默认：还有不少服务器只到 1.2，浏览器、curl 都连）
};

// 握手失败的细节（init 只能给出错误的种类）
pub const Diagnostics = struct {
    cert_failure: ?x509.Error = null, // bad_certificate 时：证书链、主机名、签名哪里不对
    alert: ?u8 = null, // 对面发的警报
};

const max_record: usize = 16384;
const max_cipher: usize = max_record + 256;

const Suite = enum { aes128_gcm_sha256, aes256_gcm_sha384, chacha20_poly1305_sha256 };
const HashKind = enum { sha256, sha384 };

// 一个方向的记录保护：AEAD、密钥、IV、序号；traffic_secret 留着给 KeyUpdate
const Protection = struct {
    suite: Suite,
    key: [32]u8,
    iv: [12]u8,
    seq: u64 = 0,
    secret: [48]u8,

    fn nonce(self: *const Protection) [12]u8 {
        var n = self.iv;
        for (0..8) |i| n[4 + i] ^= #trunc(u8, self.seq >> ((56 - 8 * i) as u6));
        return n;
    }

    fn seal(self: *Protection, out: []u8, tag: *[16]u8, pt: []const u8, ad: []const u8) void {
        const n = self.nonce(); // 1.2 的 AES-GCM：iv 是 4 字节的 salt 加 8 个 0，异或出来正好是 salt || 序号（序号就是显式的 nonce）
        switch (self.suite) {
            .aes128_gcm_sha256 => {
                var k: [16]u8 = undefined;
                mem.copy(&k, self.key[0..16]);
                crypto.Aes128Gcm.encrypt(out, tag, pt, ad, n, k);
            },
            .aes256_gcm_sha384 => crypto.Aes256Gcm.encrypt(out, tag, pt, ad, n, self.key),
            .chacha20_poly1305_sha256 => crypto.ChaCha20Poly1305.encrypt(out, tag, pt, ad, n, self.key),
        }
        self.seq += 1;
    }

    fn open(self: *Protection, out: []u8, ct: []const u8, tag: [16]u8, ad: []const u8) Error!void {
        return self.open_with(self.nonce(), out, ct, tag, ad);
    }

    fn open_with(self: *Protection, n: [12]u8, out: []u8, ct: []const u8, tag: [16]u8, ad: []const u8) Error!void {
        const r = switch (self.suite) {
            .aes128_gcm_sha256 => blk: {
                var k: [16]u8 = undefined;
                mem.copy(&k, self.key[0..16]);
                break :blk crypto.Aes128Gcm.decrypt(out, ct, tag, ad, n, k);
            },
            .aes256_gcm_sha384 => crypto.Aes256Gcm.decrypt(out, ct, tag, ad, n, self.key),
            .chacha20_poly1305_sha256 => crypto.ChaCha20Poly1305.decrypt(out, ct, tag, ad, n, self.key),
        };
        r catch return error.decrypt_error;
        self.seq += 1;
    }
};

fn key_len(s: Suite) usize {
    return if (s == .aes128_gcm_sha256) 16 else 32;
}

// HKDF-Expand-Label（RFC 8446 第 7.1 节）
fn expand_label(H: type, out: []u8, secret: []const u8, label: []const u8, context: []const u8) void {
    var info: [2 + 1 + 6 + 255 + 1 + 64]u8 = undefined;
    info[0] = #trunc(u8, out.len >> 8);
    info[1] = #trunc(u8, out.len);
    info[2] = #trunc(u8, 6 + label.len);
    mem.copy(info[3..9], "tls13 ");
    mem.copy(info[9 .. 9 + label.len], label);
    var n = 9 + label.len;
    info[n] = #trunc(u8, context.len);
    mem.copy(info[n + 1 .. n + 1 + context.len], context);
    n += 1 + context.len;
    var prk: [H.digest_len]u8 = undefined;
    mem.copy(&prk, secret[0..H.digest_len]);
    crypto.Hkdf(H).expand(out, info[0..n], prk);
}

// TLS 1.2 的 PRF（RFC 5246 第 5 节）：P_hash(secret, label || seed)，A(0) = label || seed，A(i) = HMAC(secret, A(i-1))
fn prf(H: type, out: []u8, secret: []const u8, label: []const u8, seed: []const u8) void {
    var m = crypto.Hmac(H).init(secret);
    m.update(label);
    m.update(seed);
    var a = m.final();
    var done: usize = 0;
    while (done < out.len) {
        var p = crypto.Hmac(H).init(secret);
        p.update(&a);
        p.update(label);
        p.update(seed);
        const block = p.final();
        const n = #min(out.len - done, H.digest_len);
        mem.copy(out[done .. done + n], block[0..n]);
        done += n;
        var q = crypto.Hmac(H).init(secret);
        q.update(&a);
        a = q.final();
    }
}

// 1.2 的密钥块：客户端写的密钥、服务器写的密钥、客户端的 IV、服务器的 IV（AEAD 没有 MAC 的密钥；GCM 的 IV 是 4 字节的 salt）
fn protections12(H: type, suite: Suite, master: *const [48]u8, client_random: *const [32]u8, server_random: *const [32]u8, client: *Protection, server: *Protection) void {
    const kl = key_len(suite);
    const ivl: usize = if (suite == .chacha20_poly1305_sha256) 12 else 4;
    var seed: [64]u8 = undefined;
    mem.copy(seed[0..32], server_random);
    mem.copy(seed[32..64], client_random);
    var kb: [2 * 32 + 2 * 12]u8 = undefined;
    prf(H, kb[0 .. 2 * kl + 2 * ivl], master, "key expansion", &seed);
    client.* = .{ .suite, .key = #zero([32]u8), .iv = #zero([12]u8), .secret = #zero([48]u8) };
    server.* = .{ .suite, .key = #zero([32]u8), .iv = #zero([12]u8), .secret = #zero([48]u8) };
    mem.copy(client.key[0..kl], kb[0..kl]);
    mem.copy(server.key[0..kl], kb[kl .. 2 * kl]);
    mem.copy(client.iv[0..ivl], kb[2 * kl .. 2 * kl + ivl]);
    mem.copy(server.iv[0..ivl], kb[2 * kl + ivl .. 2 * kl + 2 * ivl]);
}

// 1.2 的 Finished：PRF(master, label, 到现在的握手消息的哈希) 的前 12 个字节
fn finished12(H: type, master: *const [48]u8, label: []const u8, transcript: []const u8) [12]u8 {
    const h = H.hash(transcript);
    var out: [12]u8 = undefined;
    prf(H, &out, master, label, &h);
    return out;
}

// 1.2 的主密钥：对面给了扩展主密钥就用到 ClientKeyExchange 为止的握手哈希（RFC 7627），不给照 RFC 5246 用两个随机数
fn master12(H: type, out: *[48]u8, pms: []const u8, ems: bool, transcript: []const u8, client_random: *const [32]u8, server_random: *const [32]u8) void {
    if (ems) {
        const h = H.hash(transcript);
        prf(H, out, pms, "extended master secret", &h);
        return;
    }
    var seed: [64]u8 = undefined;
    mem.copy(seed[0..32], client_random);
    mem.copy(seed[32..64], server_random);
    prf(H, out, pms, "master secret", &seed);
}

// 1.2 的签名算法（ServerKeyExchange）：只认 ClientHello 里给了的那几个
fn sig_algo12(scheme: u32) Error!x509.SigAlgo {
    return switch (scheme) {
        0x0401 => .rsa_pkcs1_sha256,
        0x0501 => .rsa_pkcs1_sha384,
        0x0601 => .rsa_pkcs1_sha512,
        0x0403 => .ecdsa_sha256,
        0x0503 => .ecdsa_sha384,
        0x0804 => .rsa_pss_sha256,
        0x0805 => .rsa_pss_sha384,
        0x0806 => .rsa_pss_sha512,
        0x0807 => .ed25519,
        else => error.illegal_parameter,
    };
}

// 1.2 的套件：AEAD 和哈希同 1.3 的三种，另外记着认证用 ECDSA 还是 RSA
fn suite12(id: u32, rsa_auth: *bool) ?Suite {
    rsa_auth.* = id == 0xc02f or id == 0xc030 or id == 0xcca8;
    return switch (id) {
        0xc02b, 0xc02f => .aes128_gcm_sha256,
        0xc02c, 0xc030 => .aes256_gcm_sha384,
        0xcca9, 0xcca8 => .chacha20_poly1305_sha256,
        else => null,
    };
}

// ServerKeyExchange 签的内容：client_random || server_random || ECParameters || 公钥
fn ske_content(out: *[64 + 4 + 255]u8, client_random: *const [32]u8, server_random: *const [32]u8, params: []const u8) []const u8 {
    mem.copy(out[0..32], client_random);
    mem.copy(out[32..64], server_random);
    mem.copy(out[64 .. 64 + params.len], params);
    return out[0 .. 64 + params.len];
}

fn derive_protection(H: type, suite: Suite, secret: []const u8) Protection {
    var p = Protection{ .suite, .key = #zero([32]u8), .iv = undefined, .secret = #zero([48]u8) };
    expand_label(H, p.key[0..key_len(suite)], secret, "key", "");
    expand_label(H, &p.iv, secret, "iv", "");
    mem.copy(p.secret[0..H.digest_len], secret[0..H.digest_len]);
    return p;
}

// 握手消息的读写：大端的整数、带长度的向量
const Reader = struct {
    s: []const u8,

    fn int(self: *Reader, comptime n: usize) Error!u32 {
        if (self.s.len < n) return error.decode_error;
        var v: u32 = 0;
        for (0..n) |i| v = v << 8 | self.s[i];
        self.s = self.s[n..];
        return v;
    }

    fn bytes(self: *Reader, n: usize) Error![]const u8 {
        if (self.s.len < n) return error.decode_error;
        const out = self.s[0..n];
        self.s = self.s[n..];
        return out;
    }

    // 前面带 n 个字节长度的一段
    fn vec(self: *Reader, comptime n: usize) Error![]const u8 {
        const len = self.int(n) catch |err| return err;
        return self.bytes(len);
    }
};

fn put_int(out: *List(u8), a: mem.Allocator, v: usize, n: usize) mem.Error!void {
    var i = n;
    while (i > 0) {
        i -= 1;
        out.push(a, #trunc(u8, v >> ((8 * i) as u6))) catch |err| return err;
    }
}

// HelloRetryRequest 的随机数（SHA-256("HelloRetryRequest")）
const hrr_random = [32]u8{ 0xcf, 0x21, 0xad, 0x74, 0xe5, 0x9a, 0x61, 0x11, 0xbe, 0x1d, 0x8c, 0x02, 0x1e, 0x65, 0xb8, 0x91, 0xc2, 0xa2, 0x11, 0x16, 0x7a, 0xbb, 0x8c, 0x5e, 0x07, 0x9e, 0x09, 0xe2, 0xc8, 0xa8, 0x33, 0x9c };

const group_x25519: u32 = 0x001d;
const group_p256: u32 = 0x0017;
const group_p384: u32 = 0x0018;

pub const Conn = struct {
    a: mem.Allocator,
    r: io.Reader,
    w: io.Writer,
    failure: ?Error = null,
    alert: ?u8 = null, // 对面发的警报
    cert_failure: ?x509.Error = null,
    alpn_buf: [255]u8 = undefined, // 服务器选的应用层协议（alpn() 给出来）
    alpn_len: usize = 0,
    // 记录层
    rec: []u8, // 读进来的一条记录
    plain: []u8, // 解开的明文：[plain_pos, plain_len) 还没给出去
    plain_pos: usize = 0,
    plain_len: usize = 0,
    read_p: Protection = undefined,
    write_p: Protection = undefined,
    read_enc: bool = false, // 读的一边加密了（1.3 两边一起开；1.2 各自在 ChangeCipherSpec 以后开）
    write_enc: bool = false,
    v12: bool = false, // 谈成的是 TLS 1.2
    expect_ccs: bool = false, // 1.2：等着对面的 ChangeCipherSpec（别的时候来了是 unexpected_message）
    is_server: bool = false,
    eof: bool = false,
    closed: bool = false,
    hs_hash: HashKind = .sha256,

    pub fn connect(a: mem.Allocator, r: io.Reader, w: io.Writer, opts: Options) Error!Conn {
        const rec = mem.alloc(a, u8, 5 + max_cipher) catch return error.out_of_memory;
        const plain = mem.alloc(a, u8, max_cipher) catch { mem.free(a, rec); return error.out_of_memory; };
        var self = Conn{ .a, .r, .w, .rec, .plain };
        var hs = Handshake{ .c = &self, .opts };
        const outcome: Error!Conn = finish: {
            hs.run() catch |e| {
                if (e != error.alert and e != error.read_failed and e != error.write_failed and e != error.truncated) self.send_alert(alert_for(e));
                if (opts.diagnostics) |d| d.* = .{ .cert_failure = self.cert_failure, .alert = self.alert };
                break :finish e;
            };
            self.alpn_len = hs.alpn_len;
            break :finish self;
        };
        hs.deinit();
        if (outcome) |_| {} else |_| { mem.free(a, plain); mem.free(a, rec); }
        return outcome;
    }

    // 服务器一边的握手（见文件末尾的 ServerHandshake）
    pub fn accept(a: mem.Allocator, r: io.Reader, w: io.Writer, opts: ServerOptions) Error!Conn {
        return accept_conn(a, r, w, opts);
    }

    pub fn deinit(self: *Conn) void {
        mem.free(self.a, self.rec);
        mem.free(self.a, self.plain);
    }

    pub fn reader(self: *Conn) io.Reader {
        return self as io.Reader;
    }

    // 服务器选的应用层协议（没谈 ALPN 是空的）
    pub fn alpn(self: *const Conn) []const u8 {
        return self.alpn_buf[0..self.alpn_len];
    }

    // 谈成的版本：0x0304 是 TLS 1.3、0x0303 是 1.2
    pub fn version(self: *const Conn) u16 {
        return if (self.v12) 0x0303 else 0x0304;
    }

    pub fn writer(self: *Conn) io.Writer {
        return self as io.Writer;
    }

    // 明文；0 是对面 close_notify 了
    pub fn read(self: *Conn, buf: []u8) io.Error!usize {
        if (buf.len == 0) return 0;
        while (self.plain_pos == self.plain_len) {
            if (self.failure != null) return error.read_failed;
            if (self.eof) return 0;
            self.next_app_record() catch |e| {
                self.failure = e;
                return error.read_failed;
            };
        }
        const n = #min(buf.len, self.plain_len - self.plain_pos);
        mem.copy(buf[0..n], self.plain[self.plain_pos .. self.plain_pos + n]);
        self.plain_pos += n;
        return n;
    }

    pub fn write(self: *Conn, data: []const u8) io.Error!void {
        if (self.failure != null or self.closed) return error.write_failed;
        var rest = data;
        while (rest.len > 0) {
            const n = #min(rest.len, max_record);
            self.write_record(23, rest[0..n]) catch |e| {
                self.failure = e;
                return error.write_failed;
            };
            rest = rest[n..];
        }
    }

    pub fn flush(self: *Conn) io.Error!void {
        return self.w.flush();
    }

    // 发 close_notify（之后不能再写；读还可以读到对面关）
    pub fn close(self: *Conn) void {
        if (self.closed or self.failure != null) return;
        self.closed = true;
        self.write_record(21, &.{ 1, 0 }) catch return;
        self.w.flush() catch return;
    }

    fn send_alert(self: *Conn, desc: u8) void {
        const body = [2]u8{ 2, desc };
        self.write_record(21, &body) catch return;
        self.w.flush() catch return;
    }

    // 写一条记录（加密了以后：1.3 的内层内容类型放在明文最后、外面一律写 application_data；1.2 的类型照写，AES-GCM 前面带显式的 nonce）
    fn write_record(self: *Conn, ctype: u8, data: []const u8) Error!void {
        var buf: [5 + 8 + max_record + 1 + 16]u8 = undefined;
        if (self.write_enc and self.v12) {
            const ex: usize = if (self.write_p.suite == .chacha20_poly1305_sha256) 0 else 8;
            const clen = ex + data.len + 16;
            buf[0] = ctype;
            buf[1] = 3;
            buf[2] = 3;
            buf[3] = #trunc(u8, clen >> 8);
            buf[4] = #trunc(u8, clen);
            var ad: [13]u8 = undefined;
            additional12(&ad, self.write_p.seq, ctype, data.len);
            if (ex > 0) mem.copy(buf[5..13], ad[0..8]); // 显式的 nonce 就是序号
            var tag: [16]u8 = undefined;
            self.write_p.seal(buf[5 + ex .. 5 + ex + data.len], &tag, data, &ad);
            mem.copy(buf[5 + ex + data.len .. 5 + clen], &tag);
            self.w.write(buf[0 .. 5 + clen]) catch return error.write_failed;
            return;
        }
        if (!self.write_enc) {
            buf[0] = ctype;
            buf[1] = 3;
            // ClientHello 的记录写 0x0301（同各家的兼容写法）；谈成 1.2 以后的明文记录（ClientKeyExchange）要写 0x0303
            buf[2] = if (ctype == 22 and !self.is_server and !self.v12) 1 else 3;
            buf[3] = #trunc(u8, data.len >> 8);
            buf[4] = #trunc(u8, data.len);
            mem.copy(buf[5 .. 5 + data.len], data);
            self.w.write(buf[0 .. 5 + data.len]) catch return error.write_failed;
            return;
        }
        var inner: [max_record + 1]u8 = undefined;
        mem.copy(inner[0..data.len], data);
        inner[data.len] = ctype;
        const clen = data.len + 1 + 16;
        buf[0] = 23;
        buf[1] = 3;
        buf[2] = 3;
        buf[3] = #trunc(u8, clen >> 8);
        buf[4] = #trunc(u8, clen);
        var tag: [16]u8 = undefined;
        self.write_p.seal(buf[5 .. 5 + data.len + 1], &tag, inner[0 .. data.len + 1], buf[0..5]);
        mem.copy(buf[5 + data.len + 1 .. 5 + clen], &tag);
        self.w.write(buf[0 .. 5 + clen]) catch return error.write_failed;
    }

    fn read_full(self: *Conn, out: []u8) Error!void {
        var got: usize = 0;
        while (got < out.len) {
            const n = self.r.read(out[got..]) catch return error.read_failed;
            if (n == 0) return error.truncated;
            got += n;
        }
    }

    // 读一条记录、解开：内容类型，明文在 self.plain[0..len]
    fn read_record(self: *Conn) Error!Record {
        while (true) {
            self.read_full(self.rec[0..5]) catch |err| return err;
            const ctype = self.rec[0];
            const len = (self.rec[3] as usize) << 8 | self.rec[4];
            if (self.rec[1] != 3) return error.decode_error;
            if (len > (if (self.read_enc) max_cipher else max_record)) return error.record_overflow;
            self.read_full(self.rec[5 .. 5 + len]) catch |err| return err;
            const body = self.rec[5 .. 5 + len];
            if (ctype == 20) {
                if (len != 1 or body[0] != 1) return error.unexpected_message;
                if (!self.v12) continue; // 1.3：兼容中间设备的，丢掉
                // 1.2：从下一条起对面加密了（序号从 0 起）；只能在等它的时候来
                if (!self.expect_ccs or self.read_enc) return error.unexpected_message;
                self.read_enc = true;
                self.expect_ccs = false;
                continue;
            }
            if (self.read_enc and self.v12) return self.open12(ctype, body);
            if (!self.read_enc or ctype != 23) {
                if (self.read_enc) return error.unexpected_message; // 加密以后只有 application_data
                mem.copy(self.plain[0..len], body);
                return .{ .ctype, .len };
            }
            if (len < 17) return error.decode_error;
            var tag: [16]u8 = undefined;
            mem.copy(&tag, body[len - 16 .. len]);
            self.read_p.open(self.plain[0 .. len - 16], body[0 .. len - 16], tag, self.rec[0..5]) catch |err| return err;
            // 去掉补的 0，最后一个非 0 的字节是真正的内容类型
            var n = len - 16;
            while (n > 0 and self.plain[n - 1] == 0) n -= 1;
            if (n == 0) return error.unexpected_message;
            if (n - 1 > max_record) return error.record_overflow;
            return .{ .ctype = self.plain[n - 1], .len = n - 1 };
        }
    }

    // 1.2 的加密记录：AES-GCM 前 8 个字节是显式的 nonce，附加数据是 序号 || 类型 || 版本 || 明文长度
    fn open12(self: *Conn, ctype: u8, body: []const u8) Error!Record {
        const ex: usize = if (self.read_p.suite == .chacha20_poly1305_sha256) 0 else 8;
        if (body.len < ex + 16) return error.decode_error;
        const plen = body.len - ex - 16;
        if (plen > max_record) return error.record_overflow;
        var ad: [13]u8 = undefined;
        additional12(&ad, self.read_p.seq, ctype, plen);
        var n = self.read_p.nonce();
        if (ex > 0) mem.copy(n[4..12], body[0..8]);
        var tag: [16]u8 = undefined;
        mem.copy(&tag, body[ex + plen ..]);
        self.read_p.open_with(n, self.plain[0..plen], body[ex .. ex + plen], tag, &ad) catch |err| return err;
        return .{ .ctype, .len = plen };
    }

    // 握手以后：下一条应用数据（握手消息：NewSessionTicket 丢掉、KeyUpdate 照做；警报：close_notify 是读完了）
    fn next_app_record(self: *Conn) Error!void {
        while (true) {
            const r = self.read_record() catch |err| return err;
            switch (r.ctype) {
                23 => {
                    self.plain_pos = 0;
                    self.plain_len = r.len;
                    if (r.len > 0) return;
                },
                21 => {
                    if (r.len >= 2 and self.plain[1] == 0) {
                        self.eof = true;
                        return;
                    }
                    self.alert = if (r.len >= 2) self.plain[1] else 0;
                    return error.alert;
                },
                22 => self.post_handshake(self.plain[0..r.len]) catch |err| return err,
                else => return error.unexpected_message,
            }
        }
    }

    fn post_handshake(self: *Conn, msgs_in: []const u8) Error!void {
        var msgs = Reader{ .s = msgs_in };
        while (msgs.s.len > 0) {
            const typ = msgs.int(1) catch |err| return err;
            const body = msgs.vec(3) catch |err| return err;
            if (typ == 4) continue; // NewSessionTicket：不做会话恢复
            if (self.v12) {
                if (typ == 0 and !self.is_server) continue; // HelloRequest：不重协商，不理（RFC 5246 第 7.4.1.1 节允许）
                return error.unexpected_message;
            }
            if (typ != 24 or body.len != 1 or body[0] > 1) return error.unexpected_message;
            // KeyUpdate：换读的密钥；要求了的话也换写的、告诉对面
            self.read_p = self.next_protection(&self.read_p);
            if (body[0] == 1) {
                self.write_record(22, &.{ 24, 0, 0, 1, 0 }) catch |err| return err;
                self.write_p = self.next_protection(&self.write_p);
            }
        }
    }

    fn next_protection(self: *const Conn, p: *const Protection) Protection {
        if (self.hs_hash == .sha384) return next_secret(crypto.Sha384, p);
        return next_secret(crypto.Sha256, p);
    }
};

fn next_secret(H: type, p: *const Protection) Protection {
    var s: [H.digest_len]u8 = undefined;
    expand_label(H, &s, p.secret[0..H.digest_len], "traffic upd", "");
    return derive_protection(H, p.suite, &s);
}

const Record = struct {
    ctype: u8,
    len: usize,
};

// 1.2 的附加数据：序号（8）|| 类型 || 版本 3.3 || 明文长度（2）
fn additional12(ad: *[13]u8, seq: u64, ctype: u8, len: usize) void {
    for (0..8) |i| ad[i] = #trunc(u8, seq >> ((56 - 8 * i) as u6));
    ad[8] = ctype;
    ad[9] = 3;
    ad[10] = 3;
    ad[11] = #trunc(u8, len >> 8);
    ad[12] = #trunc(u8, len);
}

// 错误对应的警报（RFC 8446 第 6.2 节）
fn alert_for(e: Error) u8 {
    return switch (e) {
        error.protocol_version => 70,
        error.unexpected_message => 10,
        error.decode_error => 50,
        error.handshake_failure => 40,
        error.illegal_parameter => 47,
        error.bad_certificate => 42,
        error.decrypt_error => 51,
        error.record_overflow => 22,
        else => 80, // internal_error
    };
}

// ---------------------------------------------------------------- 握手

const Handshake = struct {
    c: *Conn,
    opts: Options,
    transcript: List(u8) = .{}, // 到现在为止的握手消息（选了套件以后按需哈希）
    msgs: List(u8) = .{}, // 读进来还没处理完的握手消息
    msg_pos: usize = 0,
    x25519_secret: [32]u8 = undefined,
    p256: crypto.P256.KeyPair = undefined,
    p384: crypto.P384.KeyPair = undefined,
    random: [32]u8 = undefined,
    session_id: [32]u8 = undefined,
    alpn_len: usize = 0,

    fn deinit(self: *Handshake) void {
        self.transcript.deinit(self.c.a);
        self.msgs.deinit(self.c.a);
    }

    fn run(self: *Handshake) Error!void {
        crypto.random_bytes(&self.random);
        crypto.random_bytes(&self.session_id);
        crypto.random_bytes(&self.x25519_secret);
        self.p256 = crypto.P256.KeyPair.generate();
        var hello: List(u8) = .{};
        const first_groups = [2]u32{ group_x25519, group_p256 };
        self.client_hello(&hello, &first_groups, "") catch |err| { hello.deinit(self.c.a); return err; };
        self.send_handshake(hello.items) catch |err| { hello.deinit(self.c.a); return err; };
        var sh = self.next_message(2) catch |err| { hello.deinit(self.c.a); return err; };
        var info = self.server_hello(sh) catch |err| { hello.deinit(self.c.a); return err; };
        if (info.v12) {
            self.c.v12 = true;
            if (info.suite == .aes256_gcm_sha384) { const exit_value: Error!void = self.rest12(crypto.Sha384, info); hello.deinit(self.c.a); return exit_value; };
            const exit_value: Error!void = self.rest12(crypto.Sha256, info);
            hello.deinit(self.c.a);
            return exit_value;
        }
        if (info.retry) {
            // HelloRetryRequest：第一个 ClientHello 在记录里换成它的哈希（message_hash），用服务器要的组再发一次
            if (info.group != group_x25519 and info.group != group_p256 and info.group != group_p384) { hello.deinit(self.c.a); return error.illegal_parameter; };
            if (info.group == group_p384) self.p384 = crypto.P384.KeyPair.generate();
            self.replace_first_hello(info.suite) catch |err| { hello.deinit(self.c.a); return err; };
            hello.clear();
            const groups = [1]u32{info.group};
            self.client_hello(&hello, &groups, info.cookie) catch |err| { hello.deinit(self.c.a); return err; };
            self.send_handshake(hello.items) catch |err| { hello.deinit(self.c.a); return err; };
            sh = self.next_message(2) catch |err| { hello.deinit(self.c.a); return err; };
            const second = self.server_hello(sh) catch |err| { hello.deinit(self.c.a); return err; };
            if (second.retry or second.suite != info.suite or second.group != info.group) { hello.deinit(self.c.a); return error.illegal_parameter; };
            info = second;
        }
        if (info.suite == .aes256_gcm_sha384) {
            self.c.hs_hash = .sha384;
            const exit_value: Error!void = self.rest(crypto.Sha384, info);
            hello.deinit(self.c.a);
            return exit_value;
        }
        const exit_value: Error!void = self.rest(crypto.Sha256, info);
        hello.deinit(self.c.a);
        return exit_value;
    }

    fn client_hello(self: *Handshake, out: *List(u8), groups: []const u32, cookie: []const u8) Error!void {
        const a = self.c.a;
        var b: List(u8) = .{};
        put_int(&b, a, 0x0303, 2) catch |err| { b.deinit(a); return err; };
        b.append_slice(a, &self.random) catch |err| { b.deinit(a); return err; };
        b.push(a, 32) catch |err| { b.deinit(a); return err; };
        b.append_slice(a, &self.session_id) catch |err| { b.deinit(a); return err; };
        // 1.3 的三个套件；1.2 的六个（ECDHE + AEAD）；不压缩
        if (self.opts.tls12) {
            b.append_slice(a, &.{ 0, 18, 0x13, 0x01, 0x13, 0x02, 0x13, 0x03, 0xc0, 0x2b, 0xc0, 0x2f, 0xc0, 0x2c, 0xc0, 0x30, 0xcc, 0xa9, 0xcc, 0xa8, 1, 0 }) catch |err| { b.deinit(a); return err; };
        } else {
            b.append_slice(a, &.{ 0, 6, 0x13, 0x01, 0x13, 0x02, 0x13, 0x03, 1, 0 }) catch |err| { b.deinit(a); return err; };
        }
        var ext: List(u8) = .{};
        // server_name（是 IP 时不发）
        var ipb: [16]u8 = undefined;
        const host = self.opts.host;
        if (io.Address.parse(host) == null and !is_ip4(host, &ipb)) {
            put_int(&ext, a, 0, 2) catch |err| { ext.deinit(a); b.deinit(a); return err; };
            put_int(&ext, a, host.len + 5, 2) catch |err| { ext.deinit(a); b.deinit(a); return err; };
            put_int(&ext, a, host.len + 3, 2) catch |err| { ext.deinit(a); b.deinit(a); return err; };
            ext.push(a, 0) catch |err| { ext.deinit(a); b.deinit(a); return err; };
            put_int(&ext, a, host.len, 2) catch |err| { ext.deinit(a); b.deinit(a); return err; };
            ext.append_slice(a, host) catch |err| { ext.deinit(a); b.deinit(a); return err; };
        }
        // supported_versions：1.3（和 1.2）
        if (self.opts.tls12) {
            ext.append_slice(a, &.{ 0, 43, 0, 5, 4, 3, 4, 3, 3 }) catch |err| { ext.deinit(a); b.deinit(a); return err; };
            // 1.2 要的：点的格式只有不压缩的、扩展主密钥、安全的重协商（空的）
            ext.append_slice(a, &.{ 0, 11, 0, 2, 1, 0, 0, 23, 0, 0, 0xff, 0x01, 0, 1, 0 }) catch |err| { ext.deinit(a); b.deinit(a); return err; };
        } else {
            ext.append_slice(a, &.{ 0, 43, 0, 3, 2, 3, 4 }) catch |err| { ext.deinit(a); b.deinit(a); return err; };
        }
        // supported_groups
        ext.append_slice(a, &.{ 0, 10, 0, 8, 0, 6, 0, 0x1d, 0, 0x17, 0, 0x18 }) catch |err| { ext.deinit(a); b.deinit(a); return err; };
        // signature_algorithms
        const sigs = [_]u8{ 0x04, 0x03, 0x05, 0x03, 0x08, 0x07, 0x08, 0x04, 0x08, 0x05, 0x08, 0x06, 0x04, 0x01, 0x05, 0x01, 0x06, 0x01 };
        put_int(&ext, a, 13, 2) catch |err| { ext.deinit(a); b.deinit(a); return err; };
        put_int(&ext, a, sigs.len + 2, 2) catch |err| { ext.deinit(a); b.deinit(a); return err; };
        put_int(&ext, a, sigs.len, 2) catch |err| { ext.deinit(a); b.deinit(a); return err; };
        ext.append_slice(a, &sigs) catch |err| { ext.deinit(a); b.deinit(a); return err; };
        // key_share
        var shares: List(u8) = .{};
        const failed_with: ?Error = finish: {
            for (groups) |g| {
                put_int(&shares, a, g, 2) catch |err| break :finish err;
                if (g == group_x25519) {
                    const pk = crypto.X25519.public_key(self.x25519_secret);
                    put_int(&shares, a, 32, 2) catch |err| break :finish err;
                    shares.append_slice(a, &pk) catch |err| break :finish err;
                } else if (g == group_p256) {
                    var pk: [65]u8 = undefined;
                    self.p256.public_key.to_sec1(&pk);
                    put_int(&shares, a, 65, 2) catch |err| break :finish err;
                    shares.append_slice(a, &pk) catch |err| break :finish err;
                } else {
                    var pk: [97]u8 = undefined;
                    self.p384.public_key.to_sec1(&pk);
                    put_int(&shares, a, 97, 2) catch |err| break :finish err;
                    shares.append_slice(a, &pk) catch |err| break :finish err;
                }
            }
            put_int(&ext, a, 51, 2) catch |err| break :finish err;
            put_int(&ext, a, shares.items.len + 2, 2) catch |err| break :finish err;
            put_int(&ext, a, shares.items.len, 2) catch |err| break :finish err;
            ext.append_slice(a, shares.items) catch |err| break :finish err;
            // ALPN
            if (self.opts.alpn.len > 0) {
                var list: List(u8) = .{};
                for (self.opts.alpn) |p| {
                    list.push(a, #trunc(u8, p.len)) catch |err| { list.deinit(a); break :finish err; };
                    list.append_slice(a, p) catch |err| { list.deinit(a); break :finish err; };
                }
                put_int(&ext, a, 16, 2) catch |err| { list.deinit(a); break :finish err; };
                put_int(&ext, a, list.items.len + 2, 2) catch |err| { list.deinit(a); break :finish err; };
                put_int(&ext, a, list.items.len, 2) catch |err| { list.deinit(a); break :finish err; };
                ext.append_slice(a, list.items) catch |err| { list.deinit(a); break :finish err; };
                list.deinit(a);
            }
            if (cookie.len > 0) {
                put_int(&ext, a, 44, 2) catch |err| break :finish err;
                put_int(&ext, a, cookie.len + 2, 2) catch |err| break :finish err;
                put_int(&ext, a, cookie.len, 2) catch |err| break :finish err;
                ext.append_slice(a, cookie) catch |err| break :finish err;
            }
            put_int(&b, a, ext.items.len, 2) catch |err| break :finish err;
            b.append_slice(a, ext.items) catch |err| break :finish err;
            out.push(a, 1) catch |err| break :finish err;
            put_int(out, a, b.items.len, 3) catch |err| break :finish err;
            out.append_slice(a, b.items) catch |err| break :finish err;
            break :finish null;
        };
        shares.deinit(a);
        ext.deinit(a);
        b.deinit(a);
        if (failed_with) |failure_value| return failure_value;
    }

    fn send_handshake(self: *Handshake, msg: []const u8) Error!void {
        self.transcript.append_slice(self.c.a, msg) catch |err| return err;
        var rest = msg;
        while (rest.len > 0) {
            const n = #min(rest.len, max_record);
            self.c.write_record(22, rest[0..n]) catch |err| return err;
            rest = rest[n..];
        }
        self.c.w.flush() catch return error.write_failed;
    }

    // 下一个握手消息（整个，连类型和长度），要是 typ 类型的；记进 transcript
    fn next_message(self: *Handshake, typ: u8) Error![]const u8 {
        const m = self.next_any() catch |err| return err;
        if (m[0] != typ) return error.unexpected_message;
        return m;
    }

    fn next_any(self: *Handshake) Error![]const u8 {
        while (true) {
            const have = self.msgs.items[self.msg_pos..];
            if (have.len >= 4) {
                const len = (have[1] as usize) << 16 | (have[2] as usize) << 8 | have[3];
                if (len > 1 << 17) return error.decode_error;
                if (have.len >= 4 + len) {
                    const m = have[0 .. 4 + len];
                    self.msg_pos += 4 + len;
                    self.transcript.append_slice(self.c.a, m) catch |err| return err;
                    // 返回的切片指着 msgs：下一次 next_any 之前有效（transcript 有一份拷贝）
                    return self.transcript.items[self.transcript.items.len - m.len ..];
                }
            }
            // 用掉的挪走，读下一条记录
            if (self.msg_pos > 0) {
                const left = self.msgs.items.len - self.msg_pos;
                mem.copy_forwards(self.msgs.items[0..left], self.msgs.items[self.msg_pos..]);
                self.msgs.items = self.msgs.items[0..left];
                self.msg_pos = 0;
            }
            const r = self.c.read_record() catch |err| return err;
            if (r.ctype == 21) {
                self.c.alert = if (r.len >= 2) self.c.plain[1] else 0;
                return error.alert;
            }
            if (r.ctype != 22) return error.unexpected_message;
            self.msgs.append_slice(self.c.a, self.c.plain[0..r.len]) catch |err| return err;
        }
    }

    const Hello = struct {
        retry: bool,
        suite: Suite,
        group: u32,
        share: []const u8,
        cookie: []const u8,
        // 1.2 的
        v12: bool = false,
        rsa_auth: bool = false, // ECDHE_RSA 的套件（不然是 ECDHE_ECDSA）
        ems: bool = false, // 对面认扩展主密钥
        server_random: [32]u8 = undefined,
    };

    fn server_hello(self: *Handshake, msg: []const u8) Error!Hello {
        var r = Reader{ .s = msg[4..] };
        if ((r.int(2) catch |err| return err) != 0x0303) return error.protocol_version;
        const random = r.bytes(32) catch |err| return err;
        const sid = r.vec(1) catch |err| return err;
        const suite_id = r.int(2) catch |err| return err;
        if ((r.int(1) catch |err| return err) != 0) return error.illegal_parameter;
        var h = Hello{ .retry = random == hrr_random[0..], .suite = .aes128_gcm_sha256, .group = 0, .share = "", .cookie = "" };
        mem.copy(&h.server_random, random);
        var exts = Reader{ .s = if (r.s.len == 0) "" else r.vec(2) catch |err| return err };
        var version: u32 = 0x0303;
        var reneg_ok = true;
        while (exts.s.len > 0) {
            const typ = exts.int(2) catch |err| return err;
            const raw = exts.vec(2) catch |err| return err;
            var body = Reader{ .s = raw };
            switch (typ) {
                43 => version = body.int(2) catch |err| return err,
                51 => {
                    h.group = body.int(2) catch |err| return err;
                    if (!h.retry) h.share = body.vec(2) catch |err| return err;
                },
                44 => h.cookie = body.vec(2) catch |err| return err,
                16 => self.alpn_ext(raw) catch |err| return err, // 1.2 的 ALPN 在 ServerHello 里
                23 => h.ems = true,
                0xff01 => reneg_ok = raw.len == 1 and raw[0] == 0, // 第一次握手：空的
                else => {},
            }
        }
        if (version == 0x0303) {
            // TLS 1.2：要许了 1.2、套件是我们给的，随机数的最后 8 个字节不能是降级的标记（DOWNGRD 01 / 00）
            if (!self.opts.tls12) return error.protocol_version;
            if (random[24..31] == "DOWNGRD" and random[31] <= 1) return error.illegal_parameter;
            if (!reneg_ok) return error.handshake_failure;
            h.retry = false;
            h.v12 = true;
            h.suite = suite12(suite_id, &h.rsa_auth) orelse return error.illegal_parameter;
            return h;
        }
        if (version != 0x0304) return error.protocol_version;
        if (!(sid == self.session_id[0..])) return error.illegal_parameter;
        h.suite = switch (suite_id) {
            0x1301 => .aes128_gcm_sha256,
            0x1302 => .aes256_gcm_sha384,
            0x1303 => .chacha20_poly1305_sha256,
            else => return error.illegal_parameter,
        };
        if (h.group == 0) return error.handshake_failure;
        return h;
    }

    // HelloRetryRequest 以后：transcript 里第一个 ClientHello 换成 message_hash(它的哈希)
    fn replace_first_hello(self: *Handshake, suite: Suite) Error!void {
        const a = self.c.a;
        const t = self.transcript.items;
        const ch_len = 4 + ((t[1] as usize) << 16 | (t[2] as usize) << 8 | t[3]);
        var out: List(u8) = .{};
        if (suite == .aes256_gcm_sha384) {
            const d = crypto.Sha384.hash(t[0..ch_len]);
            out.append_slice(a, &.{ 254, 0, 0, 48 }) catch |err| { out.deinit(a); return err; };
            out.append_slice(a, &d) catch |err| { out.deinit(a); return err; };
        } else {
            const d = crypto.Sha256.hash(t[0..ch_len]);
            out.append_slice(a, &.{ 254, 0, 0, 32 }) catch |err| { out.deinit(a); return err; };
            out.append_slice(a, &d) catch |err| { out.deinit(a); return err; };
        }
        out.append_slice(a, t[ch_len..]) catch |err| { out.deinit(a); return err; };
        self.transcript.deinit(a);
        self.transcript = out;
    }

    fn transcript_hash(self: *const Handshake, H: type) [H.digest_len]u8 {
        return H.hash(self.transcript.items);
    }

    // ServerHello 以后：密钥、加密的握手消息、证书、Finished
    fn rest(self: *Handshake, H: type, info: Hello) Error!void {
        const c = self.c;
        const dl = H.digest_len;
        // 共享的秘密
        var shared: [48]u8 = undefined;
        var shared_len: usize = 0;
        if (info.group == group_x25519) {
            if (info.share.len != 32) return error.illegal_parameter;
            var peer: [32]u8 = undefined;
            mem.copy(&peer, info.share);
            const s = crypto.X25519.shared(self.x25519_secret, peer) catch return error.illegal_parameter;
            mem.copy(shared[0..32], &s);
            shared_len = 32;
        } else if (info.group == group_p256) {
            const pk = crypto.P256.PublicKey.from_sec1(info.share) catch return error.illegal_parameter;
            const s = crypto.P256.ecdh(self.p256.secret, pk) catch return error.illegal_parameter;
            mem.copy(shared[0..32], &s);
            shared_len = 32;
        } else if (info.group == group_p384) {
            const pk = crypto.P384.PublicKey.from_sec1(info.share) catch return error.illegal_parameter;
            const s = crypto.P384.ecdh(self.p384.secret, pk) catch return error.illegal_parameter;
            mem.copy(shared[0..48], &s);
            shared_len = 48;
        } else {
            return error.illegal_parameter;
        }
        // 密钥表（RFC 8446 第 7.1 节）
        const zeros = #zero([H.digest_len]u8);
        const early = crypto.Hkdf(H).extract(&zeros, &zeros);
        const empty_hash = H.hash("");
        var derived: [H.digest_len]u8 = undefined;
        expand_label(H, &derived, &early, "derived", &empty_hash);
        const hs_secret = crypto.Hkdf(H).extract(&derived, shared[0..shared_len]);
        const h_sh = self.transcript_hash(H);
        var c_hs: [H.digest_len]u8 = undefined;
        var s_hs: [H.digest_len]u8 = undefined;
        expand_label(H, &c_hs, &hs_secret, "c hs traffic", &h_sh);
        expand_label(H, &s_hs, &hs_secret, "s hs traffic", &h_sh);
        c.read_p = derive_protection(H, info.suite, &s_hs);
        c.write_p = derive_protection(H, info.suite, &c_hs);
        c.read_enc = true;
        c.write_enc = true;
        // EncryptedExtensions
        const ee = self.next_message(8) catch |err| return err;
        self.encrypted_extensions(ee) catch |err| return err;
        // CertificateRequest（可选）、Certificate、CertificateVerify
        var m = self.next_any() catch |err| return err;
        var cert_requested = false;
        if (m[0] == 13) {
            cert_requested = true;
            m = self.next_any() catch |err| return err;
        }
        if (m[0] != 11) return error.unexpected_message;
        var leaf_key_algo = x509.KeyAlgo.other;
        var leaf_key: [600]u8 = undefined;
        var leaf_key_len: usize = 0;
        self.certificates(m, true, &leaf_key_algo, &leaf_key, &leaf_key_len) catch |err| return err;
        const h_cert = self.transcript_hash(H);
        const cv = self.next_message(15) catch |err| return err;
        verify_certificate_verify(cv, &h_cert, leaf_key_algo, leaf_key[0..leaf_key_len]) catch |err| return err;
        // 服务器的 Finished
        const h_cv = self.transcript_hash(H);
        var s_fin_key: [H.digest_len]u8 = undefined;
        expand_label(H, &s_fin_key, &s_hs, "finished", "");
        var want: [H.digest_len]u8 = undefined;
        crypto.Hmac(H).create(&want, &h_cv, &s_fin_key);
        const fin = self.next_message(20) catch |err| return err;
        if (fin.len != 4 + dl or !crypto.timing_safe_eql(fin[4..], &want)) return error.decrypt_error;
        // 应用数据的密钥（到服务器的 Finished 为止的哈希）
        const h_sf = self.transcript_hash(H);
        expand_label(H, &derived, &hs_secret, "derived", &empty_hash);
        const master = crypto.Hkdf(H).extract(&derived, &zeros);
        var c_ap: [H.digest_len]u8 = undefined;
        var s_ap: [H.digest_len]u8 = undefined;
        expand_label(H, &c_ap, &master, "c ap traffic", &h_sf);
        expand_label(H, &s_ap, &master, "s ap traffic", &h_sf);
        // 兼容中间设备：加密的第二轮之前发一个 ChangeCipherSpec（RFC 8446 附录 D.4）
        const ccs = [_]u8{ 20, 3, 3, 0, 1, 1 };
        c.w.write(&ccs) catch return error.write_failed;
        if (cert_requested) (self.send_handshake(&.{ 11, 0, 0, 4, 0, 0, 0, 0 }) catch |err| return err); // 空的 Certificate：没有客户端证书
        const h_fin = self.transcript_hash(H);
        var c_fin_key: [H.digest_len]u8 = undefined;
        expand_label(H, &c_fin_key, &c_hs, "finished", "");
        var verify: [H.digest_len]u8 = undefined;
        crypto.Hmac(H).create(&verify, &h_fin, &c_fin_key);
        var cfin: [4 + 48]u8 = undefined;
        cfin[0] = 20;
        cfin[1] = 0;
        cfin[2] = 0;
        cfin[3] = #trunc(u8, dl);
        mem.copy(cfin[4 .. 4 + dl], &verify);
        self.send_handshake(cfin[0 .. 4 + dl]) catch |err| return err;
        c.read_p = derive_protection(H, info.suite, &s_ap);
        c.write_p = derive_protection(H, info.suite, &c_ap);
        // 握手记录里 Finished 后面跟着的（同一条记录里的 NewSessionTicket）交给读的那边
        if (self.msg_pos < self.msgs.items.len) (c.post_handshake(self.msgs.items[self.msg_pos..]) catch |err| return err);
    }

    fn encrypted_extensions(self: *Handshake, msg: []const u8) Error!void {
        var r = Reader{ .s = msg[4..] };
        var exts = Reader{ .s = r.vec(2) catch |err| return err };
        while (exts.s.len > 0) {
            const typ = exts.int(2) catch |err| return err;
            const body = exts.vec(2) catch |err| return err;
            if (typ == 16) (self.alpn_ext(body) catch |err| return err);
        }
    }

    // 服务器选的应用层协议（1.3 在 EncryptedExtensions 里、1.2 在 ServerHello 里）
    fn alpn_ext(self: *Handshake, raw: []const u8) Error!void {
        var body = Reader{ .s = raw };
        var list = Reader{ .s = body.vec(2) catch |err| return err };
        const proto = list.vec(1) catch |err| return err;
        if (proto.len == 0) return error.decode_error;
        mem.copy(self.c.alpn_buf[0..proto.len], proto);
        self.alpn_len = proto.len;
    }

    // Certificate：解析每张证书、验到根、对主机名；叶子的公钥拷出来给 CertificateVerify / ServerKeyExchange 用。
    // 1.3 的前面有 certificate_request_context、每张证书后面带扩展；1.2 的只有证书
    fn certificates(self: *Handshake, msg: []const u8, v13: bool, algo: *x509.KeyAlgo, key: *[600]u8, out_len: *usize) Error!void {
        var r = Reader{ .s = msg[4..] };
        if (v13) _ = r.vec(1) catch |err| return err; // certificate_request_context
        var list = Reader{ .s = r.vec(3) catch |err| return err };
        var certs: List(x509.Certificate) = .{};
        const failed_with: ?Error = finish: {
            while (list.s.len > 0) {
                const der = list.vec(3) catch |err| break :finish err;
                if (v13) _ = list.vec(2) catch |err| break :finish err; // 每张证书的扩展（OCSP、SCT）不看
                const cert = x509.Certificate.parse(der) catch |e| {
                    self.c.cert_failure = e;
                    break :finish error.bad_certificate;
                };
                certs.push(self.c.a, cert) catch |err| break :finish err;
            }
            if (certs.items.len == 0) break :finish error.bad_certificate;
            const now = self.opts.now orelse time.DateTime.now_utc().to_unix();
            x509.verify_chain(certs.items, self.opts.roots, self.opts.host, now) catch |e| {
                self.c.cert_failure = e;
                break :finish error.bad_certificate;
            };
            const leaf = &certs.items[0];
            if (leaf.public_key.len > key.len) break :finish error.bad_certificate;
            algo.* = leaf.key_algo;
            mem.copy(key[0..leaf.public_key.len], leaf.public_key);
            out_len.* = leaf.public_key.len;
            break :finish null;
        };
        certs.deinit(self.c.a);
        if (failed_with) |failure_value| return failure_value;
    }

    // TLS 1.2 的 ServerHello 以后（RFC 5246 第 7.3 节）：Certificate、ServerKeyExchange、[CertificateRequest]、ServerHelloDone；
    // 回 [空的 Certificate]、ClientKeyExchange、ChangeCipherSpec、Finished；等对面的 ChangeCipherSpec、Finished
    fn rest12(self: *Handshake, H: type, info: Hello) Error!void {
        const c = self.c;
        const cm = self.next_message(11) catch |err| return err;
        var leaf_key_algo = x509.KeyAlgo.other;
        var leaf_key: [600]u8 = undefined;
        var leaf_key_len: usize = 0;
        self.certificates(cm, false, &leaf_key_algo, &leaf_key, &leaf_key_len) catch |err| return err;
        const key = leaf_key[0..leaf_key_len];
        // 套件说了用哪种密钥签（ECDHE_ECDSA 的也认 Ed25519，RFC 8422）
        if (info.rsa_auth != (leaf_key_algo == .rsa)) return error.handshake_failure;
        // ServerKeyExchange：ECParameters（具名曲线）、对面的公钥、签名
        const ske = self.next_message(12) catch |err| return err;
        const body = ske[4..];
        if (body.len < 4 or body[0] != 3) return error.handshake_failure;
        const group = (body[1] as u32) << 8 | body[2];
        const plen = body[3] as usize;
        if (body.len < 4 + plen) return error.decode_error;
        const point = body[4 .. 4 + plen];
        var sr = Reader{ .s = body[4 + plen ..] };
        const scheme = sr.int(2) catch |err| return err;
        const sig = sr.vec(2) catch |err| return err;
        if (sr.s.len != 0) return error.decode_error;
        var content: [64 + 4 + 255]u8 = undefined;
        const signed = ske_content(&content, &self.random, &info.server_random, body[0 .. 4 + plen]);
        x509.verify_signature(sig_algo12(scheme) catch |err| return err, signed, sig, leaf_key_algo, key) catch return error.decrypt_error;
        // [CertificateRequest]、ServerHelloDone
        var m = self.next_any() catch |err| return err;
        var cert_requested = false;
        if (m[0] == 13) {
            cert_requested = true;
            m = self.next_any() catch |err| return err;
        }
        if (m[0] != 14 or m.len != 4) return error.unexpected_message;
        // 我们的那一半 ECDHE（用 ClientHello 里给 1.3 准备的密钥；P-384 现在才生成）和预主密钥
        var pms: [48]u8 = undefined;
        var pms_len: usize = 0;
        var mine: [97]u8 = undefined;
        var mine_len: usize = 0;
        if (group == group_x25519) {
            if (point.len != 32) return error.illegal_parameter;
            var peer: [32]u8 = undefined;
            mem.copy(&peer, point);
            const s = crypto.X25519.shared(self.x25519_secret, peer) catch return error.illegal_parameter;
            mem.copy(pms[0..32], &s);
            pms_len = 32;
            const pk = crypto.X25519.public_key(self.x25519_secret);
            mem.copy(mine[0..32], &pk);
            mine_len = 32;
        } else if (group == group_p256) {
            const pk = crypto.P256.PublicKey.from_sec1(point) catch return error.illegal_parameter;
            const s = crypto.P256.ecdh(self.p256.secret, pk) catch return error.illegal_parameter;
            mem.copy(pms[0..32], &s);
            pms_len = 32;
            var out: [65]u8 = undefined;
            self.p256.public_key.to_sec1(&out);
            mem.copy(mine[0..65], &out);
            mine_len = 65;
        } else if (group == group_p384) {
            self.p384 = crypto.P384.KeyPair.generate();
            const pk = crypto.P384.PublicKey.from_sec1(point) catch return error.illegal_parameter;
            const s = crypto.P384.ecdh(self.p384.secret, pk) catch return error.illegal_parameter;
            mem.copy(pms[0..48], &s);
            pms_len = 48;
            self.p384.public_key.to_sec1(&mine);
            mine_len = 97;
        } else {
            return error.illegal_parameter; // 不是我们给的组
        }
        if (cert_requested) (self.send_handshake(&.{ 11, 0, 0, 3, 0, 0, 0 }) catch |err| return err); // 空的 Certificate：没有客户端证书
        var cke: [5 + 97]u8 = undefined;
        cke[0] = 16;
        cke[1] = 0;
        cke[2] = 0;
        cke[3] = #trunc(u8, mine_len + 1);
        cke[4] = #trunc(u8, mine_len);
        mem.copy(cke[5 .. 5 + mine_len], mine[0..mine_len]);
        self.send_handshake(cke[0 .. 5 + mine_len]) catch |err| return err;
        // 主密钥、两个方向的密钥
        var master: [48]u8 = undefined;
        master12(H, &master, pms[0..pms_len], info.ems, self.transcript.items, &self.random, &info.server_random);
        protections12(H, info.suite, &master, &self.random, &info.server_random, &c.write_p, &c.read_p);
        // ChangeCipherSpec、Finished（加密的第一条）
        const ccs = [_]u8{ 20, 3, 3, 0, 1, 1 };
        c.w.write(&ccs) catch return error.write_failed;
        c.write_enc = true;
        const vd = finished12(H, &master, "client finished", self.transcript.items);
        var fin: [16]u8 = undefined;
        mem.copy(fin[0..4], &.{ 20, 0, 0, 12 });
        mem.copy(fin[4..16], &vd);
        self.send_handshake(&fin) catch |err| return err;
        // 对面的 ChangeCipherSpec（read_record 里开读的加密）、Finished
        const want = finished12(H, &master, "server finished", self.transcript.items);
        c.expect_ccs = true;
        const sf = self.next_message(20) catch |err| return err;
        if (!c.read_enc) return error.unexpected_message; // Finished 要在 ChangeCipherSpec 后面
        if (sf.len != 16 or !crypto.timing_safe_eql(sf[4..], &want)) return error.decrypt_error;
        if (self.msg_pos < self.msgs.items.len) return error.unexpected_message;
    }
};

fn is_ip4(s: []const u8, out: *[16]u8) bool {
    _ = out;
    var dots: u32 = 0;
    for (s) |c| {
        if (c == '.') dots += 1 else if (c < '0' or c > '9') return false;
    }
    return dots == 3;
}

// CertificateVerify：签的是 64 个空格 || "TLS 1.3, server CertificateVerify" || 0 || 到 Certificate 为止的哈希
fn verify_certificate_verify(msg: []const u8, hash: []const u8, algo: x509.KeyAlgo, key: []const u8) Error!void {
    var r = Reader{ .s = msg[4..] };
    const scheme = r.int(2) catch |err| return err;
    const sig = r.vec(2) catch |err| return err;
    const sa: x509.SigAlgo = switch (scheme) {
        0x0403 => .ecdsa_sha256,
        0x0503 => .ecdsa_sha384,
        0x0603 => .ecdsa_sha512,
        0x0804 => .rsa_pss_sha256,
        0x0805 => .rsa_pss_sha384,
        0x0806 => .rsa_pss_sha512,
        0x0807 => .ed25519,
        else => return error.illegal_parameter, // TLS 1.3 里 CertificateVerify 不能用 PKCS#1 v1.5
    };
    // ECDSA 的曲线要和签名算法配（P-256 配 SHA-256、P-384 配 SHA-384）
    if ((sa == .ecdsa_sha256 and algo != .ec_p256) or (sa == .ecdsa_sha384 and algo != .ec_p384) or sa == .ecdsa_sha512) return error.illegal_parameter;
    var content: [64 + 34 + 64]u8 = undefined;
    for (0..64) |i| content[i] = 0x20;
    const label = "TLS 1.3, server CertificateVerify";
    mem.copy(content[64 .. 64 + label.len], label);
    content[64 + label.len] = 0;
    const n = 64 + label.len + 1;
    mem.copy(content[n .. n + hash.len], hash);
    x509.verify_signature(sa, content[0 .. n + hash.len], sig, algo, key) catch return error.decrypt_error;
}

// ---------------------------------------------------------------- 服务器

// 服务器的私钥（ECDSA P-256 / P-384、Ed25519、RSA）；签名算法跟着它（RSA 用 rsa_pss_rsae_sha256，1.2 的客户端不认 PSS 时用 PKCS#1 v1.5）
pub const ServerKey = union(enum) {
    p256: crypto.P256.KeyPair,
    p384: crypto.P384.KeyPair,
    ed25519: crypto.Ed25519.KeyPair,
    rsa: crypto.RsaPrivateKey,

    // PEM：PKCS#8 的 "PRIVATE KEY"（EC、Ed25519、RSA）、SEC 1 的 "EC PRIVATE KEY"、PKCS#1 的 "RSA PRIVATE KEY"
    pub fn from_pem(pem: []const u8) Error!ServerKey {
        var der_buf: [4096]u8 = undefined;
        const begin = pem.index_of("-----BEGIN ") orelse return error.decode_error;
        const label_end = pem[begin + 11 ..].index_of("-----") orelse return error.decode_error;
        const label = pem[begin + 11 .. begin + 11 + label_end];
        const body_start = begin + 11 + label_end + 5;
        const end = pem[body_start..].index_of("-----END") orelse return error.decode_error;
        const n = base64.decode(&der_buf, pem[body_start .. body_start + end]) catch return error.decode_error;
        const der = der_buf[0..n];
        if (label == "EC PRIVATE KEY") return ec_private_key(der, null);
        if (label == "RSA PRIVATE KEY") return .{ .rsa = crypto.RsaPrivateKey.from_der(der) catch return error.decode_error };
        if (!(label == "PRIVATE KEY")) return error.decode_error;
        var d = x509.Der{ .s = der };
        var seq = x509.Der{ .s = d.expect(0x30) catch return error.decode_error };
        _ = seq.expect(0x02) catch return error.decode_error; // version
        var alg = x509.Der{ .s = seq.expect(0x30) catch return error.decode_error };
        const oid = alg.expect(0x06) catch return error.decode_error;
        const inner = seq.expect(0x04) catch return error.decode_error;
        if (oid == "\x2b\x65\x70") { // Ed25519：CurvePrivateKey ::= OCTET STRING（32 字节的种子）
            var id = x509.Der{ .s = inner };
            const seed_bytes = id.expect(0x04) catch return error.decode_error;
            if (seed_bytes.len != 32) return error.decode_error;
            var seed: [32]u8 = undefined;
            mem.copy(&seed, seed_bytes);
            return .{ .ed25519 = crypto.Ed25519.KeyPair.from_seed(seed) };
        }
        if (oid == "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01") return .{ .rsa = crypto.RsaPrivateKey.from_der(der) catch return error.decode_error };
        if (!(oid == "\x2a\x86\x48\xce\x3d\x02\x01")) return error.decode_error;
        const curve = alg.expect(0x06) catch return error.decode_error;
        return ec_private_key(inner, curve);
    }
};

// SEC 1 的 ECPrivateKey：SEQUENCE { 1, OCTET STRING d, [0] 曲线（PKCS#8 里在外面）, [1] 公钥 }
fn ec_private_key(der: []const u8, curve_outer: ?[]const u8) Error!ServerKey {
    var d = x509.Der{ .s = der };
    var seq = x509.Der{ .s = d.expect(0x30) catch return error.decode_error };
    _ = seq.expect(0x02) catch return error.decode_error;
    const secret = seq.expect(0x04) catch return error.decode_error;
    var curve = curve_outer;
    if (seq.optional(0xa0) catch return error.decode_error) |c| {
        var cd = x509.Der{ .s = c };
        curve = cd.expect(0x06) catch return error.decode_error;
    }
    const oid = curve orelse return error.decode_error;
    if (oid == "\x2a\x86\x48\xce\x3d\x03\x01\x07" and secret.len == 32) {
        var s32: [32]u8 = undefined;
        mem.copy(&s32, secret);
        return .{ .p256 = crypto.P256.KeyPair.from_secret(s32) catch return error.decode_error };
    }
    if (oid == "\x2b\x81\x04\x00\x22" and secret.len == 48) {
        var s48: [48]u8 = undefined;
        mem.copy(&s48, secret);
        return .{ .p384 = crypto.P384.KeyPair.from_secret(s48) catch return error.decode_error };
    }
    return error.decode_error;
}

pub const ServerOptions = struct {
    cert_chain: []const []const u8, // DER，叶子在前
    key: ServerKey,
    alpn: []const []const u8 = &.{}, // 支持的应用层协议，按偏好排
    diagnostics: ?*Diagnostics = null,
    tls12: bool = true, // 客户端只说 TLS 1.2 时也接（ECDHE + AEAD 的套件，按私钥的种类挑 ECDSA / RSA 的）
    tls13: bool = true, // 关了就只说 1.2（自己定的：测试 1.2 用；这时随机数里不放降级的标记）
};

fn accept_conn(a: mem.Allocator, r: io.Reader, w: io.Writer, opts: ServerOptions) Error!Conn {
    const rec = mem.alloc(a, u8, 5 + max_cipher) catch return error.out_of_memory;
    const plain = mem.alloc(a, u8, max_cipher) catch { mem.free(a, rec); return error.out_of_memory; };
    var self = Conn{ .a, .r, .w, .rec, .plain, .is_server = true };
    var hs = ServerHandshake{ .c = &self, .opts };
    const outcome: Error!Conn = finish: {
        hs.run() catch |e| {
            if (e != error.alert and e != error.read_failed and e != error.write_failed and e != error.truncated) self.send_alert(alert_for(e));
            if (opts.diagnostics) |dg| dg.* = .{ .alert = self.alert };
            break :finish e;
        };
        self.alpn_len = hs.alpn_len;
        break :finish self;
    };
    hs.deinit();
    if (outcome) |_| {} else |_| { mem.free(a, plain); mem.free(a, rec); }
    return outcome;
}

const ServerHandshake = struct {
    c: *Conn,
    opts: ServerOptions,
    base: Handshake = undefined, // 复用客户端那边的：transcript、读握手消息
    alpn_len: usize = 0,

    fn deinit(self: *ServerHandshake) void {
        self.base.deinit();
    }

    const Hello = struct {
        session_id: []const u8,
        random: [32]u8 = undefined,
        suite: ?Suite = null, // 1.3 的
        suite12: ?Suite = null, // 1.2 的（按我们私钥的种类：ECDHE_ECDSA 或者 ECDHE_RSA）
        x25519: ?[]const u8 = null,
        p256: ?[]const u8 = null,
        p384: ?[]const u8 = null,
        groups: u32 = 0, // 客户端说支持的组：第 0 位 x25519、第 1 位 P-256、第 2 位 P-384
        sigs: u32 = 0, // 客户端接受的签名算法里我们用得上的（sig_bit）
        v13: bool = false,
        v12: bool = false,
        ems: bool = false, // 扩展主密钥
        reneg: bool = false, // 安全的重协商（扩展或者 SCSV）
        use12: bool = false, // 谈成 1.2
    };

    // 签名算法在 Hello.sigs 里的位
    fn sig_bit(scheme_id: u32) u32 {
        return switch (scheme_id) {
            0x0403 => 1,
            0x0503 => 2,
            0x0807 => 4,
            0x0804 => 8,
            0x0401 => 16,
            else => 0,
        };
    }

    // 1.3 的签名算法跟着私钥
    fn scheme(self: *const ServerHandshake) u32 {
        return switch (self.opts.key) {
            .p256 => 0x0403,
            .p384 => 0x0503,
            .ed25519 => 0x0807,
            .rsa => 0x0804,
        };
    }

    // 1.2 的：RSA 的客户端不认 PSS 时退到 PKCS#1 v1.5；客户端一个都不认是 0
    fn scheme12(self: *const ServerHandshake, sigs: u32) u32 {
        const want = self.scheme();
        if (sigs & sig_bit(want) != 0) return want;
        if (want == 0x0804 and sigs & sig_bit(0x0401) != 0) return 0x0401;
        return 0;
    }

    // 用私钥签：ECDSA 的按算法哈希、DER 编码，Ed25519 签原文，RSA 的 PSS 或者 PKCS#1 v1.5（SHA-256）
    fn sign(self: *ServerHandshake, scheme_id: u32, signed: []const u8, buf: *[512]u8) Error![]const u8 {
        switch (self.opts.key) {
            .p256 => |*kp| {
                const d = crypto.Sha256.hash(signed);
                const s = kp.sign(&d);
                return s.to_der(buf[0..128]);
            },
            .p384 => |*kp| {
                const d = crypto.Sha384.hash(signed);
                const s = kp.sign(&d);
                return s.to_der(buf[0..128]);
            },
            .ed25519 => |*kp| {
                const s = kp.sign(signed);
                mem.copy(buf[0..64], &s);
                return buf[0..64];
            },
            .rsa => |*sk| {
                const d = crypto.Sha256.hash(signed);
                if (scheme_id == 0x0401) return crypto.sign_pkcs1v15(crypto.Sha256, buf, &d, sk) catch return error.handshake_failure;
                return crypto.sign_pss(crypto.Sha256, buf, &d, sk) catch return error.handshake_failure;
            },
        }
    }

    fn parse_hello(self: *ServerHandshake, msg: []const u8) Error!Hello {
        var r = Reader{ .s = msg[4..] };
        const legacy = r.int(2) catch |err| return err;
        const random = r.bytes(32) catch |err| return err;
        var h = Hello{ .session_id = r.vec(1) catch |err| return err };
        mem.copy(&h.random, random);
        var suites = Reader{ .s = r.vec(2) catch |err| return err };
        // 服务器的偏好：AES-128-GCM、ChaCha20、AES-256-GCM（都有硬件；短的先）；1.2 的按私钥的种类认 ECDSA 或者 RSA 的那三个
        const rsa_key = switch (self.opts.key) {
            .rsa => true,
            else => false,
        };
        var have = [3]bool{ false, false, false };
        var have12 = [3]bool{ false, false, false };
        while (suites.s.len > 0) {
            const id = suites.int(2) catch |err| return err;
            if (id == 0x1301) have[0] = true;
            if (id == 0x1303) have[1] = true;
            if (id == 0x1302) have[2] = true;
            if (id == (if (rsa_key) 0xc02f else 0xc02b)) have12[0] = true;
            if (id == (if (rsa_key) 0xcca8 else 0xcca9)) have12[1] = true;
            if (id == (if (rsa_key) 0xc030 else 0xc02c)) have12[2] = true;
            if (id == 0x00ff) h.reneg = true; // TLS_EMPTY_RENEGOTIATION_INFO_SCSV
        }
        h.suite = if (have[0]) .aes128_gcm_sha256 else if (have[1]) .chacha20_poly1305_sha256 else if (have[2]) .aes256_gcm_sha384 else null;
        h.suite12 = if (have12[0]) .aes128_gcm_sha256 else if (have12[1]) .chacha20_poly1305_sha256 else if (have12[2]) .aes256_gcm_sha384 else null;
        h.v12 = legacy >= 0x0303; // 没有 supported_versions 时按 legacy_version
        const comp = r.vec(1) catch |err| return err;
        if (comp.index_of_byte(0) == null) return error.illegal_parameter;
        var exts = Reader{ .s = if (r.s.len == 0) "" else r.vec(2) catch |err| return err };
        while (exts.s.len > 0) {
            const typ = exts.int(2) catch |err| return err;
            const raw = exts.vec(2) catch |err| return err;
            var body = Reader{ .s = raw };
            switch (typ) {
                43 => {
                    h.v12 = false;
                    var vs = Reader{ .s = body.vec(1) catch |err| return err };
                    while (vs.s.len > 0) {
                        const v = vs.int(2) catch |err| return err;
                        if (v == 0x0304) h.v13 = true;
                        if (v == 0x0303) h.v12 = true;
                    }
                },
                23 => h.ems = true,
                0xff01 => {
                    if (!(raw.len == 1 and raw[0] == 0)) return error.handshake_failure; // 第一次握手：空的
                    h.reneg = true;
                },
                10 => {
                    var gs = Reader{ .s = body.vec(2) catch |err| return err };
                    while (gs.s.len > 0) {
                        const g = gs.int(2) catch |err| return err;
                        if (g == group_x25519) h.groups |= 1;
                        if (g == group_p256) h.groups |= 2;
                        if (g == group_p384) h.groups |= 4;
                    }
                },
                51 => {
                    var ks = Reader{ .s = body.vec(2) catch |err| return err };
                    while (ks.s.len > 0) {
                        const g = ks.int(2) catch |err| return err;
                        const key = ks.vec(2) catch |err| return err;
                        if (g == group_x25519 and key.len == 32) h.x25519 = key;
                        if (g == group_p256 and key.len == 65) h.p256 = key;
                        if (g == group_p384 and key.len == 97) h.p384 = key;
                    }
                },
                13 => {
                    var ss = Reader{ .s = body.vec(2) catch |err| return err };
                    while (ss.s.len > 0) h.sigs |= sig_bit(ss.int(2) catch |err| return err);
                },
                16 => {
                    var list = Reader{ .s = body.vec(2) catch |err| return err };
                    var offered: List([]const u8) = .{};
                    while (list.s.len > 0) (offered.push(self.c.a, list.vec(1) catch |err| { offered.deinit(self.c.a); return err; }) catch |err| { offered.deinit(self.c.a); return err; });
                    // 按服务器的偏好挑第一个客户端也给了的
                    outer: for (self.opts.alpn) |mine| {
                        for (offered.items) |theirs| {
                            if (mine == theirs) {
                                mem.copy(self.c.alpn_buf[0..mine.len], mine);
                                self.alpn_len = mine.len;
                                break :outer;
                            }
                        }
                    }
                    offered.deinit(self.c.a);
                },
                else => {},
            }
        }
        // 先 1.3；不行（客户端不说、我们关了、没有共同的套件）再 1.2
        if (self.opts.tls13 and h.v13 and h.suite != null and h.sigs & sig_bit(self.scheme()) != 0) return h;
        // 1.2 里客户端的 supported_groups 也管证书的曲线（RFC 8422 第 5.1、5.3 节）：ECDSA 证书的曲线它得认
        const cert_curve_ok = switch (self.opts.key) {
            .p256 => h.groups & 2 != 0,
            .p384 => h.groups & 4 != 0,
            else => true,
        };
        if (self.opts.tls12 and h.v12 and h.suite12 != null and h.groups != 0 and cert_curve_ok and self.scheme12(h.sigs) != 0) {
            h.use12 = true;
            return h;
        }
        if (!(self.opts.tls13 and h.v13) and !(self.opts.tls12 and h.v12)) return error.protocol_version;
        return error.handshake_failure;
    }

    fn run(self: *ServerHandshake) Error!void {
        self.base = Handshake{ .c = self.c, .opts = .{ .host = "", .roots = undefined } };
        var ch = self.base.next_message(1) catch |err| return err;
        var hello = self.parse_hello(ch) catch |err| return err;
        if (hello.use12) {
            self.c.v12 = true;
            if (hello.suite12.? == .aes256_gcm_sha384) return self.run12(crypto.Sha384, hello);
            return self.run12(crypto.Sha256, hello);
        }
        var sid: [32]u8 = undefined;
        if (hello.session_id.len > 32) return error.illegal_parameter;
        mem.copy(sid[0..hello.session_id.len], hello.session_id);
        const sid_len = hello.session_id.len;
        const suite = hello.suite.?;
        // 客户端给的密钥里没有我们认的组：HelloRetryRequest 要一个（它说支持的里面挑）
        if (hello.x25519 == null and hello.p256 == null and hello.p384 == null) {
            const g: u32 = if (hello.groups & 1 != 0) group_x25519 else if (hello.groups & 2 != 0) group_p256 else if (hello.groups & 4 != 0) group_p384 else return error.handshake_failure;
            self.base.replace_first_hello(suite) catch |err| return err;
            var hrr: List(u8) = .{};
            self.server_hello(&hrr, &hrr_random, sid[0..sid_len], suite, g, "") catch |err| { hrr.deinit(self.c.a); return err; };
            self.base.send_handshake(hrr.items) catch |err| { hrr.deinit(self.c.a); return err; };
            ch = self.base.next_message(1) catch |err| { hrr.deinit(self.c.a); return err; };
            hello = self.parse_hello(ch) catch |err| { hrr.deinit(self.c.a); return err; };
            if (hello.use12 or hello.suite.? != suite) { hrr.deinit(self.c.a); return error.illegal_parameter; };
            if ((g == group_x25519 and hello.x25519 == null) or (g == group_p256 and hello.p256 == null) or (g == group_p384 and hello.p384 == null)) { hrr.deinit(self.c.a); return error.illegal_parameter; };
            hrr.deinit(self.c.a);
        }
        // 挑一个组、算共享的秘密、准备好我们的公钥
        var shared: [48]u8 = undefined;
        var shared_len: usize = 0;
        var mine: [97]u8 = undefined;
        var mine_len: usize = 0;
        var group: u32 = 0;
        if (hello.x25519) |peer_bytes| {
            group = group_x25519;
            var secret: [32]u8 = undefined;
            crypto.random_bytes(&secret);
            var peer: [32]u8 = undefined;
            mem.copy(&peer, peer_bytes);
            const s = crypto.X25519.shared(secret, peer) catch return error.illegal_parameter;
            mem.copy(shared[0..32], &s);
            shared_len = 32;
            const pk = crypto.X25519.public_key(secret);
            mem.copy(mine[0..32], &pk);
            mine_len = 32;
        } else if (hello.p256) |peer_bytes| {
            group = group_p256;
            const kp = crypto.P256.KeyPair.generate();
            const peer = crypto.P256.PublicKey.from_sec1(peer_bytes) catch return error.illegal_parameter;
            const s = crypto.P256.ecdh(kp.secret, peer) catch return error.illegal_parameter;
            mem.copy(shared[0..32], &s);
            shared_len = 32;
            var pk: [65]u8 = undefined;
            kp.public_key.to_sec1(&pk);
            mem.copy(mine[0..65], &pk);
            mine_len = 65;
        } else {
            group = group_p384;
            const kp = crypto.P384.KeyPair.generate();
            const peer = crypto.P384.PublicKey.from_sec1(hello.p384.?) catch return error.illegal_parameter;
            const s = crypto.P384.ecdh(kp.secret, peer) catch return error.illegal_parameter;
            mem.copy(shared[0..48], &s);
            shared_len = 48;
            var pk: [97]u8 = undefined;
            kp.public_key.to_sec1(&pk);
            mem.copy(mine[0..97], &pk);
            mine_len = 97;
        }
        var random: [32]u8 = undefined;
        crypto.random_bytes(&random);
        var sh: List(u8) = .{};
        self.server_hello(&sh, &random, sid[0..sid_len], suite, group, mine[0..mine_len]) catch |err| { sh.deinit(self.c.a); return err; };
        self.base.send_handshake(sh.items) catch |err| { sh.deinit(self.c.a); return err; };
        if (sid_len > 0) { // 客户端在兼容中间设备的模式（给了 session id）：我们也发一个 ChangeCipherSpec
            const ccs = [_]u8{ 20, 3, 3, 0, 1, 1 };
            self.c.w.write(&ccs) catch { sh.deinit(self.c.a); return error.write_failed; };
        }
        if (suite == .aes256_gcm_sha384) {
            self.c.hs_hash = .sha384;
            const exit_value: Error!void = self.rest(crypto.Sha384, suite, shared[0..shared_len]);
            sh.deinit(self.c.a);
            return exit_value;
        }
        const exit_value: Error!void = self.rest(crypto.Sha256, suite, shared[0..shared_len]);
        sh.deinit(self.c.a);
        return exit_value;
    }

    fn server_hello(self: *ServerHandshake, out: *List(u8), random: *const [32]u8, sid: []const u8, suite: Suite, group: u32, share: []const u8) Error!void {
        const a = self.c.a;
        var b: List(u8) = .{};
        put_int(&b, a, 0x0303, 2) catch |err| { b.deinit(a); return err; };
        b.append_slice(a, random) catch |err| { b.deinit(a); return err; };
        b.push(a, #trunc(u8, sid.len)) catch |err| { b.deinit(a); return err; };
        b.append_slice(a, sid) catch |err| { b.deinit(a); return err; };
        put_int(&b, a, switch (suite) {
            .aes128_gcm_sha256 => 0x1301,
            .aes256_gcm_sha384 => 0x1302,
            .chacha20_poly1305_sha256 => 0x1303,
        }, 2) catch |err| { b.deinit(a); return err; };
        b.push(a, 0) catch |err| { b.deinit(a); return err; };
        var ext: List(u8) = .{};
        const failed_with: ?Error = finish: {
            ext.append_slice(a, &.{ 0, 43, 0, 2, 3, 4 }) catch |err| break :finish err;
            put_int(&ext, a, 51, 2) catch |err| break :finish err;
            if (share.len == 0) { // HelloRetryRequest：只说要哪个组
                put_int(&ext, a, 2, 2) catch |err| break :finish err;
                put_int(&ext, a, group, 2) catch |err| break :finish err;
            } else {
                put_int(&ext, a, share.len + 4, 2) catch |err| break :finish err;
                put_int(&ext, a, group, 2) catch |err| break :finish err;
                put_int(&ext, a, share.len, 2) catch |err| break :finish err;
                ext.append_slice(a, share) catch |err| break :finish err;
            }
            put_int(&b, a, ext.items.len, 2) catch |err| break :finish err;
            b.append_slice(a, ext.items) catch |err| break :finish err;
            out.push(a, 2) catch |err| break :finish err;
            put_int(out, a, b.items.len, 3) catch |err| break :finish err;
            out.append_slice(a, b.items) catch |err| break :finish err;
            break :finish null;
        };
        ext.deinit(a);
        b.deinit(a);
        if (failed_with) |failure_value| return failure_value;
    }

    fn rest(self: *ServerHandshake, H: type, suite: Suite, shared: []const u8) Error!void {
        const c = self.c;
        const zeros = #zero([H.digest_len]u8);
        const early = crypto.Hkdf(H).extract(&zeros, &zeros);
        const empty_hash = H.hash("");
        var derived: [H.digest_len]u8 = undefined;
        expand_label(H, &derived, &early, "derived", &empty_hash);
        const hs_secret = crypto.Hkdf(H).extract(&derived, shared);
        const h_sh = self.base.transcript_hash(H);
        var c_hs: [H.digest_len]u8 = undefined;
        var s_hs: [H.digest_len]u8 = undefined;
        expand_label(H, &c_hs, &hs_secret, "c hs traffic", &h_sh);
        expand_label(H, &s_hs, &hs_secret, "s hs traffic", &h_sh);
        c.read_p = derive_protection(H, suite, &c_hs);
        c.write_p = derive_protection(H, suite, &s_hs);
        c.read_enc = true;
        c.write_enc = true;
        const a = c.a;
        // EncryptedExtensions（ALPN）
        var ee: List(u8) = .{};
        var exts: List(u8) = .{};
        if (self.alpn_len > 0) {
            put_int(&exts, a, 16, 2) catch |err| { exts.deinit(a); ee.deinit(a); return err; };
            put_int(&exts, a, self.alpn_len + 3, 2) catch |err| { exts.deinit(a); ee.deinit(a); return err; };
            put_int(&exts, a, self.alpn_len + 1, 2) catch |err| { exts.deinit(a); ee.deinit(a); return err; };
            exts.push(a, #trunc(u8, self.alpn_len)) catch |err| { exts.deinit(a); ee.deinit(a); return err; };
            exts.append_slice(a, c.alpn_buf[0..self.alpn_len]) catch |err| { exts.deinit(a); ee.deinit(a); return err; };
        }
        ee.push(a, 8) catch |err| { exts.deinit(a); ee.deinit(a); return err; };
        put_int(&ee, a, exts.items.len + 2, 3) catch |err| { exts.deinit(a); ee.deinit(a); return err; };
        put_int(&ee, a, exts.items.len, 2) catch |err| { exts.deinit(a); ee.deinit(a); return err; };
        ee.append_slice(a, exts.items) catch |err| { exts.deinit(a); ee.deinit(a); return err; };
        self.base.send_handshake(ee.items) catch |err| { exts.deinit(a); ee.deinit(a); return err; };
        // Certificate
        var cert: List(u8) = .{};
        var list: List(u8) = .{};
        for (self.opts.cert_chain) |der| {
            put_int(&list, a, der.len, 3) catch |err| { list.deinit(a); cert.deinit(a); exts.deinit(a); ee.deinit(a); return err; };
            list.append_slice(a, der) catch |err| { list.deinit(a); cert.deinit(a); exts.deinit(a); ee.deinit(a); return err; };
            put_int(&list, a, 0, 2) catch |err| { list.deinit(a); cert.deinit(a); exts.deinit(a); ee.deinit(a); return err; };
        }
        cert.push(a, 11) catch |err| { list.deinit(a); cert.deinit(a); exts.deinit(a); ee.deinit(a); return err; };
        put_int(&cert, a, list.items.len + 4, 3) catch |err| { list.deinit(a); cert.deinit(a); exts.deinit(a); ee.deinit(a); return err; };
        cert.push(a, 0) catch |err| { list.deinit(a); cert.deinit(a); exts.deinit(a); ee.deinit(a); return err; };
        put_int(&cert, a, list.items.len, 3) catch |err| { list.deinit(a); cert.deinit(a); exts.deinit(a); ee.deinit(a); return err; };
        cert.append_slice(a, list.items) catch |err| { list.deinit(a); cert.deinit(a); exts.deinit(a); ee.deinit(a); return err; };
        self.base.send_handshake(cert.items) catch |err| { list.deinit(a); cert.deinit(a); exts.deinit(a); ee.deinit(a); return err; };
        // CertificateVerify：签 64 个空格 || "TLS 1.3, server CertificateVerify" || 0 || 到 Certificate 为止的哈希
        const h_cert = self.base.transcript_hash(H);
        var content: [64 + 34 + 64]u8 = undefined;
        for (0..64) |i| content[i] = 0x20;
        const label = "TLS 1.3, server CertificateVerify";
        mem.copy(content[64 .. 64 + label.len], label);
        content[64 + label.len] = 0;
        const n = 64 + label.len + 1;
        mem.copy(content[n .. n + h_cert.len], &h_cert);
        const signed = content[0 .. n + h_cert.len];
        var sig_buf: [512]u8 = undefined;
        const sig = self.sign(self.scheme(), signed, &sig_buf) catch |err| { list.deinit(a); cert.deinit(a); exts.deinit(a); ee.deinit(a); return err; };
        var cv: List(u8) = .{};
        const failed_with: ?Error = finish: {
            cv.push(a, 15) catch |err| break :finish err;
            put_int(&cv, a, sig.len + 4, 3) catch |err| break :finish err;
            put_int(&cv, a, self.scheme(), 2) catch |err| break :finish err;
            put_int(&cv, a, sig.len, 2) catch |err| break :finish err;
            cv.append_slice(a, sig) catch |err| break :finish err;
            self.base.send_handshake(cv.items) catch |err| break :finish err;
            // 服务器的 Finished
            const h_cv = self.base.transcript_hash(H);
            var s_fin_key: [H.digest_len]u8 = undefined;
            expand_label(H, &s_fin_key, &s_hs, "finished", "");
            var verify: [H.digest_len]u8 = undefined;
            crypto.Hmac(H).create(&verify, &h_cv, &s_fin_key);
            var fin: [4 + 48]u8 = undefined;
            fin[0] = 20;
            fin[1] = 0;
            fin[2] = 0;
            fin[3] = #trunc(u8, H.digest_len);
            mem.copy(fin[4 .. 4 + H.digest_len], &verify);
            self.base.send_handshake(fin[0 .. 4 + H.digest_len]) catch |err| break :finish err;
            // 应用数据的密钥（到服务器的 Finished 为止的哈希）：写的马上换，读的等客户端的 Finished
            const h_sf = self.base.transcript_hash(H);
            expand_label(H, &derived, &hs_secret, "derived", &empty_hash);
            const master = crypto.Hkdf(H).extract(&derived, &zeros);
            var c_ap: [H.digest_len]u8 = undefined;
            var s_ap: [H.digest_len]u8 = undefined;
            expand_label(H, &c_ap, &master, "c ap traffic", &h_sf);
            expand_label(H, &s_ap, &master, "s ap traffic", &h_sf);
            c.write_p = derive_protection(H, suite, &s_ap);
            // 客户端的 Finished
            var c_fin_key: [H.digest_len]u8 = undefined;
            expand_label(H, &c_fin_key, &c_hs, "finished", "");
            var want: [H.digest_len]u8 = undefined;
            crypto.Hmac(H).create(&want, &h_sf, &c_fin_key);
            const cfin = self.base.next_message(20) catch |err| break :finish err;
            if (cfin.len != 4 + H.digest_len or !crypto.timing_safe_eql(cfin[4..], &want)) break :finish error.decrypt_error;
            c.read_p = derive_protection(H, suite, &c_ap);
            break :finish null;
        };
        cv.deinit(a);
        list.deinit(a);
        cert.deinit(a);
        exts.deinit(a);
        ee.deinit(a);
        if (failed_with) |failure_value| return failure_value;
    }

    // TLS 1.2（RFC 5246 第 7.3 节）：ServerHello、Certificate、ServerKeyExchange、ServerHelloDone；
    // 等 ClientKeyExchange、ChangeCipherSpec、Finished；回 ChangeCipherSpec、Finished。不给会话 ID（不做恢复）、不要客户端证书
    fn run12(self: *ServerHandshake, H: type, hello: Hello) Error!void {
        const c = self.c;
        const a = c.a;
        const suite = hello.suite12.?;
        const rsa_key = switch (self.opts.key) {
            .rsa => true,
            else => false,
        };
        var random: [32]u8 = undefined;
        crypto.random_bytes(&random);
        // 我们说 1.3、谈成的却是 1.2：随机数的最后 8 个字节放降级的标记（RFC 8446 第 4.1.3 节），说 1.3 的客户端就知道被人降级了
        if (self.opts.tls13) mem.copy(random[24..32], "DOWNGRD\x01");
        // ServerHello
        var b: List(u8) = .{};
        put_int(&b, a, 0x0303, 2) catch |err| { b.deinit(a); return err; };
        b.append_slice(a, &random) catch |err| { b.deinit(a); return err; };
        b.push(a, 0) catch |err| { b.deinit(a); return err; }; // 空的会话 ID：不缓存会话
        const suite_id: usize = switch (suite) {
            .aes128_gcm_sha256 => if (rsa_key) 0xc02f else 0xc02b,
            .aes256_gcm_sha384 => if (rsa_key) 0xc030 else 0xc02c,
            .chacha20_poly1305_sha256 => if (rsa_key) 0xcca8 else 0xcca9,
        };
        put_int(&b, a, suite_id, 2) catch |err| { b.deinit(a); return err; };
        b.push(a, 0) catch |err| { b.deinit(a); return err; };
        var ext: List(u8) = .{};
        ext.append_slice(a, &.{ 0, 11, 0, 2, 1, 0 }) catch |err| { ext.deinit(a); b.deinit(a); return err; }; // 点的格式：不压缩的
        if (hello.ems) (ext.append_slice(a, &.{ 0, 23, 0, 0 }) catch |err| { ext.deinit(a); b.deinit(a); return err; });
        if (hello.reneg) (ext.append_slice(a, &.{ 0xff, 0x01, 0, 1, 0 }) catch |err| { ext.deinit(a); b.deinit(a); return err; });
        if (self.alpn_len > 0) {
            put_int(&ext, a, 16, 2) catch |err| { ext.deinit(a); b.deinit(a); return err; };
            put_int(&ext, a, self.alpn_len + 3, 2) catch |err| { ext.deinit(a); b.deinit(a); return err; };
            put_int(&ext, a, self.alpn_len + 1, 2) catch |err| { ext.deinit(a); b.deinit(a); return err; };
            ext.push(a, #trunc(u8, self.alpn_len)) catch |err| { ext.deinit(a); b.deinit(a); return err; };
            ext.append_slice(a, c.alpn_buf[0..self.alpn_len]) catch |err| { ext.deinit(a); b.deinit(a); return err; };
        }
        put_int(&b, a, ext.items.len, 2) catch |err| { ext.deinit(a); b.deinit(a); return err; };
        b.append_slice(a, ext.items) catch |err| { ext.deinit(a); b.deinit(a); return err; };
        var sh: List(u8) = .{};
        sh.push(a, 2) catch |err| { sh.deinit(a); ext.deinit(a); b.deinit(a); return err; };
        put_int(&sh, a, b.items.len, 3) catch |err| { sh.deinit(a); ext.deinit(a); b.deinit(a); return err; };
        sh.append_slice(a, b.items) catch |err| { sh.deinit(a); ext.deinit(a); b.deinit(a); return err; };
        self.base.send_handshake(sh.items) catch |err| { sh.deinit(a); ext.deinit(a); b.deinit(a); return err; };
        // Certificate（1.2 的：只有证书）
        var list: List(u8) = .{};
        for (self.opts.cert_chain) |der| {
            put_int(&list, a, der.len, 3) catch |err| { list.deinit(a); sh.deinit(a); ext.deinit(a); b.deinit(a); return err; };
            list.append_slice(a, der) catch |err| { list.deinit(a); sh.deinit(a); ext.deinit(a); b.deinit(a); return err; };
        }
        var cert: List(u8) = .{};
        cert.push(a, 11) catch |err| { cert.deinit(a); list.deinit(a); sh.deinit(a); ext.deinit(a); b.deinit(a); return err; };
        put_int(&cert, a, list.items.len + 3, 3) catch |err| { cert.deinit(a); list.deinit(a); sh.deinit(a); ext.deinit(a); b.deinit(a); return err; };
        put_int(&cert, a, list.items.len, 3) catch |err| { cert.deinit(a); list.deinit(a); sh.deinit(a); ext.deinit(a); b.deinit(a); return err; };
        cert.append_slice(a, list.items) catch |err| { cert.deinit(a); list.deinit(a); sh.deinit(a); ext.deinit(a); b.deinit(a); return err; };
        self.base.send_handshake(cert.items) catch |err| { cert.deinit(a); list.deinit(a); sh.deinit(a); ext.deinit(a); b.deinit(a); return err; };
        // ServerKeyExchange：挑一个组（x25519、P-256、P-384）、我们的公钥、签名
        const group: u32 = if (hello.groups & 1 != 0) group_x25519 else if (hello.groups & 2 != 0) group_p256 else group_p384;
        var x_secret: [32]u8 = undefined;
        var p256: crypto.P256.KeyPair = undefined;
        var p384: crypto.P384.KeyPair = undefined;
        var params: [4 + 97]u8 = undefined;
        params[0] = 3; // named_curve
        params[1] = #trunc(u8, group >> 8);
        params[2] = #trunc(u8, group);
        var plen: usize = 0;
        if (group == group_x25519) {
            crypto.random_bytes(&x_secret);
            const pk = crypto.X25519.public_key(x_secret);
            mem.copy(params[4..36], &pk);
            plen = 32;
        } else if (group == group_p256) {
            p256 = crypto.P256.KeyPair.generate();
            var pk: [65]u8 = undefined;
            p256.public_key.to_sec1(&pk);
            mem.copy(params[4..69], &pk);
            plen = 65;
        } else {
            p384 = crypto.P384.KeyPair.generate();
            var pk: [97]u8 = undefined;
            p384.public_key.to_sec1(&pk);
            mem.copy(params[4..101], &pk);
            plen = 97;
        }
        params[3] = #trunc(u8, plen);
        const scheme_id = self.scheme12(hello.sigs);
        var content: [64 + 4 + 255]u8 = undefined;
        const signed = ske_content(&content, &hello.random, &random, params[0 .. 4 + plen]);
        var sig_buf: [512]u8 = undefined;
        const sig = self.sign(scheme_id, signed, &sig_buf) catch |err| { cert.deinit(a); list.deinit(a); sh.deinit(a); ext.deinit(a); b.deinit(a); return err; };
        var ske: List(u8) = .{};
        const failed_with: ?Error = finish: {
            ske.push(a, 12) catch |err| break :finish err;
            put_int(&ske, a, 4 + plen + 4 + sig.len, 3) catch |err| break :finish err;
            ske.append_slice(a, params[0 .. 4 + plen]) catch |err| break :finish err;
            put_int(&ske, a, scheme_id, 2) catch |err| break :finish err;
            put_int(&ske, a, sig.len, 2) catch |err| break :finish err;
            ske.append_slice(a, sig) catch |err| break :finish err;
            self.base.send_handshake(ske.items) catch |err| break :finish err;
            self.base.send_handshake(&.{ 14, 0, 0, 0 }) catch |err| break :finish err; // ServerHelloDone
            // ClientKeyExchange：客户端的公钥，算预主密钥
            const cke = self.base.next_message(16) catch |err| break :finish err;
            var cr = Reader{ .s = cke[4..] };
            const point = cr.vec(1) catch |err| break :finish err;
            if (cr.s.len != 0) break :finish error.decode_error;
            var pms: [48]u8 = undefined;
            var pms_len: usize = 0;
            if (group == group_x25519) {
                if (point.len != 32) break :finish error.illegal_parameter;
                var peer: [32]u8 = undefined;
                mem.copy(&peer, point);
                const sh_secret = crypto.X25519.shared(x_secret, peer) catch break :finish error.illegal_parameter;
                mem.copy(pms[0..32], &sh_secret);
                pms_len = 32;
            } else if (group == group_p256) {
                const pk = crypto.P256.PublicKey.from_sec1(point) catch break :finish error.illegal_parameter;
                const sh_secret = crypto.P256.ecdh(p256.secret, pk) catch break :finish error.illegal_parameter;
                mem.copy(pms[0..32], &sh_secret);
                pms_len = 32;
            } else {
                const pk = crypto.P384.PublicKey.from_sec1(point) catch break :finish error.illegal_parameter;
                const sh_secret = crypto.P384.ecdh(p384.secret, pk) catch break :finish error.illegal_parameter;
                mem.copy(pms[0..48], &sh_secret);
                pms_len = 48;
            }
            var master: [48]u8 = undefined;
            master12(H, &master, pms[0..pms_len], hello.ems, self.base.transcript.items, &hello.random, &random);
            protections12(H, suite, &master, &hello.random, &random, &c.read_p, &c.write_p);
            // 客户端的 ChangeCipherSpec（read_record 里开读的加密）、Finished
            const want = finished12(H, &master, "client finished", self.base.transcript.items);
            c.expect_ccs = true;
            const cf = self.base.next_message(20) catch |err| break :finish err;
            if (!c.read_enc) break :finish error.unexpected_message;
            if (cf.len != 16 or !crypto.timing_safe_eql(cf[4..], &want)) break :finish error.decrypt_error;
            if (self.base.msg_pos < self.base.msgs.items.len) break :finish error.unexpected_message;
            // 我们的 ChangeCipherSpec、Finished
            const ccs = [_]u8{ 20, 3, 3, 0, 1, 1 };
            c.w.write(&ccs) catch break :finish error.write_failed;
            c.write_enc = true;
            const vd = finished12(H, &master, "server finished", self.base.transcript.items);
            var fin: [16]u8 = undefined;
            mem.copy(fin[0..4], &.{ 20, 0, 0, 12 });
            mem.copy(fin[4..16], &vd);
            self.base.send_handshake(&fin) catch |err| break :finish err;
            break :finish null;
        };
        ske.deinit(a);
        cert.deinit(a);
        list.deinit(a);
        sh.deinit(a);
        ext.deinit(a);
        b.deinit(a);
        if (failed_with) |failure_value| return failure_value;
    }
};

// ---------------------------------------------------------------- 测试

test "TLS 1.3 的 HKDF-Expand-Label 和 cryptography 算的一样；记录保护加密了解得开、序号对不上解不开" {
    var secret: [32]u8 = undefined;
    var ctx: [32]u8 = undefined;
    for (0..32) |i| {
        secret[i] = i as u8;
        ctx[i] = (100 + i) as u8;
    }
    var out: [32]u8 = undefined;
    expand_label(crypto.Sha256, &out, &secret, "c hs traffic", &ctx);
    const want = [_]u8{ 0x01, 0x46, 0xee, 0x68, 0x3f, 0xcc, 0xde, 0xd1, 0xbc, 0xf8, 0xf3, 0x5a, 0x3f, 0x8a, 0x55, 0x35, 0xc5, 0xa0, 0xc1, 0x10, 0xac, 0x25, 0x96, 0xc1, 0xa3, 0x8e, 0x8c, 0xb6, 0x62, 0xc7, 0x8b, 0xec };
    #expect(out[0..] == want[0..]) catch |err| return err;
    for ([_]Suite{ .aes128_gcm_sha256, .aes256_gcm_sha384, .chacha20_poly1305_sha256 }) |suite| {
        var w = derive_protection(crypto.Sha256, suite, &secret);
        var r = derive_protection(crypto.Sha256, suite, &secret);
        var ct: [5]u8 = undefined;
        var tag: [16]u8 = undefined;
        w.seal(&ct, &tag, "hello", "hdr");
        var pt: [5]u8 = undefined;
        r.open(&pt, &ct, tag, "hdr") catch |err| return err;
        #expect(pt[0..] == "hello") catch |err| return err;
        w.seal(&ct, &tag, "again", "hdr");
        r.seq += 1; // 序号对不上：nonce 不一样
        #expect(if (r.open(&pt, &ct, tag, "hdr")) |_| false else |_| true) catch |err| return err;
    }
}

test "TLS 1.2 的 PRF 和 Python 的 hmac 算的一样（SHA-256、SHA-384，输出比一个哈希长）" {
    var secret: [16]u8 = undefined;
    var seed: [32]u8 = undefined;
    for (0..16) |i| secret[i] = i as u8;
    for (0..32) |i| seed[i] = (100 + i) as u8;
    var out: [100]u8 = undefined;
    prf(crypto.Sha256, &out, &secret, "test label", &seed);
    const want256 = [_]u8{ 0xe7, 0x04, 0x2c, 0x81, 0x0b, 0x49, 0xf2, 0x07, 0x3d, 0xaf, 0xe4, 0xc8, 0xf1, 0x8c, 0x63, 0x0d, 0x5e, 0xe8, 0x49, 0x3d, 0xb1, 0xc8, 0x90, 0xdb, 0xf3, 0x30, 0xec, 0x1c, 0x92, 0x5f, 0xf2, 0x77, 0x4a, 0x63, 0x87, 0x29, 0xd9, 0x02, 0x0f, 0x36, 0x96, 0x6b, 0x3e, 0x47, 0xcd, 0x2b, 0x97, 0x65, 0xbf, 0x12, 0x99, 0xc2, 0x3f, 0x1f, 0x88, 0x92, 0x4b, 0x51, 0x87, 0x11, 0xaf, 0xd6, 0x68, 0x45, 0xcd, 0xf3, 0x4a, 0x28, 0xba, 0x12, 0x4e, 0x9e, 0x24, 0x23, 0x41, 0x7f, 0xdd, 0xfe, 0x5c, 0x04, 0x3c, 0x01, 0xa8, 0xd4, 0xfe, 0x42, 0x94, 0xe9, 0xc0, 0x2e, 0xd0, 0x4c, 0xe0, 0x31, 0x19, 0xac, 0x70, 0x36, 0x7a, 0x1d };
    #expect(out[0..] == want256[0..]) catch |err| return err;
    prf(crypto.Sha384, &out, &secret, "test label", &seed);
    const want384 = [_]u8{ 0x81, 0x79, 0xbc, 0x9d, 0x28, 0xc2, 0xeb, 0xca, 0x46, 0xa0, 0x86, 0x8b, 0x70, 0xab, 0xfa, 0xbb, 0xa2, 0x56, 0xf5, 0x16, 0x93, 0x17, 0x8c, 0xaa, 0xc6, 0xed, 0x78, 0xff, 0x52, 0xc0, 0x67, 0xf9, 0x08, 0xe7, 0x6c, 0x77, 0xb5, 0x8e, 0x9b, 0xbc, 0x12, 0x17, 0xb0, 0x2f, 0x15, 0x72, 0x43, 0xe6, 0xd7, 0x3e, 0xe3, 0x46, 0x5f, 0x57, 0x1e, 0xf9, 0x55, 0x48, 0x41, 0x80, 0x1d, 0x3d, 0x9b, 0x12, 0x78, 0x6a, 0xfe, 0x38, 0xd2, 0x0c, 0xc0, 0xd0, 0x34, 0x9f, 0x17, 0xf1, 0x67, 0xf2, 0x77, 0x16, 0x2f, 0x3e, 0x0b, 0xe7, 0xac, 0xae, 0xad, 0x45, 0x2c, 0xd3, 0x56, 0xeb, 0x4d, 0xb7, 0xba, 0x25, 0xea, 0xac, 0xa4, 0x0a };
    #expect(out[0..] == want384[0..]) catch |err| return err;
}

// ServerHello（1.2 的，没有扩展）：随机数最后 8 个字节给 tail
fn hello12(out: *[44]u8, tail: []const u8) []const u8 {
    mem.copy(out[0..6], &.{ 2, 0, 0, 40, 3, 3 });
    for (0..32) |i| out[6 + i] = (i * 7) as u8;
    mem.copy(out[30..38], tail);
    mem.copy(out[38..44], &.{ 0, 0xc0, 0x2b, 0, 0, 0 });
    return out[0..44];
}

test "TLS 1.2 的 ServerHello：认 ECDHE_ECDSA 的套件；随机数里有降级的标记报 illegal_parameter；关了 1.2 报 protocol_version" {
    const a = testing.allocator();
    var conn = Conn{ .a, .r = undefined, .w = undefined, .rec = mem.alloc(a, u8, 1) catch |err| return err, .plain = mem.alloc(a, u8, 1) catch |err| return err };
    var hs = Handshake{ .c = &conn, .opts = .{ .host = "x", .roots = undefined } };
    const failed_with: ?anyerror = finish: {
        var buf: [44]u8 = undefined;
        const ok = hs.server_hello(hello12(&buf, "abcdefgh")) catch |err| break :finish err;
        #expect(ok.v12 and !ok.rsa_auth and ok.suite == .aes128_gcm_sha256) catch |err| break :finish err;
        #expect(if (hs.server_hello(hello12(&buf, "DOWNGRD\x01"))) |_| false else |e| e == error.illegal_parameter) catch |err| break :finish err;
        #expect(if (hs.server_hello(hello12(&buf, "DOWNGRD\x00"))) |_| false else |e| e == error.illegal_parameter) catch |err| break :finish err;
        hs.opts.tls12 = false;
        #expect(if (hs.server_hello(hello12(&buf, "abcdefgh"))) |_| false else |e| e == error.protocol_version) catch |err| break :finish err;
        break :finish null;
    };
    hs.deinit();
    conn.deinit();
    if (failed_with) |failure_value| return failure_value;
}

// 本机的 TCP 上我们的客户端连我们的服务器（自签的证书当根）：四种服务器私钥、ALPN、来回一条消息、关闭；服务器关了 1.3 就是走 1.2
import std.thread;
import std.core.testing;

fn echo_server(l: io.TcpListener, cert: []const u8, key_pem: []const u8, tls13: bool) void {
    const a = mem.c_allocator();
    const fs = io.blocking();
    const s = l.accept(fs) catch return;
    var conn = io.stream(s, fs);
    const key = ServerKey.from_pem(key_pem) catch { s.close(fs); return; };
    const chain = [1][]const u8{cert};
    var t = Conn.accept(a, conn.reader(), conn.writer(), .{ .cert_chain = &chain, .key, .alpn = &.{"http/1.1"}, .tls13 }) catch { s.close(fs); return; };
    finish: {
        var buf: [256]u8 = undefined;
        const n = t.read(&buf) catch break :finish;
        var reply: [300]u8 = undefined;
        mem.copy(reply[0..6], "echo: ");
        mem.copy(reply[6 .. 6 + n], buf[0..n]);
        t.write(reply[0 .. 6 + n]) catch break :finish;
        t.close();
    }
    t.deinit();
    s.close(fs);
}

fn round_trip(cert: []const u8, key_pem: []const u8, tls13: bool) anyerror!void {
    const a = testing.allocator();
    const fs = io.blocking();
    const l = io.TcpListener.listen(fs, io.Address.localhost(0)) catch |err| return err;
    const port = l.port() catch |err| { l.close(fs); return err; };
    var th = thread.spawn(a, .{}, echo_server, .{ l, cert, key_pem, tls13 }) catch |err| { l.close(fs); return err; };
    const root = x509.Certificate.parse(cert) catch |err| { th.join(); l.close(fs); return err; };
    const list = [1]x509.Certificate{root};
    const roots = x509.Roots{ .certs = &list };
    const s = io.TcpStream.connect(fs, io.Address.localhost(port)) catch |err| { th.join(); l.close(fs); return err; };
    var conn = io.stream(s, fs);
    var t = Conn.connect(a, conn.reader(), conn.writer(), .{ .host = "localhost", .roots = &roots, .alpn = &.{ "h2", "http/1.1" } }) catch |err| { s.close(fs); th.join(); l.close(fs); return err; };
    const failed_with: ?anyerror = finish: {
        #expect(t.alpn() == "http/1.1") catch |err| break :finish err;
        #expect(t.version() == (if (tls13) 0x0304 else 0x0303)) catch |err| break :finish err;
        t.write("hello over tls") catch |err| break :finish err;
        var buf: [256]u8 = undefined;
        var got: usize = 0;
        while (true) {
            const n = t.read(buf[got..]) catch |err| break :finish err;
            if (n == 0) break; // 对面 close_notify 了
            got += n;
        }
        #expect(buf[0..got] == "echo: hello over tls") catch |err| break :finish err;
        break :finish null;
    };
    t.deinit();
    s.close(fs);
    th.join();
    l.close(fs);
    if (failed_with) |failure_value| return failure_value;
}

test "TLS 1.3 和 1.2：我们的客户端连我们的服务器（P-256 / P-384 / Ed25519 / RSA 的私钥，PKCS#8、SEC 1、PKCS#1 的 PEM），ALPN、来回、close_notify" {
    for ([_]bool{ true, false }) |tls13| {
        round_trip(#embed_file("testdata/server_p256.der"), #embed_file("testdata/server_p256.key"), tls13) catch |err| return err;
        round_trip(#embed_file("testdata/server_p384.der"), #embed_file("testdata/server_p384.key"), tls13) catch |err| return err;
        round_trip(#embed_file("testdata/server_ed25519.der"), #embed_file("testdata/server_ed25519.key"), tls13) catch |err| return err;
        round_trip(#embed_file("testdata/server_rsa.der"), #embed_file("testdata/server_rsa.key"), tls13) catch |err| return err;
    }
}
