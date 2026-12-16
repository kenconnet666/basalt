"""std.tls 的客户端和 OpenSSL（Python 的 ssl）的服务器对照（不进 CI，改了 std.tls 以后手动跑；要 pip install cryptography）：
本机起 TLS 1.3 的服务器，换证书的种类（RSA、P-256、P-384、Ed25519）、链（带中间证书）、组（只给 P-256、只给 P-384 逼出
HelloRetryRequest）、要客户端证书；还有主机名不对、过期、不信任的 CA 要报错。只到 TLS 1.2 的服务器：六个套件、几种证书和组、
不给扩展主密钥。OpenSSL 的客户端反过来连我们的服务器。最后可选连几个真的网站（--internet，有只到 1.2 的）。

    python tools/tls_check.py [--internet]
"""
import argparse
import datetime
import ipaddress
import os
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, ed25519, rsa
from cryptography.x509.oid import NameOID

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, '..'))
BASALT = os.path.join(ROOT, 'build', 'win-debug' if os.name == 'nt' else 'linux-debug', 'basalt' + ('.exe' if os.name == 'nt' else ''))

# 对照程序：tls_probe 端口 主机名 根证书的 PEM（"system" 是系统的）→ 发一行、读回的打出来；出错打出错误名和证书的原因
PROGRAM = r'''
import std.io;
import std.core.mem;
import std.core.fmt;
import std.io.process;
import std.tls;

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    const fs = io.blocking();
    var args = process.args(a) catch |err| return err;
    const result = run(a, fs, &args);
    args.deinit(a);
    return result;
}

fn run(a: mem.Allocator, fs: io.Io, args: *process.Args) anyerror!void {
    if (args.list[1] == "serve") return serve(a, fs, args.list[2], args.list[3]);
    var port: u16 = 0;
    for (args.list[1]) |d| port = port * 10 + (d - '0');
    const host = args.list[2];
    var store = if (args.list[3] == "system") tls.RootStore.system(a) catch |err| return err else tls.RootStore.init(a);
    const result = request(a, fs, &store, args.list, host, port);
    store.deinit();
    return result;
}

fn request(a: mem.Allocator, fs: io.Io, store: *tls.RootStore, args: [][]const u8, host: []const u8, port: u16) anyerror!void {
    if (args[3] != "system") {
        const pem = io.read_file(fs, a, args[3]) catch |err| return err;
        const added = store.add_pem(pem);
        mem.free(a, pem);
        _ = added catch |err| return err;
    }
    const roots = store.roots();
    const addrs = io.lookup(fs, a, args[4], port) catch |err| return err;
    const socket = io.TcpStream.connect(fs, addrs[0]);
    mem.free(a, addrs);
    const s = socket catch |err| return err;
    const result = exchange(a, fs, s, &roots, host);
    s.close(fs);
    return result;
}

fn exchange(a: mem.Allocator, fs: io.Io, s: io.TcpStream, roots: *const tls.x509.Roots, host: []const u8) anyerror!void {
    var conn = io.stream(s, fs);
    var diag = tls.Diagnostics{};
    var t = tls.Conn.connect(a, conn.reader(), conn.writer(), .{ .host, .roots, .alpn = &.{"http/1.1"}, .diagnostics = &diag }) catch |e| {
        const why = if (diag.cert_failure) |c| #error_name(c) else "";
        if (diag.alert) |al| {
            io.println($"error {#error_name(e)} {why} alert {al}");
        } else {
            io.println($"error {#error_name(e)} {why}");
        }
        return;
    };
    const failure: ?anyerror = finish: {
        var req: [256]u8 = undefined;
        const line = fmt.buf_print(&req, $"GET / HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n") catch |err| break :finish err;
        t.writer().write(line) catch |err| break :finish err;
        var buf: [65536]u8 = undefined;
        var got: usize = 0;
        while (got < buf.len) {
            const n = t.reader().read(buf[got..]) catch break;
            if (n == 0) break;
            got += n;
        }
        var first = buf[0..got];
        if (first.index_of("\r")) |i| first = first[0..i];
        const ver = if (t.version() == 0x0303) "1.2" else "1.3";
        io.println($"ok v{ver} alpn={t.alpn()} {first}");
        break :finish null;
    };
    t.deinit();
    if (failure) |err| return err;
}

// 服务器：证书（DER）和私钥（PEM），接一个连接、回一个 HTTP 的响应
fn serve(a: mem.Allocator, fs: io.Io, cert_path: []const u8, key_path: []const u8) anyerror!void {
    const cert = io.read_file(fs, a, cert_path) catch |err| return err;
    const pem = io.read_file(fs, a, key_path) catch |err| return err;
    const key = tls.ServerKey.from_pem(pem) catch |err| return err;
    const l = io.TcpListener.listen(fs, io.Address.localhost(0)) catch |err| return err;
    const accepted: anyerror!io.TcpStream = finish: {
        const port = l.port() catch |err| break :finish err;
        io.println($"port {port}");
        io.stdout().flush() catch |err| break :finish err;
        break :finish l.accept(fs);
    };
    l.close(fs);
    const s = accepted catch |err| return err;
    const result = respond(a, fs, s, cert, key);
    s.close(fs);
    return result;
}

fn respond(a: mem.Allocator, fs: io.Io, s: io.TcpStream, cert: []const u8, key: tls.ServerKey) anyerror!void {
    var conn = io.stream(s, fs);
    const chain = [1][]const u8{cert};
    var diag = tls.Diagnostics{};
    var t = tls.Conn.accept(a, conn.reader(), conn.writer(), .{ .cert_chain = &chain, .key, .alpn = &.{"http/1.1"}, .diagnostics = &diag }) catch |e| {
        io.println($"server error {#error_name(e)} alert {diag.alert orelse 0}");
        return;
    };
    const failure: ?anyerror = finish: {
        var buf: [4096]u8 = undefined;
        var got: usize = 0;
        while (buf[0..got].index_of( "\r\n\r\n") == null) {
            const n = t.read(buf[got..]) catch |err| break :finish err;
            if (n == 0) break;
            got += n;
        }
        t.write("HTTP/1.1 200 OK\r\nContent-Length: 16\r\nConnection: close\r\n\r\nserved by basalt") catch |err| break :finish err;
        t.close();
        io.println("server ok");
        break :finish null;
    };
    t.deinit();
    if (failure) |err| return err;
}
'''


def make_key(kind):
    if kind == 'rsa':
        return rsa.generate_private_key(65537, 2048)
    if kind == 'p256':
        return ec.generate_private_key(ec.SECP256R1())
    if kind == 'p384':
        return ec.generate_private_key(ec.SECP384R1())
    return ed25519.Ed25519PrivateKey.generate()


def sign_hash(key):
    return None if isinstance(key, ed25519.Ed25519PrivateKey) else hashes.SHA256()


def make_cert(subject, key, issuer_name, issuer_key, ca, sans=None, days=(-1, 30), path_len=None):
    now = datetime.datetime.now(datetime.timezone.utc)
    b = (x509.CertificateBuilder().subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, subject)]))
         .issuer_name(issuer_name).public_key(key.public_key()).serial_number(x509.random_serial_number())
         .not_valid_before(now + datetime.timedelta(days=days[0])).not_valid_after(now + datetime.timedelta(days=days[1])))
    if ca:
        b = b.add_extension(x509.BasicConstraints(ca=True, path_length=path_len), critical=True)
        b = b.add_extension(x509.KeyUsage(digital_signature=False, content_commitment=False, key_encipherment=False, data_encipherment=False,
                                          key_agreement=False, key_cert_sign=True, crl_sign=True, encipher_only=False, decipher_only=False), critical=True)
    if sans:
        b = b.add_extension(x509.SubjectAlternativeName(sans), critical=False)
    return b.sign(issuer_key, sign_hash(issuer_key))


def pem(cert):
    return cert.public_bytes(serialization.Encoding.PEM)


def key_pem(key):
    return key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption())


def serve_once(ctx, ready, port_box):
    srv = socket.socket()
    srv.bind(('127.0.0.1', 0))
    srv.listen(1)
    port_box.append(srv.getsockname()[1])
    ready.set()
    srv.settimeout(20)
    try:
        conn, _ = srv.accept()
        conn.settimeout(20)
        try:
            with ctx.wrap_socket(conn, server_side=True) as t:
                data = b''
                while b'\r\n\r\n' not in data:
                    chunk = t.recv(4096)
                    if not chunk:
                        break
                    data += chunk
                body = b'served by ' + t.version().encode() + b' ' + t.cipher()[0].encode()
                t.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n' % len(body) + body)
        except Exception as e:
            print('    server side:', e)
    except Exception:
        pass
    srv.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--internet', action='store_true')
    args = ap.parse_args()
    tmp = tempfile.mkdtemp(prefix='basalt-tls-')
    try:
        prog = os.path.join(tmp, 'prog')
        os.makedirs(prog)
        with open(os.path.join(prog, 'main.bsl'), 'w', encoding='utf-8') as f:
            f.write(PROGRAM)
        with open(os.path.join(prog, 'package.jsonc'), 'w', encoding='utf-8') as f:
            f.write('{ "name": "tls_check", "deps": { "std.tls": { "path": "%s" } } }\n' % os.path.join(ROOT, 'std', 'tls').replace('\\', '/'))
        exe = os.path.join(tmp, 'probe' + ('.exe' if os.name == 'nt' else ''))
        r = subprocess.run([BASALT, 'build', os.path.join(prog, 'main.bsl'), '--release', '-o', exe], capture_output=True, text=True)
        if r.returncode:
            print(r.stdout, r.stderr)
            sys.exit(1)
        ca_key = make_key('p256')
        ca_name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, 'basalt test CA')])
        ca = make_cert('basalt test CA', ca_key, ca_name, ca_key, True)
        ca_file = os.path.join(tmp, 'ca.pem')
        with open(ca_file, 'wb') as f:
            f.write(pem(ca))
        other_key = make_key('p256')
        other_ca = make_cert('other CA', other_key, x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, 'other CA')]), other_key, True)
        other_file = os.path.join(tmp, 'other.pem')
        with open(other_file, 'wb') as f:
            f.write(pem(other_ca))
        sans = [x509.DNSName('localhost'), x509.IPAddress(ipaddress.ip_address('127.0.0.1'))]

        def case(name, leaf_kind='p256', host='localhost', roots=ca_file, groups=None, intermediate=False, days=(-1, 30),
                 client_cert=False, ca_kind=None, expect='ok v1.3', tls12=None, no_ems=False):
            issuer_key, issuer_name = ca_key, ca_name
            chain = []
            if intermediate:
                ik = make_key(ca_kind or 'rsa')
                inter = make_cert('basalt intermediate', ik, ca_name, ca_key, True, path_len=0)
                chain.append(inter)
                issuer_key, issuer_name = ik, inter.subject
            leaf_key = make_key(leaf_kind)
            leaf = make_cert('localhost', leaf_key, issuer_name, issuer_key, False, sans, days)
            cert_file = os.path.join(tmp, name + '.pem')
            key_file = os.path.join(tmp, name + '.key')
            with open(cert_file, 'wb') as f:
                f.write(pem(leaf) + b''.join(pem(c) for c in chain))
            with open(key_file, 'wb') as f:
                f.write(key_pem(leaf_key))
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            if tls12:
                # 只到 1.2、只给一个套件（OpenSSL 的名字）
                ctx.minimum_version = ctx.maximum_version = ssl.TLSVersion.TLSv1_2
                ctx.set_ciphers(tls12)
                if no_ems:
                    ctx.options |= 0x1  # SSL_OP_NO_EXTENDED_MASTER_SECRET（OpenSSL 3）
                if expect == 'ok v1.3':
                    expect = 'ok v1.2'
            else:
                ctx.minimum_version = ssl.TLSVersion.TLSv1_3
            ctx.load_cert_chain(cert_file, key_file)
            ctx.set_alpn_protocols(['http/1.1'])
            if groups:
                ctx.set_ecdh_curve(groups)
            if client_cert:
                ctx.verify_mode = ssl.CERT_OPTIONAL
                ctx.load_verify_locations(ca_file)
            ready, port_box = threading.Event(), []
            th = threading.Thread(target=serve_once, args=(ctx, ready, port_box), daemon=True)
            th.start()
            ready.wait()
            out = subprocess.run([exe, str(port_box[0]), host, roots, '127.0.0.1'], capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=60)
            th.join(timeout=30)
            got = (out.stdout.strip() or out.stderr.strip()[-300:])
            good = got.startswith(expect)
            print(('ok   ' if good else 'FAIL ') + f'{name}: {got}')
            return good

        results = [
            case('p256 leaf'),
            case('rsa leaf', 'rsa'),
            case('p384 leaf', 'p384'),
            case('ed25519 leaf', 'ed25519'),
            case('intermediate (rsa)', 'p256', intermediate=True),
            case('intermediate (p384)', 'rsa', intermediate=True, ca_kind='p384'),
            case('group p256 only', groups='prime256v1'),
            case('group p384 only (HelloRetryRequest)', groups='secp384r1'),
            case('ip address', host='127.0.0.1'),
            case('server asks for a client certificate (optional)', client_cert=True),
            case('wrong hostname', host='example.com', expect='error bad_certificate'),
            case('expired', days=(-30, -1), expect='error bad_certificate'),
            case('untrusted ca', roots=other_file, expect='error bad_certificate'),
            case('1.2 ECDHE-ECDSA-AES128-GCM-SHA256', tls12='ECDHE-ECDSA-AES128-GCM-SHA256'),
            case('1.2 ECDHE-ECDSA-AES256-GCM-SHA384', tls12='ECDHE-ECDSA-AES256-GCM-SHA384'),
            case('1.2 ECDHE-ECDSA-CHACHA20-POLY1305', tls12='ECDHE-ECDSA-CHACHA20-POLY1305'),
            case('1.2 ECDHE-RSA-AES128-GCM-SHA256', 'rsa', tls12='ECDHE-RSA-AES128-GCM-SHA256'),
            case('1.2 ECDHE-RSA-AES256-GCM-SHA384', 'rsa', tls12='ECDHE-RSA-AES256-GCM-SHA384'),
            case('1.2 ECDHE-RSA-CHACHA20-POLY1305', 'rsa', tls12='ECDHE-RSA-CHACHA20-POLY1305'),
            case('1.2 p384 leaf, group p384', 'p384', groups='secp384r1', tls12='ECDHE-ECDSA-AES256-GCM-SHA384'),
            case('1.2 ed25519 leaf', 'ed25519', tls12='ECDHE-ECDSA-AES128-GCM-SHA256'),
            case('1.2 group p256', groups='prime256v1', tls12='ECDHE-ECDSA-AES128-GCM-SHA256'),
            case('1.2 no extended master secret', 'rsa', tls12='ECDHE-RSA-AES128-GCM-SHA256', no_ems=True),
            case('1.2 server asks for a client certificate', client_cert=True, tls12='ECDHE-ECDSA-AES128-GCM-SHA256'),
            case('1.2 intermediate (rsa)', intermediate=True, tls12='ECDHE-ECDSA-AES128-GCM-SHA256'),
            case('1.2 only CBC suites', tls12='ECDHE-ECDSA-AES128-SHA256', expect='error'),
        ]
        # OpenSSL 的客户端连我们的服务器：三种私钥、三种密钥交换的组
        def server_case(name, kind, curve=None, tls12=None, expect='ok'):
            k = make_key(kind)
            n = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, 'localhost')])
            cert = make_cert('localhost', k, n, k, False, sans)
            cert_file = os.path.join(tmp, f's_{kind}.der')
            key_file = os.path.join(tmp, f's_{kind}.key')
            pem_file = os.path.join(tmp, f's_{kind}.pem')
            with open(cert_file, 'wb') as f:
                f.write(cert.public_bytes(serialization.Encoding.DER))
            with open(pem_file, 'wb') as f:
                f.write(pem(cert))
            with open(key_file, 'wb') as f:
                f.write(key_pem(k))
            p = subprocess.Popen([exe, 'serve', cert_file, key_file], stdout=subprocess.PIPE, text=True, encoding='utf-8', errors='replace')
            port = int(p.stdout.readline().split()[1])
            ctx = ssl.create_default_context(cafile=pem_file)
            if tls12:
                # 只到 1.2 的客户端（我们的服务器说 1.3：随机数里有降级的标记，只说 1.2 的客户端不管它）
                ctx.minimum_version = ctx.maximum_version = ssl.TLSVersion.TLSv1_2
                if tls12 != 'any':
                    ctx.set_ciphers(tls12)
            else:
                ctx.minimum_version = ssl.TLSVersion.TLSv1_3
            ctx.set_alpn_protocols(['http/1.1'])
            if curve:
                ctx.set_ecdh_curve(curve)
            got = ''
            try:
                with socket.create_connection(('127.0.0.1', port), timeout=20) as raw:
                    with ctx.wrap_socket(raw, server_hostname='localhost') as t:
                        t.sendall(b'GET / HTTP/1.1\r\nHost: localhost\r\n\r\n')
                        data = b''
                        while True:
                            chunk = t.recv(4096)
                            if not chunk:
                                break
                            data += chunk
                        got = f'{t.version()} {t.cipher()[0]} alpn={t.selected_alpn_protocol()} ' + data.decode(errors='replace').split('\r\n')[-1]
            except Exception as e:
                got = f'client error {e}'
            out = p.communicate(timeout=30)[0]
            if expect == 'fail':
                good = got.startswith('client error') and 'server error' in out
            else:
                good = got.endswith('served by basalt') and 'server ok' in out
            print(('ok   ' if good else 'FAIL ') + f'server {name}: {got} | {out.strip()}')
            return good

        results += [
            server_case('p256 key', 'p256'),
            server_case('p384 key', 'p384'),
            server_case('ed25519 key', 'ed25519'),
            server_case('rsa key', 'rsa'),
            server_case('p256 key, P-256 share', 'p256', 'prime256v1'),
            server_case('p256 key, P-384 share', 'p256', 'secp384r1'),
            server_case('1.2 p256 key', 'p256', tls12='any'),
            server_case('1.2 p384 key', 'p384', tls12='any'),
            server_case('1.2 ed25519 key', 'ed25519', tls12='any'),
            server_case('1.2 rsa key', 'rsa', tls12='any'),
            server_case('1.2 rsa key, AES-256', 'rsa', tls12='ECDHE-RSA-AES256-GCM-SHA384'),
            server_case('1.2 p256 key, ChaCha20', 'p256', tls12='ECDHE-ECDSA-CHACHA20-POLY1305'),
            # 1.2 里客户端的组也管证书的曲线：P-256 的证书、客户端只认 P-384，谈不成
            server_case('1.2 p256 key, client only knows P-384', 'p256', 'secp384r1', tls12='any', expect='fail'),
            server_case('1.2 p384 key, group P-384', 'p384', 'secp384r1', tls12='any'),
            server_case('1.2 rsa key, group P-256', 'rsa', 'prime256v1', tls12='any'),
        ]
        if args.internet:
            # example.com 的根不在这台 Windows 本机的存储里（系统按需下载），OpenSSL 一样报找不到签发人：不放进来
            # tls-v1-2.badssl.com:1012 只说 TLS 1.2
            for host, port in (('www.google.com', 443), ('github.com', 443), ('www.cloudflare.com', 443), ('letsencrypt.org', 443),
                               ('www.rust-lang.org', 443), ('tls-v1-2.badssl.com', 1012)):
                out = subprocess.run([exe, str(port), host, 'system', host], capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=60)
                got = out.stdout.strip() or out.stderr.strip()[-300:]
                good = got.startswith('ok')
                results.append(good)
                print(('ok   ' if good else 'FAIL ') + f'{host}: {got[:120]}')
        print(f'{sum(results)} / {len(results)} passed')
        sys.exit(0 if all(results) else 1)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == '__main__':
    main()
