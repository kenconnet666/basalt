//*
信任的根证书：系统的（Windows 的“受信任的根证书颁发机构”存储，Linux 发行版的 CA 包），或者自己给的 PEM / DER。
解析不了的证书跳过（老的根里有 x509 不认的写法）。证书的字节各自拷一份，解析出来的切片指着它们。

    var store = try tls.RootStore.system(a);
    defer store.deinit();
    const roots = store.roots();

Windows 只读本机存储里现有的根：系统按需从 Windows Update 补根证书，没访问过的 CA 可能还不在里面（Go、rustls 用系统的验证接口绕开它，
这里还没做；缺了的可以 add_pem 自己加）。
*//

import builtin;
import std.core.io;
import std.core.mem;
import std.core.base64;
import std.core.collections.{List};
import .x509;

pub const Error = error{ out_of_memory, no_roots };

pub const RootStore = struct {
    a: mem.Allocator,
    blobs: List([]u8) = .{},
    certs: List(x509.Certificate) = .{},

    pub fn init(a: mem.Allocator) RootStore {
        return .{ .a = a };
    }

    pub fn deinit(self: *RootStore) void {
        for (self.blobs.items) |b| mem.free(self.a, b);
        self.blobs.deinit(self.a);
        self.certs.deinit(self.a);
    }

    pub fn roots(self: *const RootStore) x509.Roots {
        return .{ .certs = self.certs.items };
    }

    // 加一份 DER 的证书（拷一份）；解析不了的不加、返回假
    pub fn add_der(self: *RootStore, der: []const u8) mem.Error!bool {
        const copy = try mem.dupe(self.a, u8, der);
        const cert = x509.Certificate.parse(copy) catch {
            mem.free(self.a, copy);
            return false;
        };
        try self.blobs.push(self.a, copy);
        try self.certs.push(self.a, cert);
        return true;
    }

    // PEM 里的每个 CERTIFICATE；返回加了几个
    pub fn add_pem(self: *RootStore, pem: []const u8) mem.Error!usize {
        const begin = "-----BEGIN CERTIFICATE-----";
        const end = "-----END CERTIFICATE-----";
        var rest = pem;
        var added: usize = 0;
        var buf: List(u8) = .{};
        defer buf.deinit(self.a);
        while (mem.index_of_slice(rest, begin)) |b| {
            const body_start = b + begin.len;
            const e = mem.index_of_slice(rest[body_start..], end) orelse break;
            const body = rest[body_start .. body_start + e];
            rest = rest[body_start + e + end.len ..];
            try buf.ensure_capacity(self.a, base64.max_decoded_len(body.len));
            const n = base64.decode(buf.items.ptr[0..buf.cap], body) catch continue;
            if (try self.add_der(buf.items.ptr[0..n])) added += 1;
        }
        return added;
    }

    // 系统的根证书；一个都没有是 no_roots
    pub fn system(a: mem.Allocator) Error!RootStore {
        var self = RootStore.init(a);
        errdefer self.deinit();
        if (builtin.os == .windows) {
            try self.add_windows();
        } else {
            // 各发行版的 CA 包（同 Go 的 crypto/x509/root_linux.go）
            const paths = [_][]const u8{
                "/etc/ssl/certs/ca-certificates.crt", // Debian / Ubuntu / Gentoo / Arch
                "/etc/pki/tls/certs/ca-bundle.crt", // Fedora / RHEL
                "/etc/ssl/ca-bundle.pem", // OpenSUSE
                "/etc/pki/tls/cacert.pem", // OpenELEC
                "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", // CentOS / RHEL 7
                "/etc/ssl/cert.pem", // Alpine
            };
            for (paths) |p| {
                const pem = io.read_file(io.blocking(), a, p) catch continue;
                defer mem.free(a, pem);
                _ = try self.add_pem(pem);
                if (self.certs.items.len > 0) break;
            }
        }
        if (self.certs.items.len == 0) return error.no_roots;
        return self;
    }

    fn add_windows(self: *RootStore) mem.Error!void {
        const name = [_]u16{ 'R', 'O', 'O', 'T', 0 };
        const store = CertOpenSystemStoreW(0, &name) orelse return;
        defer _ = CertCloseStore(store, 0);
        var ctx: ?*const CertContext = null;
        while (true) {
            ctx = CertEnumCertificatesInStore(store, ctx);
            const c = ctx orelse break;
            if (c.encoding & 1 == 0) continue; // X509_ASN_ENCODING
            _ = try self.add_der(c.encoded[0..c.len]);
        }
    }
};

const CertContext = struct { // CERT_CONTEXT
    encoding: u32,
    encoded: [*]const u8,
    len: u32,
    info: ?*anyopaque,
    store: ?*anyopaque,
};

extern fn CertOpenSystemStoreW(prov: usize, name: [*]const u16) ?*anyopaque;
extern fn CertEnumCertificatesInStore(store: *anyopaque, prev: ?*const CertContext) ?*const CertContext;
extern fn CertCloseStore(store: *anyopaque, flags: u32) i32;

import std.core.testing;

test "系统的根证书：读得到、解析得了的有几十个以上" {
    var store = try RootStore.system(testing.allocator());
    defer store.deinit();
    try #expect(store.certs.items.len >= 20);
}
