"""std.crypto 和 Python 的 cryptography（底下是 OpenSSL）对照（不进 CI，改了 std.crypto 以后手动跑；要 pip install cryptography）：
随机的长度、密钥、消息，SHA-2、HMAC、HKDF、ChaCha20-Poly1305、AES-GCM、X25519、Ed25519 的签名和验签（改过的签名要验不过）逐个比。

    python tools/crypto_check.py [--cases 3000] [--seed 1]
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
from cryptography.hazmat.primitives.ciphers.aead import AESGCM, ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, '..'))
BASALT = os.path.join(ROOT, 'build', 'win-debug' if os.name == 'nt' else 'linux-debug', 'basalt' + ('.exe' if os.name == 'nt' else ''))

# 一行一个用例：“名字 运算 十六进制的参数……”，打出“名字 十六进制的结果”
PROGRAM = r'''
import std.io;
import std.core.mem;
import std.io.process;
import std.crypto;

fn unhex(a: mem.Allocator, s: []const u8) anyerror![]u8 {
    const out = mem.alloc(a, u8, s.len / 2) catch |err| return err;
    for i in [0..out.len) { out[i] = nibble(s[2 * i]) << 4 | nibble(s[2 * i + 1]); }
    return out;
}

fn nibble(c: u8) u8 {
    return if (c <= '9') c - '0' else c - 'a' + 10;
}

fn arr(comptime N: usize, s: []const u8) [N]u8 {
    var out: [N]u8 = undefined;
    for i in [0..N) { out[i] = s[i]; }
    return out;
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var args = process.args(a) catch |err| return err;
    const result = run(a, args.list[1]);
    args.deinit(a);
    return result;
}

fn run(a: mem.Allocator, path: []const u8) anyerror!void {
    const list = io.read_file(io.blocking(), a, path) catch |err| return err;
    var start: usize = 0;
    var out: [8192]u8 = undefined;
    for ch, li in list, [0..) {
        if (ch != '\n') continue;
        const line = list[start..li];
        start = li + 1;
        var parts: [8][]u8 = undefined;
        var np: usize = 0;
        var s: usize = 0;
        var name: []const u8 = "";
        var op: []const u8 = "";
        for j in [0..line.len + 1) {
            if (j == line.len or line[j] == ' ') {
                const w = line[s..j];
                if (name.len == 0) name = w else if (op.len == 0) op = w else {
                    parts[np] = unhex(a, if (w == "-") "" else w) catch |err| return err;
                    np += 1;
                }
                s = j + 1;
            }
        }
        var res: []const u8 = "";
        if (op == "sha256") {
            const d = crypto.Sha256.hash(parts[0]);
            mem.copy(out[0..32], &d);
            res = out[0..32];
        } else if (op == "sha384") {
            const d = crypto.Sha384.hash(parts[0]);
            mem.copy(out[0..48], &d);
            res = out[0..48];
        } else if (op == "sha512") {
            const d = crypto.Sha512.hash(parts[0]);
            mem.copy(out[0..64], &d);
            res = out[0..64];
        } else if (op == "hmac256") {
            var m: [32]u8 = undefined;
            crypto.Hmac(crypto.Sha256).create(&m, parts[1], parts[0]);
            mem.copy(out[0..32], &m);
            res = out[0..32];
        } else if (op == "hkdf256") {
            const prk = crypto.Hkdf(crypto.Sha256).extract(parts[0], parts[1]);
            const n = parts[3][0] as usize;
            crypto.Hkdf(crypto.Sha256).expand(out[0..n], parts[2], prk);
            res = out[0..n];
        } else if (op == "chacha" or op == "aes128" or op == "aes256") {
            const pt = parts[3];
            var tag: [16]u8 = undefined;
            if (op == "chacha") crypto.ChaCha20Poly1305.encrypt(out[0..pt.len], &tag, pt, parts[2], arr(12, parts[1]), arr(32, parts[0]))
            else if (op == "aes128") crypto.Aes128Gcm.encrypt(out[0..pt.len], &tag, pt, parts[2], arr(12, parts[1]), arr(16, parts[0]))
            else crypto.Aes256Gcm.encrypt(out[0..pt.len], &tag, pt, parts[2], arr(12, parts[1]), arr(32, parts[0]));
            mem.copy(out[pt.len .. pt.len + 16], &tag);
            res = out[0 .. pt.len + 16];
        } else if (op == "x25519") {
            if (crypto.X25519.shared(arr(32, parts[0]), arr(32, parts[1]))) |sh| {
                mem.copy(out[0..32], &sh);
                res = out[0..32];
            } else |_| {
                res = "";
            }
        } else if (op == "ed25519") {
            const kp = crypto.Ed25519.KeyPair.from_seed(arr(32, parts[0]));
            const sig = kp.sign(parts[1]);
            mem.copy(out[0..32], &kp.public_key);
            mem.copy(out[32..96], &sig);
            res = out[0..96];
        } else if (op == "ecdh256" or op == "ecdh384") {
            if (op == "ecdh256") {
                const sh = crypto.P256.ecdh(arr(32, parts[0]), crypto.P256.PublicKey.from_sec1(parts[1]) catch |err| return err) catch |err| return err;
                mem.copy(out[0..32], &sh);
                res = out[0..32];
            } else {
                const sh = crypto.P384.ecdh(arr(48, parts[0]), crypto.P384.PublicKey.from_sec1(parts[1]) catch |err| return err) catch |err| return err;
                mem.copy(out[0..48], &sh);
                res = out[0..48];
            }
        } else if (op == "ecdsa256" or op == "ecdsa384") {
            var ok = false;
            if (op == "ecdsa256") {
                if (crypto.P256.Signature.from_der(parts[2])) |sig| {
                    ok = if (crypto.P256.verify(parts[1], sig, crypto.P256.PublicKey.from_sec1(parts[0]) catch |err| return err)) |_| true else |_| false;
                } else |_| {}
            } else {
                if (crypto.P384.Signature.from_der(parts[2])) |sig| {
                    ok = if (crypto.P384.verify(parts[1], sig, crypto.P384.PublicKey.from_sec1(parts[0]) catch |err| return err)) |_| true else |_| false;
                } else |_| {}
            }
            out[0] = if (ok) 1 else 0;
            res = out[0..1];
        } else if (op.starts_with("rsa")) {
            const pk = crypto.RsaPublicKey.from_pkcs1_der(parts[0]) catch |err| return err;
            const sig = parts[2];
            const d = parts[1];
            const r = if (op == "rsa15_256") crypto.verify_pkcs1v15(crypto.Sha256, sig, d, &pk)
                else if (op == "rsa15_384") crypto.verify_pkcs1v15(crypto.Sha384, sig, d, &pk)
                else if (op == "rsa15_512") crypto.verify_pkcs1v15(crypto.Sha512, sig, d, &pk)
                else if (op == "rsapss_256") crypto.verify_pss(crypto.Sha256, sig, d, &pk)
                else if (op == "rsapss_384") crypto.verify_pss(crypto.Sha384, sig, d, &pk)
                else crypto.verify_pss(crypto.Sha512, sig, d, &pk);
            out[0] = if (r) |_| 1 else |_| 0;
            res = out[0..1];
        } else if (op == "sha3") {
            const bits = parts[0][0];
            if (bits == 0) {
                const d = crypto.sha3.Hash224.hash(parts[1]);
                mem.copy(out[0..28], &d);
                res = out[0..28];
            } else if (bits == 1) {
                const d = crypto.sha3.Hash256.hash(parts[1]);
                mem.copy(out[0..32], &d);
                res = out[0..32];
            } else if (bits == 2) {
                const d = crypto.sha3.Hash384.hash(parts[1]);
                mem.copy(out[0..48], &d);
                res = out[0..48];
            } else {
                const d = crypto.sha3.Hash512.hash(parts[1]);
                mem.copy(out[0..64], &d);
                res = out[0..64];
            }
        } else if (op == "shake") {
            const n = (parts[1][0] as usize) << 8 | parts[1][1];
            if (parts[0][0] == 0) {
                var x = crypto.sha3.Shake128.init();
                x.update(parts[2]);
                x.squeeze(out[0 .. n / 2]); // 分两次挤
                x.squeeze(out[n / 2 .. n]);
            } else {
                var x = crypto.sha3.Shake256.init();
                x.update(parts[2]);
                x.squeeze(out[0..n]);
            }
            res = out[0..n];
        } else if (op == "blake2b" or op == "blake2s") {
            const n = parts[1][0] as usize;
            if (op == "blake2b") {
                var h = crypto.Blake2b.init(n, parts[0]);
                h.update(parts[2]);
                h.final(out[0..n]);
            } else {
                var h = crypto.Blake2s.init(n, parts[0]);
                h.update(parts[2]);
                h.final(out[0..n]);
            }
            res = out[0..n];
        } else if (op == "ed25519v") {
            out[0] = if (crypto.Ed25519.verify(arr(64, parts[2]), parts[1], arr(32, parts[0]))) |_| 1 else |_| 0;
            res = out[0..1];
        }
        io.println($"{name} {res:x}");
    }
}
'''


def h(b):
    return b.hex() if b else '-'


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--cases', type=int, default=3000)
    ap.add_argument('--seed', type=int, default=1)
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
        r = subprocess.run([BASALT, 'build', os.path.join(prog, 'main.bsl'), '--release', '-o', exe], capture_output=True, text=True)
        if r.returncode:
            print(r.stdout, r.stderr)
            sys.exit(1)
        lines, want = [], {}
        ops = ['sha256', 'sha384', 'sha512', 'hmac256', 'hkdf256', 'chacha', 'aes128', 'aes256', 'x25519', 'ed25519', 'ed25519v',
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
        r = subprocess.run([exe, listf], capture_output=True, text=True)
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
