//*
服务器的身份：证书链和私钥。Let's Encrypt（certbot、acme.sh）给的就是这两个文件——fullchain.pem、privkey.pem。

    var id = try tls.Identity.load(io.blocking(), a, "fullchain.pem", "privkey.pem");
    defer id.deinit();
    try http.serve(.{ .port = 443, .host = "0.0.0.0", .tls = &id }, handle);
*//

import std.core.base64;
import std.core.collections.{List};
import std.core.mem;
import std.io;
import .conn.{ServerKey};
import .x509;

pub const Identity = struct {
    a: mem.Allocator,
    chain: []const []const u8, // DER，自己的那张在前
    key: ServerKey,

    /// 两段 PEM 的文字。证书读不出来是 bad_certificate，私钥读不出来是 bad_private_key（要口令的不认：先用 openssl pkey 去掉）
    pub fn from_pem(a: mem.Allocator, certs: []const u8, key: []const u8) !Identity {
        const k = ServerKey.from_pem(key) catch return error.bad_private_key;
        const chain = certificates_in(a, certs);
        var self = Identity{ .a, .chain, .key = k };
        errdefer self.deinit();
        if (chain.len == 0) return error.bad_certificate;
        for der in chain { _ = x509.Certificate.parse(der) catch return error.bad_certificate; }
        return self;
    }

    /// 从两个文件读
    @also_called("open", "from_files", "read", "load_cert_chain", "load_x509_key_pair")
    pub fn load(fs: io.Io, a: mem.Allocator, certs_file: []const u8, key_file: []const u8) !Identity {
        const certs = try io.read_file(fs, a, certs_file);
        defer mem.free(a, certs);
        const key = try io.read_file(fs, a, key_file);
        defer mem.free(a, key);
        defer mem.wipe(key);
        return Identity.from_pem(a, certs, key);
    }

    @arena
    pub fn deinit(self: *Identity) void {
        for der in self.chain { mem.free(self.a, der); }
        mem.free(self.a, self.chain);
        self.chain = &.{};
    }
};

/// PEM 里的每个 CERTIFICATE，换成 DER（各自从 a 分配）；写坏的跳过
pub fn certificates_in(a: mem.Allocator, pem: []const u8) []const []const u8 {
    const begin = "-----BEGIN CERTIFICATE-----";
    var out = List([]const u8).init(a);
    var rest = pem;
    while (rest.index_of(begin)) |b| {
        const body = rest[b + begin.len ..];
        const e = body.index_of("-----END CERTIFICATE-----") ?? break;
        rest = body[e..];
        const der = mem.alloc(a, u8, base64.max_decoded_len(e));
        defer mem.free(a, der);
        const n = base64.decode(der, body[0..e]) catch continue;
        out.push(mem.dupe(a, u8, der[0..n]));
    }
    return out.to_owned_slice();
}
