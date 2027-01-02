"""带口令的 zip 和别的实现对照（不进 CI，改了 std/compress/zip*.bsl 后跑）：
    uv run --no-project --with pyzipper python -X utf8 tools/check/zip_lock.py <basalt> [轮数]
pyzipper 写的 AES-128 / 192 / 256（AE-1、AE-2）、本机有 7z 的话它写的 AES 和 ZipCrypto，我们读；我们写的它们读。"""
import io
import os
import random
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

import pyzipper

PROGRAM = r'''
import std.compress;
import std.core.collections.{List};
import std.core.hash;
import std.core.mem;
import std.diag;
import std.heap;
import std.io;
import std.io.process;

// read 包 口令 → 一行一项：名字 大小 校验和；write 包 口令 文件… → 前一半整块写、后一半边写边出
pub fn main() !u8 {
    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    const a = arena.allocator();
    const fs = io.blocking();
    const args = (try process.args(a)).list;
    const word: ?[]const u8 = if (args[3] == "-") null else args[3];
    if (args[1] == "read") {
        const bytes = try io.read_file(fs, a, args[2]);
        const all = compress.zip.read(a, bytes, .{ .password = word }) catch |e| { io.println($"{diag.why(e)}"); return 1; };
        const z = try compress.zip.Archive.open(a, bytes, .{ .password = word });
        for e, *m in all, z.items {
            var out = List(u8).init(a);
            try z.write_to(m, out.writer());
            if (!out.items.eql(e.data)) { io.println($"{e.path}: write_to gives something else"); return 1; }
            io.println($"{e.path} {e.data.len} {hash.crc32(e.data):x}");
        }
        return 0;
    }
    const f = try fs.create(args[2]);
    defer f.close(fs);
    var buf: [4096]u8 = undefined;
    var w = f.writer(fs, &buf);
    var z = compress.zip.Writer.init(a, w.writer(), .{ .password = word, .level = if (args.len % 3 == 0) 0 else 6 });
    defer z.deinit();
    for path, i in args[4..], [0..) {
        const data = try io.read_file(fs, a, path);
        const e = compress.zip.Entry{ .path = io.path.file_name(path), .data, .modified = 1_700_000_000 };
        if (i % 2 == 0) { try z.add(e); continue; }
        try z.begin(e);
        var rest: []const u8 = data;
        while (rest.len != 0) { const n = #min(rest.len, 777); try z.write(rest[0..n]); rest = rest[n..]; }
    }
    try z.finish();
    return 0;
}
'''


def main():
    basalt = os.path.abspath(sys.argv[1])
    turns = int(sys.argv[2]) if len(sys.argv) > 2 else 60
    rnd = random.Random(7)
    seven = shutil.which('7z') or next((p for p in ('C:/Program Files/7-Zip/7z.exe',) if os.path.exists(p)), None)
    with tempfile.TemporaryDirectory(prefix='basalt-zip-', ignore_cleanup_errors=True) as tmp:
        t = Path(tmp)
        (t / 'main.bsl').write_text(PROGRAM, encoding='utf-8')
        exe = t / ('main.exe' if os.name == 'nt' else 'main')
        r = subprocess.run([basalt, 'build', str(t / 'main.bsl'), '-o', str(exe)], capture_output=True, text=True, encoding='utf-8')
        if r.returncode:
            sys.exit(r.stdout + r.stderr)

        def run(*args):
            r = subprocess.run([str(exe), *map(str, args)], capture_output=True, text=True, encoding='utf-8', cwd=t)
            return r.returncode, r.stdout

        counts = {}
        for turn in range(turns):
            word = ''.join(rnd.choice('abcXYZ0189 中文é!') for _ in range(rnd.randint(1, 14))).strip() or 'x'
            files = {}
            for i in range(rnd.randint(1, 5)):
                n = rnd.choice([0, 1, 11, 12, 16, 17, 300, 5000, 70000])
                files[f'f{i}.bin'] = rnd.randbytes(n) if rnd.random() < .5 else b'the same words again ' * (n // 20)
            for k, v in files.items():
                (t / k).write_bytes(v)
            want = ''.join(f'{k} {len(v)} {zipfile.crc32(v) if hasattr(zipfile, "crc32") else __import__("zlib").crc32(v):x}\n' for k, v in files.items())
            z = t / 'a.zip'
            z.unlink(missing_ok=True)
            how = rnd.choice(['aes', 'aes', '7z-aes', '7z-old'] if seven else ['aes'])
            level = rnd.choice([0, 6])
            if how == 'aes':
                bits, ae = rnd.choice([128, 192, 256]), rnd.choice([1, 2])
                how = f'aes{bits} AE-{ae}'
                with pyzipper.AESZipFile(z, 'w', compression=pyzipper.ZIP_DEFLATED if level else pyzipper.ZIP_STORED, encryption=pyzipper.WZ_AES) as f:
                    f.setpassword(word.encode())
                    f.setencryption(pyzipper.WZ_AES, nbits=bits, force_wz_aes_version=ae)
                    for k, v in files.items():
                        f.writestr(k, v)
            else:
                word = ''.join(c for c in word if c.isascii() and c != ' ') or 'x'
                subprocess.run([seven, 'a', '-tzip', f'-p{word}', f'-mx={level}', '-mem=' + ('AES256' if how == '7z-aes' else 'ZipCrypto'),
                                str(z), *[str(t / k) for k in files]], capture_output=True, check=True)
            counts[how] = counts.get(how, 0) + 1
            code, got = run('read', z, word)
            assert (code, sorted(got.splitlines())) == (0, sorted(want.splitlines())), (turn, how, word, got, want)
            locked = any(x.flag_bits & 1 for x in zipfile.ZipFile(z).infolist())
            if locked:
                code, got = run('read', z, '-')
                assert code == 1 and got.startswith('needs_password'), (turn, how, got)
                code, got = run('read', z, word + 'x')
                assert code == 1 and got.startswith(('wrong_password', 'authentication_failed')), (turn, how, got)
            # 我们写的
            z.unlink()
            code, got = run('write', z, word, *[t / k for k in files])
            assert code == 0, got
            assert run('read', z, word) == (0, want), (turn, 'ours')
            with pyzipper.AESZipFile(z) as f:
                f.setpassword(word.encode())
                assert {n: f.read(n) for n in f.namelist()} == files, (turn, 'pyzipper reads ours')
            if seven and word.isascii() and ' ' not in word:
                r = subprocess.run([seven, 't', f'-p{word}', str(z)], capture_output=True, text=True)
                assert r.returncode == 0, r.stdout + r.stderr
            for k in files:
                (t / k).unlink()
        print(turns, 'the same', counts, '' if seven else '(no 7z here)')


if __name__ == '__main__':
    main()
