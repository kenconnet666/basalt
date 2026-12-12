"""std.crypto 和 Python 的 cryptography（底下是 OpenSSL）对照（不进 CI，改了 std.crypto 以后手动跑；要 pip install cryptography）：
随机的长度、密钥、消息，SHA-2、HMAC、HKDF、ChaCha20-Poly1305、AES-GCM、X25519、Ed25519 的签名和验签（改过的签名要验不过）逐个比。

    python tools/crypto_check.py [--cases 3000] [--seed 1]
"""
import argparse
import os
import random
import shutil
import subprocess
import sys
import tempfile

from cryptography.hazmat.primitives import hashes, hmac, serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM, ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, '..'))
BASALT = os.path.join(ROOT, 'build', 'win-debug' if os.name == 'nt' else 'linux-debug', 'basalt' + ('.exe' if os.name == 'nt' else ''))

# 一行一个用例：“名字 运算 十六进制的参数……”，打出“名字 十六进制的结果”
PROGRAM = r'''
import std.core.io;
import std.core.mem;
import std.core.io.process;
import std.crypto;

fn unhex(a: mem.Allocator, s: []const u8) ![]u8 {
    const out = try mem.alloc(a, u8, s.len / 2);
    for (0..out.len) |i| out[i] = nibble(s[2 * i]) << 4 | nibble(s[2 * i + 1]);
    return out;
}

fn nibble(c: u8) u8 {
    return if (c <= '9') c - '0' else c - 'a' + 10;
}

fn arr(comptime N: usize, s: []const u8) [N]u8 {
    var out: [N]u8 = undefined;
    for (0..N) |i| out[i] = s[i];
    return out;
}

pub fn main() !void {
    const a = mem.c_allocator();
    var args = try process.args(a);
    defer args.deinit(a);
    const list = try io.read_file(io.blocking(), a, args.list[1]);
    var start: usize = 0;
    var out: [8192]u8 = undefined;
    for (list, 0..) |ch, li| {
        if (ch != '\n') continue;
        const line = list[start..li];
        start = li + 1;
        var parts: [8][]u8 = undefined;
        var np: usize = 0;
        var s: usize = 0;
        var name: []const u8 = "";
        var op: []const u8 = "";
        for (0..line.len + 1) |j| {
            if (j == line.len or line[j] == ' ') {
                const w = line[s..j];
                if (name.len == 0) name = w else if (op.len == 0) op = w else {
                    parts[np] = try unhex(a, if (w == "-") "" else w);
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
        ops = ['sha256', 'sha384', 'sha512', 'hmac256', 'hkdf256', 'chacha', 'aes128', 'aes256', 'x25519', 'ed25519', 'ed25519v']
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
            op = lines[int(name[1:])].split(' ')[1]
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
