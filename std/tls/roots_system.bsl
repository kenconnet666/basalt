// 系统的根证书：Windows 以外读系统的 CA 包（roots.bsl 的 RootStore.system 调；Windows 的在 roots_system.windows.bsl）

import std.io;
import std.core.mem;

pub fn add_system(roots: *RootStore) mem.Error!void {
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
        const pem = io.read_file(io.blocking(), roots.a, p) catch continue;
        _ = roots.add_pem(pem) catch |err| { mem.free(roots.a, pem); return err; };
        if (roots.certs.items.len > 0) { mem.free(roots.a, pem); break; };
        mem.free(roots.a, pem);
    }
}
