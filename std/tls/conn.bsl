//*
TLS 1.3（RFC 8446）的连接：包在一个 io.Reader / io.Writer 外面，握手完了自己也是 io.Reader / io.Writer（明文）。
connect 是客户端的握手、accept 是服务器的；之后两边一样（记录层、KeyUpdate、关闭）。
套件：TLS_AES_128_GCM_SHA256、TLS_AES_256_GCM_SHA384、TLS_CHACHA20_POLY1305_SHA256；密钥交换：X25519、secp256r1（客户端的
ClientHello 里都给了密钥，省一次 HelloRetryRequest）、secp384r1；签名：ECDSA P-256 / P-384、RSA-PSS（只验）、Ed25519。
客户端把证书链验到给的根（x509.verify_chain）、主机名对 subjectAltName；不认 TLS 1.2 的对面（报 protocol_version）。

    var store = try tls.RootStore.system(a);
    defer store.deinit();
    const roots = store.roots();
    var conn = io.stream(sock, fs);
    var t = try tls.Conn.connect(a, conn.reader(), conn.writer(), .{ .host = "example.com", .roots = &roots });
    defer t.deinit();
    try t.writer().write("GET / HTTP/1.1\r\n…");
    const n = try t.reader().read(&buf);

    // 服务器：证书链（DER，叶子在前）和私钥（PEM 读的）
    var t = try tls.Conn.accept(a, conn.reader(), conn.writer(), .{ .cert_chain = &chain, .key = try tls.ServerKey.from_pem(pem) });

读到坏数据、对面发了警报时 read / write 报 read_failed / write_failed，原因在 failure（和 alert）。没做的：会话恢复（PSK、0-RTT）、
客户端证书（客户端：服务器要时回一个空的；服务器：不要）、TLS 1.2。
*//

import std.core.io;
import std.core.mem;
import std.core.time;
import std.core.collections.{List};
import std.core.base64;
import std.crypto;
import .x509;

pub const Error = error{
    protocol_version, // 服务器不说 TLS 1.3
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
        const n = self.nonce();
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
        const n = self.nonce();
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
fn expand_label(comptime H: type, out: []u8, secret: []const u8, label: []const u8, context: []const u8) void {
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

fn derive_protection(comptime H: type, suite: Suite, secret: []const u8) Protection {
    var p = Protection{ .suite = suite, .key = #zero([32]u8), .iv = undefined, .secret = #zero([48]u8) };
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
        const len = try self.int(n);
        return self.bytes(len);
    }
};

fn put_int(out: *List(u8), a: mem.Allocator, v: usize, n: usize) mem.Error!void {
    var i = n;
    while (i > 0) {
        i -= 1;
        try out.push(a, #trunc(u8, v >> ((8 * i) as u6)));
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
    encrypted: bool = false,
    is_server: bool = false,
    eof: bool = false,
    closed: bool = false,
    hs_hash: HashKind = .sha256,

    pub fn connect(a: mem.Allocator, r: io.Reader, w: io.Writer, opts: Options) Error!Conn {
        const rec = mem.alloc(a, u8, 5 + max_cipher) catch return error.out_of_memory;
        errdefer mem.free(a, rec);
        const plain = mem.alloc(a, u8, max_cipher) catch return error.out_of_memory;
        errdefer mem.free(a, plain);
        var self = Conn{ .a = a, .r = r, .w = w, .rec = rec, .plain = plain };
        var hs = Handshake{ .c = &self, .opts = opts };
        defer hs.deinit();
        hs.run() catch |e| {
            if (e != error.alert and e != error.read_failed and e != error.write_failed and e != error.truncated) self.send_alert(alert_for(e));
            if (opts.diagnostics) |d| d.* = .{ .cert_failure = self.cert_failure, .alert = self.alert };
            return e;
        };
        self.alpn_len = hs.alpn_len;
        return self;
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

    // 写一条记录（握手完了加密；内层的内容类型放在明文最后）
    fn write_record(self: *Conn, ctype: u8, data: []const u8) Error!void {
        var buf: [5 + max_record + 1 + 16]u8 = undefined;
        if (!self.encrypted) {
            buf[0] = ctype;
            buf[1] = 3;
            buf[2] = if (ctype == 22 and !self.is_server) 1 else 3; // ClientHello 的记录写 0x0301（同各家的兼容写法）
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
            try self.read_full(self.rec[0..5]);
            const ctype = self.rec[0];
            const len = (self.rec[3] as usize) << 8 | self.rec[4];
            if (self.rec[1] != 3) return error.decode_error;
            if (len > (if (self.encrypted) max_cipher else max_record)) return error.record_overflow;
            try self.read_full(self.rec[5 .. 5 + len]);
            const body = self.rec[5 .. 5 + len];
            if (ctype == 20) { // ChangeCipherSpec：兼容中间设备的，丢掉
                if (len != 1 or body[0] != 1) return error.unexpected_message;
                continue;
            }
            if (!self.encrypted or ctype != 23) {
                if (self.encrypted) return error.unexpected_message; // 加密以后只有 application_data
                mem.copy(self.plain[0..len], body);
                return .{ .ctype = ctype, .len = len };
            }
            if (len < 17) return error.decode_error;
            var tag: [16]u8 = undefined;
            mem.copy(&tag, body[len - 16 .. len]);
            try self.read_p.open(self.plain[0 .. len - 16], body[0 .. len - 16], tag, self.rec[0..5]);
            // 去掉补的 0，最后一个非 0 的字节是真正的内容类型
            var n = len - 16;
            while (n > 0 and self.plain[n - 1] == 0) n -= 1;
            if (n == 0) return error.unexpected_message;
            if (n - 1 > max_record) return error.record_overflow;
            return .{ .ctype = self.plain[n - 1], .len = n - 1 };
        }
    }

    // 握手以后：下一条应用数据（握手消息：NewSessionTicket 丢掉、KeyUpdate 照做；警报：close_notify 是读完了）
    fn next_app_record(self: *Conn) Error!void {
        while (true) {
            const r = try self.read_record();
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
                22 => try self.post_handshake(self.plain[0..r.len]),
                else => return error.unexpected_message,
            }
        }
    }

    fn post_handshake(self: *Conn, msgs_in: []const u8) Error!void {
        var msgs = Reader{ .s = msgs_in };
        while (msgs.s.len > 0) {
            const typ = try msgs.int(1);
            const body = try msgs.vec(3);
            if (typ == 4) continue; // NewSessionTicket：不做会话恢复
            if (typ != 24 or body.len != 1 or body[0] > 1) return error.unexpected_message;
            // KeyUpdate：换读的密钥；要求了的话也换写的、告诉对面
            self.read_p = self.next_protection(&self.read_p);
            if (body[0] == 1) {
                try self.write_record(22, &.{ 24, 0, 0, 1, 0 });
                self.write_p = self.next_protection(&self.write_p);
            }
        }
    }

    fn next_protection(self: *const Conn, p: *const Protection) Protection {
        if (self.hs_hash == .sha384) return next_secret(crypto.Sha384, p);
        return next_secret(crypto.Sha256, p);
    }
};

fn next_secret(comptime H: type, p: *const Protection) Protection {
    var s: [H.digest_len]u8 = undefined;
    expand_label(H, &s, p.secret[0..H.digest_len], "traffic upd", "");
    return derive_protection(H, p.suite, &s);
}

const Record = struct {
    ctype: u8,
    len: usize,
};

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
        defer hello.deinit(self.c.a);
        const first_groups = [2]u32{ group_x25519, group_p256 };
        try self.client_hello(&hello, &first_groups, "");
        try self.send_handshake(hello.items);
        var sh = try self.next_message(2);
        var info = try self.server_hello(sh);
        if (info.retry) {
            // HelloRetryRequest：第一个 ClientHello 在记录里换成它的哈希（message_hash），用服务器要的组再发一次
            if (info.group != group_x25519 and info.group != group_p256 and info.group != group_p384) return error.illegal_parameter;
            if (info.group == group_p384) self.p384 = crypto.P384.KeyPair.generate();
            try self.replace_first_hello(info.suite);
            hello.clear();
            const groups = [1]u32{info.group};
            try self.client_hello(&hello, &groups, info.cookie);
            try self.send_handshake(hello.items);
            sh = try self.next_message(2);
            const second = try self.server_hello(sh);
            if (second.retry or second.suite != info.suite or second.group != info.group) return error.illegal_parameter;
            info = second;
        }
        if (info.suite == .aes256_gcm_sha384) {
            self.c.hs_hash = .sha384;
            return self.rest(crypto.Sha384, info);
        }
        return self.rest(crypto.Sha256, info);
    }

    fn client_hello(self: *Handshake, out: *List(u8), groups: []const u32, cookie: []const u8) Error!void {
        const a = self.c.a;
        var b: List(u8) = .{};
        defer b.deinit(a);
        try put_int(&b, a, 0x0303, 2);
        try b.append_slice(a, &self.random);
        try b.push(a, 32);
        try b.append_slice(a, &self.session_id);
        try b.append_slice(a, &.{ 0, 6, 0x13, 0x01, 0x13, 0x02, 0x13, 0x03, 1, 0 }); // 三个套件、不压缩
        var ext: List(u8) = .{};
        defer ext.deinit(a);
        // server_name（是 IP 时不发）
        var ipb: [16]u8 = undefined;
        const host = self.opts.host;
        if (io.Address.parse(host) == null and !is_ip4(host, &ipb)) {
            try put_int(&ext, a, 0, 2);
            try put_int(&ext, a, host.len + 5, 2);
            try put_int(&ext, a, host.len + 3, 2);
            try ext.push(a, 0);
            try put_int(&ext, a, host.len, 2);
            try ext.append_slice(a, host);
        }
        // supported_versions：只有 TLS 1.3
        try ext.append_slice(a, &.{ 0, 43, 0, 3, 2, 3, 4 });
        // supported_groups
        try ext.append_slice(a, &.{ 0, 10, 0, 8, 0, 6, 0, 0x1d, 0, 0x17, 0, 0x18 });
        // signature_algorithms
        const sigs = [_]u8{ 0x04, 0x03, 0x05, 0x03, 0x08, 0x07, 0x08, 0x04, 0x08, 0x05, 0x08, 0x06, 0x04, 0x01, 0x05, 0x01, 0x06, 0x01 };
        try put_int(&ext, a, 13, 2);
        try put_int(&ext, a, sigs.len + 2, 2);
        try put_int(&ext, a, sigs.len, 2);
        try ext.append_slice(a, &sigs);
        // key_share
        var shares: List(u8) = .{};
        defer shares.deinit(a);
        for (groups) |g| {
            try put_int(&shares, a, g, 2);
            if (g == group_x25519) {
                const pk = crypto.X25519.public_key(self.x25519_secret);
                try put_int(&shares, a, 32, 2);
                try shares.append_slice(a, &pk);
            } else if (g == group_p256) {
                var pk: [65]u8 = undefined;
                self.p256.public_key.to_sec1(&pk);
                try put_int(&shares, a, 65, 2);
                try shares.append_slice(a, &pk);
            } else {
                var pk: [97]u8 = undefined;
                self.p384.public_key.to_sec1(&pk);
                try put_int(&shares, a, 97, 2);
                try shares.append_slice(a, &pk);
            }
        }
        try put_int(&ext, a, 51, 2);
        try put_int(&ext, a, shares.items.len + 2, 2);
        try put_int(&ext, a, shares.items.len, 2);
        try ext.append_slice(a, shares.items);
        // ALPN
        if (self.opts.alpn.len > 0) {
            var list: List(u8) = .{};
            defer list.deinit(a);
            for (self.opts.alpn) |p| {
                try list.push(a, #trunc(u8, p.len));
                try list.append_slice(a, p);
            }
            try put_int(&ext, a, 16, 2);
            try put_int(&ext, a, list.items.len + 2, 2);
            try put_int(&ext, a, list.items.len, 2);
            try ext.append_slice(a, list.items);
        }
        if (cookie.len > 0) {
            try put_int(&ext, a, 44, 2);
            try put_int(&ext, a, cookie.len + 2, 2);
            try put_int(&ext, a, cookie.len, 2);
            try ext.append_slice(a, cookie);
        }
        try put_int(&b, a, ext.items.len, 2);
        try b.append_slice(a, ext.items);
        try out.push(a, 1);
        try put_int(out, a, b.items.len, 3);
        try out.append_slice(a, b.items);
    }

    fn send_handshake(self: *Handshake, msg: []const u8) Error!void {
        try self.transcript.append_slice(self.c.a, msg);
        var rest = msg;
        while (rest.len > 0) {
            const n = #min(rest.len, max_record);
            try self.c.write_record(22, rest[0..n]);
            rest = rest[n..];
        }
        self.c.w.flush() catch return error.write_failed;
    }

    // 下一个握手消息（整个，连类型和长度），要是 typ 类型的；记进 transcript
    fn next_message(self: *Handshake, typ: u8) Error![]const u8 {
        const m = try self.next_any();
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
                    try self.transcript.append_slice(self.c.a, m);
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
            const r = try self.c.read_record();
            if (r.ctype == 21) {
                self.c.alert = if (r.len >= 2) self.c.plain[1] else 0;
                return error.alert;
            }
            if (r.ctype != 22) return error.unexpected_message;
            try self.msgs.append_slice(self.c.a, self.c.plain[0..r.len]);
        }
    }

    const Hello = struct {
        retry: bool,
        suite: Suite,
        group: u32,
        share: []const u8,
        cookie: []const u8,
    };

    fn server_hello(self: *Handshake, msg: []const u8) Error!Hello {
        var r = Reader{ .s = msg[4..] };
        if ((try r.int(2)) != 0x0303) return error.protocol_version;
        const random = try r.bytes(32);
        const sid = try r.vec(1);
        if (!(sid == self.session_id[0..])) return error.illegal_parameter;
        const suite_id = try r.int(2);
        const suite: Suite = switch (suite_id) {
            0x1301 => .aes128_gcm_sha256,
            0x1302 => .aes256_gcm_sha384,
            0x1303 => .chacha20_poly1305_sha256,
            else => return error.illegal_parameter,
        };
        if ((try r.int(1)) != 0) return error.illegal_parameter;
        var h = Hello{ .retry = random == hrr_random[0..], .suite = suite, .group = 0, .share = "", .cookie = "" };
        var exts = Reader{ .s = try r.vec(2) };
        var version_ok = false;
        while (exts.s.len > 0) {
            const typ = try exts.int(2);
            var body = Reader{ .s = try exts.vec(2) };
            switch (typ) {
                43 => version_ok = (try body.int(2)) == 0x0304,
                51 => {
                    h.group = try body.int(2);
                    if (!h.retry) h.share = try body.vec(2);
                },
                44 => h.cookie = try body.vec(2),
                else => {},
            }
        }
        if (!version_ok) return error.protocol_version;
        if (h.group == 0) return error.handshake_failure;
        return h;
    }

    // HelloRetryRequest 以后：transcript 里第一个 ClientHello 换成 message_hash(它的哈希)
    fn replace_first_hello(self: *Handshake, suite: Suite) Error!void {
        const a = self.c.a;
        const t = self.transcript.items;
        const ch_len = 4 + ((t[1] as usize) << 16 | (t[2] as usize) << 8 | t[3]);
        var out: List(u8) = .{};
        errdefer out.deinit(a);
        if (suite == .aes256_gcm_sha384) {
            const d = crypto.Sha384.hash(t[0..ch_len]);
            try out.append_slice(a, &.{ 254, 0, 0, 48 });
            try out.append_slice(a, &d);
        } else {
            const d = crypto.Sha256.hash(t[0..ch_len]);
            try out.append_slice(a, &.{ 254, 0, 0, 32 });
            try out.append_slice(a, &d);
        }
        try out.append_slice(a, t[ch_len..]);
        self.transcript.deinit(a);
        self.transcript = out;
    }

    fn transcript_hash(self: *const Handshake, comptime H: type) [H.digest_len]u8 {
        return H.hash(self.transcript.items);
    }

    // ServerHello 以后：密钥、加密的握手消息、证书、Finished
    fn rest(self: *Handshake, comptime H: type, info: Hello) Error!void {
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
        c.encrypted = true;
        // EncryptedExtensions
        const ee = try self.next_message(8);
        try self.encrypted_extensions(ee);
        // CertificateRequest（可选）、Certificate、CertificateVerify
        var m = try self.next_any();
        var cert_requested = false;
        if (m[0] == 13) {
            cert_requested = true;
            m = try self.next_any();
        }
        if (m[0] != 11) return error.unexpected_message;
        var leaf_key_algo = x509.KeyAlgo.other;
        var leaf_key: [600]u8 = undefined;
        var leaf_key_len: usize = 0;
        try self.certificates(m, &leaf_key_algo, &leaf_key, &leaf_key_len);
        const h_cert = self.transcript_hash(H);
        const cv = try self.next_message(15);
        try verify_certificate_verify(cv, &h_cert, leaf_key_algo, leaf_key[0..leaf_key_len]);
        // 服务器的 Finished
        const h_cv = self.transcript_hash(H);
        var s_fin_key: [H.digest_len]u8 = undefined;
        expand_label(H, &s_fin_key, &s_hs, "finished", "");
        var want: [H.digest_len]u8 = undefined;
        crypto.Hmac(H).create(&want, &h_cv, &s_fin_key);
        const fin = try self.next_message(20);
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
        if (cert_requested) try self.send_handshake(&.{ 11, 0, 0, 4, 0, 0, 0, 0 }); // 空的 Certificate：没有客户端证书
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
        try self.send_handshake(cfin[0 .. 4 + dl]);
        c.read_p = derive_protection(H, info.suite, &s_ap);
        c.write_p = derive_protection(H, info.suite, &c_ap);
        // 握手记录里 Finished 后面跟着的（同一条记录里的 NewSessionTicket）交给读的那边
        if (self.msg_pos < self.msgs.items.len) try c.post_handshake(self.msgs.items[self.msg_pos..]);
    }

    fn encrypted_extensions(self: *Handshake, msg: []const u8) Error!void {
        var r = Reader{ .s = msg[4..] };
        var exts = Reader{ .s = try r.vec(2) };
        while (exts.s.len > 0) {
            const typ = try exts.int(2);
            var body = Reader{ .s = try exts.vec(2) };
            if (typ == 16) {
                var list = Reader{ .s = try body.vec(2) };
                const proto = try list.vec(1);
                if (proto.len == 0) return error.decode_error;
                mem.copy(self.c.alpn_buf[0..proto.len], proto);
                self.alpn_len = proto.len;
            }
        }
    }

    // Certificate：解析每张证书、验到根、对主机名；叶子的公钥拷出来给 CertificateVerify 用
    fn certificates(self: *Handshake, msg: []const u8, algo: *x509.KeyAlgo, key: *[600]u8, out_len: *usize) Error!void {
        var r = Reader{ .s = msg[4..] };
        _ = try r.vec(1); // certificate_request_context
        var list = Reader{ .s = try r.vec(3) };
        var certs: List(x509.Certificate) = .{};
        defer certs.deinit(self.c.a);
        while (list.s.len > 0) {
            const der = try list.vec(3);
            _ = try list.vec(2); // 每张证书的扩展（OCSP、SCT）不看
            const cert = x509.Certificate.parse(der) catch |e| {
                self.c.cert_failure = e;
                return error.bad_certificate;
            };
            try certs.push(self.c.a, cert);
        }
        if (certs.items.len == 0) return error.bad_certificate;
        const now = self.opts.now orelse time.DateTime.now_utc().to_unix();
        x509.verify_chain(certs.items, self.opts.roots, self.opts.host, now) catch |e| {
            self.c.cert_failure = e;
            return error.bad_certificate;
        };
        const leaf = &certs.items[0];
        if (leaf.public_key.len > key.len) return error.bad_certificate;
        algo.* = leaf.key_algo;
        mem.copy(key[0..leaf.public_key.len], leaf.public_key);
        out_len.* = leaf.public_key.len;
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
    const scheme = try r.int(2);
    const sig = try r.vec(2);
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

// 服务器的私钥（ECDSA P-256 / P-384、Ed25519、RSA）；签名算法跟着它（RSA 用 rsa_pss_rsae_sha256）
pub const ServerKey = union(enum) {
    p256: crypto.P256.KeyPair,
    p384: crypto.P384.KeyPair,
    ed25519: crypto.Ed25519.KeyPair,
    rsa: crypto.RsaPrivateKey,

    // PEM：PKCS#8 的 "PRIVATE KEY"（EC、Ed25519、RSA）、SEC 1 的 "EC PRIVATE KEY"、PKCS#1 的 "RSA PRIVATE KEY"
    pub fn from_pem(pem: []const u8) Error!ServerKey {
        var der_buf: [4096]u8 = undefined;
        const begin = mem.index_of_slice(pem, "-----BEGIN ") orelse return error.decode_error;
        const label_end = mem.index_of_slice(pem[begin + 11 ..], "-----") orelse return error.decode_error;
        const label = pem[begin + 11 .. begin + 11 + label_end];
        const body_start = begin + 11 + label_end + 5;
        const end = mem.index_of_slice(pem[body_start..], "-----END") orelse return error.decode_error;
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
};

fn accept_conn(a: mem.Allocator, r: io.Reader, w: io.Writer, opts: ServerOptions) Error!Conn {
    const rec = mem.alloc(a, u8, 5 + max_cipher) catch return error.out_of_memory;
    errdefer mem.free(a, rec);
    const plain = mem.alloc(a, u8, max_cipher) catch return error.out_of_memory;
    errdefer mem.free(a, plain);
    var self = Conn{ .a = a, .r = r, .w = w, .rec = rec, .plain = plain, .is_server = true };
    var hs = ServerHandshake{ .c = &self, .opts = opts };
    defer hs.deinit();
    hs.run() catch |e| {
        if (e != error.alert and e != error.read_failed and e != error.write_failed and e != error.truncated) self.send_alert(alert_for(e));
        if (opts.diagnostics) |dg| dg.* = .{ .alert = self.alert };
        return e;
    };
    self.alpn_len = hs.alpn_len;
    return self;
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
        suite: ?Suite,
        x25519: ?[]const u8,
        p256: ?[]const u8,
        p384: ?[]const u8,
        groups: u32, // 客户端说支持的组：第 0 位 x25519、第 1 位 P-256、第 2 位 P-384
        sigs_ok: bool, // 客户端接受我们的签名算法
        versions_ok: bool,
    };

    fn scheme(self: *const ServerHandshake) u32 {
        return switch (self.opts.key) {
            .p256 => 0x0403,
            .p384 => 0x0503,
            .ed25519 => 0x0807,
            .rsa => 0x0804,
        };
    }

    fn parse_hello(self: *ServerHandshake, msg: []const u8) Error!Hello {
        var r = Reader{ .s = msg[4..] };
        _ = try r.int(2);
        _ = try r.bytes(32);
        var h = Hello{ .session_id = try r.vec(1), .suite = null, .x25519 = null, .p256 = null, .p384 = null, .groups = 0, .sigs_ok = false, .versions_ok = false };
        var suites = Reader{ .s = try r.vec(2) };
        // 服务器的偏好：AES-128-GCM、ChaCha20、AES-256-GCM（都有硬件；短的先）
        var have = [3]bool{ false, false, false };
        while (suites.s.len > 0) {
            const id = try suites.int(2);
            if (id == 0x1301) have[0] = true;
            if (id == 0x1303) have[1] = true;
            if (id == 0x1302) have[2] = true;
        }
        h.suite = if (have[0]) .aes128_gcm_sha256 else if (have[1]) .chacha20_poly1305_sha256 else if (have[2]) .aes256_gcm_sha384 else null;
        const comp = try r.vec(1);
        if (mem.index_of(comp, 0) == null) return error.illegal_parameter;
        var exts = Reader{ .s = try r.vec(2) };
        while (exts.s.len > 0) {
            const typ = try exts.int(2);
            var body = Reader{ .s = try exts.vec(2) };
            switch (typ) {
                43 => {
                    var vs = Reader{ .s = try body.vec(1) };
                    while (vs.s.len > 0) {
                        if ((try vs.int(2)) == 0x0304) h.versions_ok = true;
                    }
                },
                10 => {
                    var gs = Reader{ .s = try body.vec(2) };
                    while (gs.s.len > 0) {
                        const g = try gs.int(2);
                        if (g == group_x25519) h.groups |= 1;
                        if (g == group_p256) h.groups |= 2;
                        if (g == group_p384) h.groups |= 4;
                    }
                },
                51 => {
                    var ks = Reader{ .s = try body.vec(2) };
                    while (ks.s.len > 0) {
                        const g = try ks.int(2);
                        const key = try ks.vec(2);
                        if (g == group_x25519 and key.len == 32) h.x25519 = key;
                        if (g == group_p256 and key.len == 65) h.p256 = key;
                        if (g == group_p384 and key.len == 97) h.p384 = key;
                    }
                },
                13 => {
                    var ss = Reader{ .s = try body.vec(2) };
                    const want = self.scheme();
                    while (ss.s.len > 0) {
                        if ((try ss.int(2)) == want) h.sigs_ok = true;
                    }
                },
                16 => {
                    var list = Reader{ .s = try body.vec(2) };
                    var offered: List([]const u8) = .{};
                    defer offered.deinit(self.c.a);
                    while (list.s.len > 0) try offered.push(self.c.a, try list.vec(1));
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
                },
                else => {},
            }
        }
        if (!h.versions_ok) return error.protocol_version;
        if (h.suite == null or !h.sigs_ok) return error.handshake_failure;
        return h;
    }

    fn run(self: *ServerHandshake) Error!void {
        self.base = Handshake{ .c = self.c, .opts = .{ .host = "", .roots = undefined } };
        var ch = try self.base.next_message(1);
        var hello = try self.parse_hello(ch);
        var sid: [32]u8 = undefined;
        if (hello.session_id.len > 32) return error.illegal_parameter;
        mem.copy(sid[0..hello.session_id.len], hello.session_id);
        const sid_len = hello.session_id.len;
        const suite = hello.suite.?;
        // 客户端给的密钥里没有我们认的组：HelloRetryRequest 要一个（它说支持的里面挑）
        if (hello.x25519 == null and hello.p256 == null and hello.p384 == null) {
            const g: u32 = if (hello.groups & 1 != 0) group_x25519 else if (hello.groups & 2 != 0) group_p256 else if (hello.groups & 4 != 0) group_p384 else return error.handshake_failure;
            try self.base.replace_first_hello(suite);
            var hrr: List(u8) = .{};
            defer hrr.deinit(self.c.a);
            try self.server_hello(&hrr, &hrr_random, sid[0..sid_len], suite, g, "");
            try self.base.send_handshake(hrr.items);
            ch = try self.base.next_message(1);
            hello = try self.parse_hello(ch);
            if (hello.suite.? != suite) return error.illegal_parameter;
            if ((g == group_x25519 and hello.x25519 == null) or (g == group_p256 and hello.p256 == null) or (g == group_p384 and hello.p384 == null)) return error.illegal_parameter;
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
        defer sh.deinit(self.c.a);
        try self.server_hello(&sh, &random, sid[0..sid_len], suite, group, mine[0..mine_len]);
        try self.base.send_handshake(sh.items);
        if (sid_len > 0) { // 客户端在兼容中间设备的模式（给了 session id）：我们也发一个 ChangeCipherSpec
            const ccs = [_]u8{ 20, 3, 3, 0, 1, 1 };
            self.c.w.write(&ccs) catch return error.write_failed;
        }
        if (suite == .aes256_gcm_sha384) {
            self.c.hs_hash = .sha384;
            return self.rest(crypto.Sha384, suite, shared[0..shared_len]);
        }
        return self.rest(crypto.Sha256, suite, shared[0..shared_len]);
    }

    fn server_hello(self: *ServerHandshake, out: *List(u8), random: *const [32]u8, sid: []const u8, suite: Suite, group: u32, share: []const u8) Error!void {
        const a = self.c.a;
        var b: List(u8) = .{};
        defer b.deinit(a);
        try put_int(&b, a, 0x0303, 2);
        try b.append_slice(a, random);
        try b.push(a, #trunc(u8, sid.len));
        try b.append_slice(a, sid);
        try put_int(&b, a, switch (suite) {
            .aes128_gcm_sha256 => 0x1301,
            .aes256_gcm_sha384 => 0x1302,
            .chacha20_poly1305_sha256 => 0x1303,
        }, 2);
        try b.push(a, 0);
        var ext: List(u8) = .{};
        defer ext.deinit(a);
        try ext.append_slice(a, &.{ 0, 43, 0, 2, 3, 4 });
        try put_int(&ext, a, 51, 2);
        if (share.len == 0) { // HelloRetryRequest：只说要哪个组
            try put_int(&ext, a, 2, 2);
            try put_int(&ext, a, group, 2);
        } else {
            try put_int(&ext, a, share.len + 4, 2);
            try put_int(&ext, a, group, 2);
            try put_int(&ext, a, share.len, 2);
            try ext.append_slice(a, share);
        }
        try put_int(&b, a, ext.items.len, 2);
        try b.append_slice(a, ext.items);
        try out.push(a, 2);
        try put_int(out, a, b.items.len, 3);
        try out.append_slice(a, b.items);
    }

    fn rest(self: *ServerHandshake, comptime H: type, suite: Suite, shared: []const u8) Error!void {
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
        c.encrypted = true;
        const a = c.a;
        // EncryptedExtensions（ALPN）
        var ee: List(u8) = .{};
        defer ee.deinit(a);
        var exts: List(u8) = .{};
        defer exts.deinit(a);
        if (self.alpn_len > 0) {
            try put_int(&exts, a, 16, 2);
            try put_int(&exts, a, self.alpn_len + 3, 2);
            try put_int(&exts, a, self.alpn_len + 1, 2);
            try exts.push(a, #trunc(u8, self.alpn_len));
            try exts.append_slice(a, c.alpn_buf[0..self.alpn_len]);
        }
        try ee.push(a, 8);
        try put_int(&ee, a, exts.items.len + 2, 3);
        try put_int(&ee, a, exts.items.len, 2);
        try ee.append_slice(a, exts.items);
        try self.base.send_handshake(ee.items);
        // Certificate
        var cert: List(u8) = .{};
        defer cert.deinit(a);
        var list: List(u8) = .{};
        defer list.deinit(a);
        for (self.opts.cert_chain) |der| {
            try put_int(&list, a, der.len, 3);
            try list.append_slice(a, der);
            try put_int(&list, a, 0, 2);
        }
        try cert.push(a, 11);
        try put_int(&cert, a, list.items.len + 4, 3);
        try cert.push(a, 0);
        try put_int(&cert, a, list.items.len, 3);
        try cert.append_slice(a, list.items);
        try self.base.send_handshake(cert.items);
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
        var sig_buf: [128]u8 = undefined;
        var rsa_sig: [512]u8 = undefined;
        var sig: []const u8 = "";
        switch (self.opts.key) {
            .p256 => |*kp| {
                const d = crypto.Sha256.hash(signed);
                const s = kp.sign(&d);
                sig = s.to_der(&sig_buf);
            },
            .p384 => |*kp| {
                const d = crypto.Sha384.hash(signed);
                const s = kp.sign(&d);
                sig = s.to_der(&sig_buf);
            },
            .ed25519 => |*kp| {
                const s = kp.sign(signed);
                mem.copy(sig_buf[0..64], &s);
                sig = sig_buf[0..64];
            },
            .rsa => |*sk| {
                const d = crypto.Sha256.hash(signed);
                sig = crypto.sign_pss(crypto.Sha256, &rsa_sig, &d, sk) catch return error.handshake_failure;
            },
        }
        var cv: List(u8) = .{};
        defer cv.deinit(a);
        try cv.push(a, 15);
        try put_int(&cv, a, sig.len + 4, 3);
        try put_int(&cv, a, self.scheme(), 2);
        try put_int(&cv, a, sig.len, 2);
        try cv.append_slice(a, sig);
        try self.base.send_handshake(cv.items);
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
        try self.base.send_handshake(fin[0 .. 4 + H.digest_len]);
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
        const cfin = try self.base.next_message(20);
        if (cfin.len != 4 + H.digest_len or !crypto.timing_safe_eql(cfin[4..], &want)) return error.decrypt_error;
        c.read_p = derive_protection(H, suite, &c_ap);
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
    try #expect(out[0..] == want[0..]);
    for ([_]Suite{ .aes128_gcm_sha256, .aes256_gcm_sha384, .chacha20_poly1305_sha256 }) |suite| {
        var w = derive_protection(crypto.Sha256, suite, &secret);
        var r = derive_protection(crypto.Sha256, suite, &secret);
        var ct: [5]u8 = undefined;
        var tag: [16]u8 = undefined;
        w.seal(&ct, &tag, "hello", "hdr");
        var pt: [5]u8 = undefined;
        try r.open(&pt, &ct, tag, "hdr");
        try #expect(pt[0..] == "hello");
        w.seal(&ct, &tag, "again", "hdr");
        r.seq += 1; // 序号对不上：nonce 不一样
        try #expect(if (r.open(&pt, &ct, tag, "hdr")) |_| false else |_| true);
    }
}

// 本机的 TCP 上我们的客户端连我们的服务器（自签的证书当根）：三种服务器私钥、ALPN、来回一条消息、关闭
import std.core.thread;
import std.core.testing;

fn echo_server(l: io.TcpListener, cert: []const u8, key_pem: []const u8) void {
    const a = mem.c_allocator();
    const fs = io.blocking();
    const s = l.accept(fs) catch return;
    defer s.close(fs);
    var conn = io.stream(s, fs);
    const key = ServerKey.from_pem(key_pem) catch return;
    const chain = [1][]const u8{cert};
    var t = Conn.accept(a, conn.reader(), conn.writer(), .{ .cert_chain = &chain, .key = key, .alpn = &.{"http/1.1"} }) catch return;
    defer t.deinit();
    var buf: [256]u8 = undefined;
    const n = t.read(&buf) catch return;
    var reply: [300]u8 = undefined;
    mem.copy(reply[0..6], "echo: ");
    mem.copy(reply[6 .. 6 + n], buf[0..n]);
    t.write(reply[0 .. 6 + n]) catch return;
    t.close();
}

fn round_trip(cert: []const u8, key_pem: []const u8) !void {
    const a = testing.allocator();
    const fs = io.blocking();
    const l = try io.TcpListener.listen(fs, io.Address.localhost(0));
    defer l.close(fs);
    const port = try l.port();
    var th = try thread.spawn(a, .{}, echo_server, .{ l, cert, key_pem });
    defer th.join();
    const root = try x509.Certificate.parse(cert);
    const list = [1]x509.Certificate{root};
    const roots = x509.Roots{ .certs = &list };
    const s = try io.TcpStream.connect(fs, io.Address.localhost(port));
    defer s.close(fs);
    var conn = io.stream(s, fs);
    var t = try Conn.connect(a, conn.reader(), conn.writer(), .{ .host = "localhost", .roots = &roots, .alpn = &.{ "h2", "http/1.1" } });
    defer t.deinit();
    try #expect(t.alpn() == "http/1.1");
    try t.write("hello over tls");
    var buf: [256]u8 = undefined;
    var got: usize = 0;
    while (true) {
        const n = try t.read(buf[got..]);
        if (n == 0) break; // 对面 close_notify 了
        got += n;
    }
    try #expect(buf[0..got] == "echo: hello over tls");
}

test "TLS 1.3：我们的客户端连我们的服务器（P-256 / P-384 / Ed25519 / RSA 的私钥，PKCS#8、SEC 1、PKCS#1 的 PEM），ALPN、来回、close_notify" {
    try round_trip(#embed_file("testdata/server_p256.der"), #embed_file("testdata/server_p256.key"));
    try round_trip(#embed_file("testdata/server_p384.der"), #embed_file("testdata/server_p384.key"));
    try round_trip(#embed_file("testdata/server_ed25519.der"), #embed_file("testdata/server_ed25519.key"));
    try round_trip(#embed_file("testdata/server_rsa.der"), #embed_file("testdata/server_rsa.key"));
}
