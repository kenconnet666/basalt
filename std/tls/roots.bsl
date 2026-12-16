//*
信任的根证书：系统的（Windows 的“受信任的根证书颁发机构”存储，Linux 发行版的 CA 包），或者自己给的 PEM / DER。
解析不了的证书跳过（老的根里有 x509 不认的写法）。证书的字节各自拷一份，解析出来的切片指着它们。

    var store = try tls.RootStore.system(a);
    // 用完后调用 store.deinit()，提前返回也要释放。
    const roots = store.roots();

Windows 只读本机存储里现有的根：系统按需从 Windows Update 补根证书，没访问过的 CA 可能还不在里面（Go、rustls 用系统的验证接口绕开它，
这里还没做；缺了的可以 add_pem 自己加）。
*//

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
        return .{ .a };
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
        const copy = mem.dupe(self.a, u8, der) catch |err| return err;
        const cert = x509.Certificate.parse(copy) catch {
            mem.free(self.a, copy);
            return false;
        };
        self.blobs.push(self.a, copy) catch |err| return err;
        self.certs.push(self.a, cert) catch |err| return err;
        return true;
    }

    // PEM 里的每个 CERTIFICATE；返回加了几个
    pub fn add_pem(self: *RootStore, pem: []const u8) mem.Error!usize {
        const begin = "-----BEGIN CERTIFICATE-----";
        const end = "-----END CERTIFICATE-----";
        var rest = pem;
        var added: usize = 0;
        var buf: List(u8) = .{};
        const outcome: mem.Error!usize = finish: {
            while (rest.index_of(begin)) |b| {
                const body_start = b + begin.len;
                const e = rest[body_start..].index_of(end) orelse break;
                const body = rest[body_start .. body_start + e];
                rest = rest[body_start + e + end.len ..];
                buf.ensure_capacity(self.a, base64.max_decoded_len(body.len)) catch |err| break :finish err;
                const n = base64.decode(buf.items.ptr[0..buf.cap], body) catch continue;
                if (self.add_der(buf.items.ptr[0..n]) catch |err| break :finish err) added += 1;
            }
            break :finish added;
        };
        buf.deinit(self.a);
        return outcome;
    }

    // 系统的根证书；一个都没有是 no_roots
    pub fn system(a: mem.Allocator) Error!RootStore {
        var self = RootStore.init(a);
        const outcome: Error!RootStore = finish: {
            add_system(&self) catch |err| break :finish err; // 按系统：roots_system.windows.bsl（证书库）、roots_system.bsl（各发行版的 PEM 包）
            if (self.certs.items.len == 0) break :finish error.no_roots;
            break :finish self;
        };
        if (outcome) |_| {} else |_| { self.deinit(); }
        return outcome;
    }
};

import std.core.testing;

test "系统的根证书：读得到、解析得了的有几十个以上" {
    var store = RootStore.system(testing.allocator()) catch |err| return err;
    #expect(store.certs.items.len >= 20) catch |err| { store.deinit(); return err; };
    store.deinit();
}
