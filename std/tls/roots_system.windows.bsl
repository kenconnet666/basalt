// 系统的根证书：Windows 的证书库 ROOT（roots.bsl 的 RootStore.system 调；别的系统的在 roots_system.bsl）

pub fn add_system(roots: *RootStore) !void {
    const name = [_]u16{ 'R', 'O', 'O', 'T', 0 };
    const store = CertOpenSystemStoreW(0, &name);
    if (store == null) return;
    var ctx: ?*const CertContext = null;
    while (true) {
        ctx = CertEnumCertificatesInStore(store, ctx);
        const c = ctx;
        if (c == null) break;
        if (c.encoding & 1 == 0) continue; // X509_ASN_ENCODING
        _ = roots.add_der(c.encoded[0..c.len]) catch |err| { _ = CertCloseStore(store, 0); return err; };
    }
    _ = CertCloseStore(store, 0);
}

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
