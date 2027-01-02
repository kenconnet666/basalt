"""std.crypto 和 Python 的 cryptography（底下是 OpenSSL）对照（不进 CI，改了 std.crypto 发版前的预检会跑）：
随机的长度、密钥、消息，SHA-2、HMAC、HKDF、ChaCha20-Poly1305、AES-GCM、X25519、Ed25519 的签名和验签（改过的签名要验不过）逐个比。

    uv run --no-project --with cryptography python tools/check/crypto.py [--cases 3000] [--seed 1] [--basalt 编译器]

--target i686-linux（经 WSL 跑）走没有 AES 指令的那条路。
"""
import argparse
import hashlib
import os
import random
import shutil
import subprocess
import sys
import tempfile

from cryptography.hazmat.primitives import hashes, hmac, serialization
from cryptography.hazmat.primitives.asymmetric import ec, padding, rsa
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM, ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, '..', '..'))
BASALT = os.path.join(ROOT, 'build', 'win-debug' if os.name == 'nt' else 'linux-debug', 'basalt' + ('.exe' if os.name == 'nt' else ''))

# 一行一个用例：“名字 运算 十六进制的参数……”，打出“名字 十六进制的结果”
PROGRAM = r'''
import std.core.collections.{List};
import std.core.hex;
import std.core.mem;
import std.crypto;
import std.io;
import std.io.process;

fn arr(comptime N: usize, s: []const u8) [N]u8 {
    var out: [N]u8 = undefined;
    mem.copy(&out, s[0..N]);
    return out;
}

fn hashed(H: type, out: *List(u8), data: []const u8) void { out.append_slice(&H.hash(data)); }

fn sealed(C: type, comptime key: usize, a: mem.Allocator, out: *List(u8), parts: []const []u8) void {
    const pt = parts[3];
    const ct = mem.alloc(a, u8, pt.len);
    var tag: [16]u8 = undefined;
    C.encrypt(ct, &tag, pt, parts[2], arr(12, parts[1]), arr(key, parts[0]));
    out.append_slice(ct);
    out.append_slice(&tag);
}

// 加密，再解回来：解得不对的多放一个字节，对拍就看得出
fn chained(C: type, comptime key: usize, a: mem.Allocator, out: *List(u8), parts: []const []u8) void {
    const ct = mem.alloc(a, u8, C.padded_len(parts[2].len));
    C.encrypt(ct, parts[2], arr(16, parts[1]), arr(key, parts[0]));
    out.append_slice(ct);
    const back = C.decrypt(ct, ct, arr(16, parts[1]), arr(key, parts[0])) catch "";
    if (!back.eql(parts[2])) out.push(0);
}

// 分两段做
fn counted(C: type, comptime key: usize, a: mem.Allocator, out: *List(u8), parts: []const []u8) void {
    const ct = mem.alloc(a, u8, parts[2].len);
    var s = C.init(arr(key, parts[0]), arr(16, parts[1]));
    const some = ct.len / 3;
    s.xor(ct[0..some], parts[2][0..some]);
    s.xor(ct[some..], parts[2][some..]);
    out.append_slice(ct);
}

fn signed(P: type, parts: []const []u8) !bool {
    const sig = P.Signature.from_der(parts[2]) catch return false;
    P.verify(parts[1], sig, try P.PublicKey.from_sec1(parts[0])) catch return false;
    return true;
}

fn rsa(op: []const u8, parts: []const []u8) !void {
    const pk = try crypto.RsaPublicKey.from_pkcs1_der(parts[0]);
    const d = parts[1];
    const sig = parts[2];
    if (op == "rsa15_256") return crypto.verify_pkcs1v15(crypto.Sha256, sig, d, &pk);
    if (op == "rsa15_384") return crypto.verify_pkcs1v15(crypto.Sha384, sig, d, &pk);
    if (op == "rsa15_512") return crypto.verify_pkcs1v15(crypto.Sha512, sig, d, &pk);
    if (op == "rsapss_256") return crypto.verify_pss(crypto.Sha256, sig, d, &pk);
    if (op == "rsapss_384") return crypto.verify_pss(crypto.Sha384, sig, d, &pk);
    return crypto.verify_pss(crypto.Sha512, sig, d, &pk);
}

fn answer(a: mem.Allocator, out: *List(u8), op: []const u8, parts: []const []u8) !void {
    if (op == "sha256") hashed(crypto.Sha256, out, parts[0])
    else if (op == "sha384") hashed(crypto.Sha384, out, parts[0])
    else if (op == "sha512") hashed(crypto.Sha512, out, parts[0])
    else if (op == "hmac256") out.append_slice(&crypto.Hmac(crypto.Sha256).mac(parts[0], parts[1]))
    else if (op == "hkdf256") {
        const K = crypto.Hkdf(crypto.Sha256);
        const okm = mem.alloc(a, u8, parts[3][0]);
        K.expand(okm, parts[2], K.extract(parts[0], parts[1]));
        out.append_slice(okm);
    } else if (op == "chacha") sealed(crypto.ChaCha20Poly1305, 32, a, out, parts)
    else if (op == "aes128") sealed(crypto.Aes128Gcm, 16, a, out, parts)
    else if (op == "aes256") sealed(crypto.Aes256Gcm, 32, a, out, parts)
    else if (op == "x25519") {
        const sh = crypto.X25519.shared(arr(32, parts[0]), arr(32, parts[1])) catch return;
        out.append_slice(&sh);
    } else if (op == "ed25519") {
        const kp = crypto.Ed25519.KeyPair.from_seed(arr(32, parts[0]));
        out.append_slice(&kp.public_key);
        out.append_slice(&kp.sign(parts[1]));
    } else if (op == "cbc128") chained(crypto.Aes128Cbc, 16, a, out, parts)
    else if (op == "cbc256") chained(crypto.Aes256Cbc, 32, a, out, parts)
    else if (op == "ctr128") counted(crypto.Aes128Ctr, 16, a, out, parts)
    else if (op == "ctr256") counted(crypto.Aes256Ctr, 32, a, out, parts)
    else if (op == "ecdh256") out.append_slice(&(try crypto.P256.ecdh(arr(32, parts[0]), try crypto.P256.PublicKey.from_sec1(parts[1]))))
    else if (op == "ecdh384") out.append_slice(&(try crypto.P384.ecdh(arr(48, parts[0]), try crypto.P384.PublicKey.from_sec1(parts[1]))))
    else if (op == "ecdsa256") out.push(try signed(crypto.P256, parts) as u8)
    else if (op == "ecdsa384") out.push(try signed(crypto.P384, parts) as u8)
    else if (op.starts_with("rsa")) {
        var ok: u8 = 1;
        rsa(op, parts) catch { ok = 0; };
        out.push(ok);
    } else if (op == "sha3") switch (parts[0][0]) {
        0 => hashed(crypto.sha3.Hash224, out, parts[1]),
        1 => hashed(crypto.sha3.Hash256, out, parts[1]),
        2 => hashed(crypto.sha3.Hash384, out, parts[1]),
        else => hashed(crypto.sha3.Hash512, out, parts[1])
    } else if (op == "shake") {
        const got = mem.alloc(a, u8, (parts[1][0] as usize) << 8 | parts[1][1]);
        if (parts[0][0] == 0) {
            var x = crypto.sha3.Shake128.init();
            x.update(parts[2]);
            x.squeeze(got[0..got.len / 2]); // 分两次挤
            x.squeeze(got[got.len / 2 ..]);
        } else {
            var x = crypto.sha3.Shake256.init();
            x.update(parts[2]);
            x.squeeze(got);
        }
        out.append_slice(got);
    } else if (op == "blake2b" or op == "blake2s") {
        const got = mem.alloc(a, u8, parts[1][0]);
        if (op == "blake2b") {
            var h = crypto.Blake2b.init(got.len, parts[0]);
            h.update(parts[2]);
            h.final(got);
        } else {
            var h = crypto.Blake2s.init(got.len, parts[0]);
            h.update(parts[2]);
            h.final(got);
        }
        out.append_slice(got);
    } else if (op == "ed25519v") {
        var ok: u8 = 1;
        crypto.Ed25519.verify(arr(64, parts[2]), parts[1], arr(32, parts[0])) catch { ok = 0; };
        out.push(ok);
    } else return error.unknown_op;
}

pub fn main() !void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const args = try process.args(a);
    for line in (try io.read_file(io.blocking(), a, args.list[1])).lines() {
        if (line.len == 0) continue;
        var words = line.split(" ");
        const name = words.next().!;
        const op = words.next().!;
        var parts = List([]u8).init(a);
        while (words.next()) |w| {
            const raw = mem.alloc(a, u8, if (w == "-") 0 else w.len / 2);
            if (raw.len != 0) _ = try hex.decode(raw, w);
            parts.push(raw);
        }
        var out = List(u8).init(a);
        try answer(a, &out, op, parts.items);
        io.println($"{name} {out.items:x}");
    }
}
'''


def h(b):
    return b.hex() if b else '-'


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--cases', type=int, default=3000)
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('--basalt', default=BASALT)
    ap.add_argument('--target', default='')
    args = ap.parse_args()
    rnd = random.Random(args.seed)
    raw = lambda k: k.public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    tmp = tempfile.mkdtemp(prefix='basalt-crypto-')
    try:
        prog = os.path.join(tmp, 'prog')
        os.makedirs(prog)
        with open(os.path.join(prog, 'main.bsl'), 'w', encoding='utf-8') as f:
            f.write(PROGRAM)
        with open(os.path.join(prog, 'package.jsonc'), 'w', encoding='utf-8') as f:
            f.write('{ "name": "crypto_check", "deps": { "std.crypto": { "path": "%s" } } }\n' % os.path.join(ROOT, 'std', 'crypto').replace('\\', '/'))
        exe = os.path.join(tmp, 'check' + ('.exe' if os.name == 'nt' else ''))
        r = subprocess.run([args.basalt, 'build', os.path.join(prog, 'main.bsl'), '--release', '-o', exe] + (['--target=' + args.target] if args.target else []), capture_output=True, text=True)
        if r.returncode:
            print(r.stdout, r.stderr)
            sys.exit(1)
        lines, want = [], {}
        ops = ['sha256', 'sha384', 'sha512', 'hmac256', 'hkdf256', 'chacha', 'aes128', 'aes256', 'cbc128', 'cbc256', 'ctr128', 'ctr256', 'x25519', 'ed25519', 'ed25519v',
               'ecdh256', 'ecdh384', 'ecdsa256', 'ecdsa384', 'rsa15', 'rsapss', 'sha3', 'shake', 'blake2b', 'blake2s']
        rsa_keys = [rsa.generate_private_key(65537, bits) for bits in (1024, 2048, 2048, 3072, 4096)]
        curves = {'256': (ec.SECP256R1(), 32), '384': (ec.SECP384R1(), 48)}
        hash_of = {'256': hashes.SHA256(), '384': hashes.SHA384(), '512': hashes.SHA512()}
        for i in range(args.cases):
            op = ops[i % len(ops)]
            name = f'c{i}'
            n = rnd.choice([0, 1, 15, 16, 17, 55, 56, 63, 64, 65, 111, 112, 127, 128, 129, 200, 1000, 3000])
            m = rnd.randbytes(min(n, 3000))
            if op in ('sha256', 'sha384', 'sha512'):
                hh = hashes.Hash({'sha256': hashes.SHA256(), 'sha384': hashes.SHA384(), 'sha512': hashes.SHA512()}[op])
                hh.update(m)
                want[name] = hh.finalize()
                lines.append(f'{name} {op} {h(m)}')
            elif op == 'hmac256':
                key = rnd.randbytes(rnd.choice([0, 1, 32, 64, 65, 200]))
                hm = hmac.HMAC(key, hashes.SHA256())
                hm.update(m)
                want[name] = hm.finalize()
                lines.append(f'{name} {op} {h(key)} {h(m)}')
            elif op == 'hkdf256':
                salt, ikm, info = rnd.randbytes(rnd.randint(0, 40)), rnd.randbytes(rnd.randint(1, 80)), rnd.randbytes(rnd.randint(0, 40))
                ln = rnd.randint(1, 255)
                want[name] = HKDF(hashes.SHA256(), ln, salt if salt else None, info).derive(ikm)
                lines.append(f'{name} {op} {h(salt)} {h(ikm)} {h(info)} {ln:02x}')
            elif op in ('chacha', 'aes128', 'aes256'):
                key = rnd.randbytes(16 if op == 'aes128' else 32)
                nonce, ad = rnd.randbytes(12), rnd.randbytes(rnd.choice([0, 1, 13, 16, 40]))
                aead = ChaCha20Poly1305(key) if op == 'chacha' else AESGCM(key)
                want[name] = aead.encrypt(nonce, m, ad if ad else None)
                lines.append(f'{name} {op} {h(key)} {h(nonce)} {h(ad)} {h(m)}')
            elif op[:3] in ('cbc', 'ctr'):
                key, iv = rnd.randbytes(int(op[3:]) // 8), rnd.choice([rnd.randbytes(16), b'\xff' * 15 + rnd.randbytes(1)])
                enc = Cipher(algorithms.AES(key), (modes.CBC if op[:3] == 'cbc' else modes.CTR)(iv)).encryptor()
                fill = 16 - len(m) % 16 if op[:3] == 'cbc' else 0
                want[name] = enc.update(m + bytes([fill]) * fill) + enc.finalize()
                lines.append(f'{name} {op} {h(key)} {h(iv)} {h(m)}')
            elif op == 'x25519':
                k = rnd.randbytes(32)
                pk = rnd.randbytes(32) if rnd.random() < 0.5 else raw(X25519PrivateKey.generate().public_key())
                try:
                    want[name] = X25519PrivateKey.from_private_bytes(k).exchange(X25519PublicKey.from_public_bytes(pk))
                except Exception:
                    want[name] = b''
                lines.append(f'{name} {op} {h(k)} {h(pk)}')
            elif op == 'ed25519':
                seed = rnd.randbytes(32)
                key = Ed25519PrivateKey.from_private_bytes(seed)
                want[name] = raw(key.public_key()) + key.sign(m)
                lines.append(f'{name} {op} {h(seed)} {h(m)}')
            elif op == 'sha3':
                k = rnd.randrange(4)
                want[name] = [hashlib.sha3_224, hashlib.sha3_256, hashlib.sha3_384, hashlib.sha3_512][k](m).digest()
                lines.append(f'{name} {op} {k:02x} {h(m)}')
            elif op == 'shake':
                k = rnd.randrange(2)
                n = rnd.randint(1, 600)
                want[name] = (hashlib.shake_128 if k == 0 else hashlib.shake_256)(m).digest(n)
                lines.append(f'{name} {op} {k:02x} {n:04x} {h(m)}')
            elif op in ('blake2b', 'blake2s'):
                big = op == 'blake2b'
                n = rnd.randint(1, 64 if big else 32)
                key = rnd.randbytes(rnd.choice([0, 0, 1, 16, 32] + ([64] if big else [])))
                want[name] = (hashlib.blake2b if big else hashlib.blake2s)(m, digest_size=n, key=key).digest()
                lines.append(f'{name} {op} {h(key)} {n:02x} {h(m)}')
            elif op in ('ecdh256', 'ecdh384'):
                curve, nb = curves[op[-3:]]
                a = ec.generate_private_key(curve)
                b = ec.generate_private_key(curve)
                fmt = rnd.choice([serialization.PublicFormat.UncompressedPoint, serialization.PublicFormat.CompressedPoint])
                secret = a.private_numbers().private_value.to_bytes(nb, 'big')
                peer = b.public_key().public_bytes(serialization.Encoding.X962, fmt)
                want[name] = a.exchange(ec.ECDH(), b.public_key())
                lines.append(f'{name} {op} {h(secret)} {h(peer)}')
            elif op in ('ecdsa256', 'ecdsa384'):
                curve, nb = curves[op[-3:]]
                k = ec.generate_private_key(curve)
                hh = rnd.choice(['256', '384', '512'])
                digest = hashes.Hash(hash_of[hh])
                digest.update(m)
                d = digest.finalize()
                from cryptography.hazmat.primitives.asymmetric.utils import Prehashed
                sig = bytearray(k.sign(d, ec.ECDSA(Prehashed(hash_of[hh]))))
                if rnd.random() < 0.4:
                    sig[rnd.randrange(8, len(sig))] ^= 1 << rnd.randrange(8)
                try:
                    k.public_key().verify(bytes(sig), d, ec.ECDSA(Prehashed(hash_of[hh])))
                    want[name] = b'\x01'
                except Exception:
                    want[name] = b'\x00'
                pub = k.public_key().public_bytes(serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)
                lines.append(f'{name} {op} {h(pub)} {h(d)} {h(bytes(sig))}')
            elif op in ('rsa15', 'rsapss'):
                k = rnd.choice(rsa_keys)
                hh = rnd.choice(['256', '384', '512'])
                digest = hashes.Hash(hash_of[hh])
                digest.update(m)
                d = digest.finalize()
                from cryptography.hazmat.primitives.asymmetric.utils import Prehashed
                pad = padding.PKCS1v15() if op == 'rsa15' else padding.PSS(padding.MGF1(hash_of[hh]), padding.PSS.DIGEST_LENGTH)
                if op == 'rsapss' and k.key_size == 1024 and hh == '512':
                    hh = '256'  # 1024 位放不下 SHA-512 的 PSS
                    digest = hashes.Hash(hash_of[hh])
                    digest.update(m)
                    d = digest.finalize()
                    pad = padding.PSS(padding.MGF1(hash_of[hh]), padding.PSS.DIGEST_LENGTH)
                sig = bytearray(k.sign(d, pad, Prehashed(hash_of[hh])))
                if rnd.random() < 0.4:
                    sig[rnd.randrange(len(sig))] ^= 1 << rnd.randrange(8)
                try:
                    k.public_key().verify(bytes(sig), d, pad, Prehashed(hash_of[hh]))
                    want[name] = b'\x01'
                except Exception:
                    want[name] = b'\x00'
                der = k.public_key().public_bytes(serialization.Encoding.DER, serialization.PublicFormat.PKCS1)
                lines.append(f'{name} {op}_{hh} {h(der)} {h(d)} {h(bytes(sig))}')
            else:
                key = Ed25519PrivateKey.from_private_bytes(rnd.randbytes(32))
                pub, sig = raw(key.public_key()), bytearray(key.sign(m))
                if rnd.random() < 0.5:
                    sig[rnd.randrange(64)] ^= 1 << rnd.randrange(8)
                try:
                    Ed25519PublicKey.from_public_bytes(pub).verify(bytes(sig), m)
                    want[name] = b'\x01'
                except Exception:
                    want[name] = b'\x00'
                lines.append(f'{name} {op} {h(pub)} {h(m)} {h(bytes(sig))}')
        listf = os.path.join(tmp, 'cases.txt')
        with open(listf, 'w', newline='\n') as f:
            f.write('\n'.join(lines) + '\n')
        runner = [sys.executable, os.path.join(ROOT, 'tools', 'dev', 'in_wsl.py')] if args.target and os.name == 'nt' else []
        r = subprocess.run(runner + [exe, os.path.basename(listf)], cwd=tmp, capture_output=True, text=True, encoding='utf-8')
        if r.returncode:
            print(r.stdout[-2000:], r.stderr[-4000:])
            sys.exit(1)
        bad = 0
        count = {}
        for line in r.stdout.splitlines():
            parts = line.split(' ')
            name, got = parts[0], bytes.fromhex(parts[1]) if len(parts) > 1 else b''
            op = lines[int(name[1:])].split(' ')[1].split('_')[0]
            count[op] = count.get(op, 0) + 1
            if got != want[name]:
                bad += 1
                if bad <= 10:
                    print(f'{name} {op}: basalt {got.hex()[:80]}, cryptography {want[name].hex()[:80]}')
        print(f'{len(r.stdout.splitlines())} cases {count}: {bad} mismatches')
        sys.exit(1 if bad else 0)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == '__main__':
    main()
