"""std.compress 和 zlib 对照（不进 CI，改了解压 / 压缩以后手动跑）：
  1. zlib 按随机的级别、策略、容器压随机的数据（中间随机 sync / full flush），basalt 解出来要一样；
  2. basalt 按同样的级别、容器压，zlib 解出来要一样；
  3. 把 zlib 压的流随机改坏（翻位、截断、拼接），两边要么都报错、要么都解出一样的东西；
  4. 量一下大数据上两边的速度（basalt 用 --release 编）。

    python tools/compress_check.py [--cases 2000] [--seed 1]
"""
import argparse
import os
import random
import shutil
import subprocess
import sys
import tempfile
import time
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, '..'))
BASALT = os.path.join(ROOT, 'build', 'win-debug' if os.name == 'nt' else 'linux-debug', 'basalt' + ('.exe' if os.name == 'nt' else ''))
WBITS = {'raw': -15, 'zlib': 15, 'gzip': 31}

# 对照程序：清单里每行“名字 容器 级别”；解 名字.z（打出长度和 CRC32 或者错误名），按级别和容器压 名字.in 写到 名字.mine；
# 最后一行 bench：在 bench.in 上量解压、压缩（6 级、raw）各跑几遍的时间
PROGRAM = r'''
import std.io;
import std.core.mem;
import std.core.hash;
import std.core.time;
import std.core.fmt;
import std.io.process;
import std.compress;

fn container_of(s: []const u8) compress.Container {
    return if (s == "zlib") .zlib else if (s == "gzip") .gzip else .raw;
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    const fs = io.blocking();
    var args = process.args(a) catch |err| return err;
    const result = run(a, fs, args.list[1]);
    args.deinit(a);
    return result;
}

fn run(a: mem.Allocator, fs: io.Io, dir: []const u8) anyerror!void {
    const list = io.read_file(fs, a, fmt.alloc_print(a, $"{dir}/list.txt") catch |err| return err) catch |err| return err;
    var start: usize = 0;
    for ch, i in list, [0..) {
        if (ch != '\n') continue;
        const line = list[start..i];
        start = i + 1;
        var parts: [3][]const u8 = undefined;
        var np: usize = 0;
        var s: usize = 0;
        for c2, j in line, [0..) {
            if (c2 == ' ') {
                parts[np] = line[s..j];
                np += 1;
                s = j + 1;
            }
        }
        parts[np] = line[s..];
        const name = parts[0];
        const c = container_of(parts[1]);
        var level: u8 = 0;
        for d in parts[2] { level = level * 10 + (d - '0'); }
        if (name == "bench") {
            const plain = io.read_file(fs, a, fmt.alloc_print(a, $"{dir}/bench.in") catch |err| return err) catch |err| return err;
            const packed = io.read_file(fs, a, fmt.alloc_print(a, $"{dir}/bench.z") catch |err| return err) catch |err| return err;
            var t0 = time.Instant.now();
            for _ in [0..5) { mem.free(a, compress.decompress(a, packed, .raw) catch |err| return err); }
            const dt_in = t0.elapsed().ns;
            t0 = time.Instant.now();
            var size: usize = 0;
            for _ in [0..3) {
                const out = compress.compress(a, plain, .{ .level }) catch |err| return err;
                size = out.len;
                mem.free(a, out);
            }
            const dt_de = t0.elapsed().ns;
            io.println($"bench {plain.len} {dt_in / 5} {dt_de / 3} {size}");
            continue;
        }
        const z = io.read_file(fs, a, fmt.alloc_print(a, $"{dir}/{name}.z") catch |err| return err) catch |err| return err;
        if (compress.decompress(a, z, c)) |out| {
            io.println($"{name} ok {out.len} {hash.crc32(out)}");
            mem.free(a, out);
        } else |e| {
            io.println($"{name} error {#error_name(e)}");
        }
        mem.free(a, z);
        const plain_path = fmt.alloc_print(a, $"{dir}/{name}.in") catch |err| return err;
        if (io.read_file(fs, a, plain_path)) |plain| {
            const mine = compress.compress(a, plain, .{ .level, .container = c }) catch |err| return err;
            io.write_file(fs, fmt.alloc_print(a, $"{dir}/{name}.mine") catch |err| return err, mine) catch |err| return err;
            mem.free(a, mine);
            mem.free(a, plain);
        } else |_| {}
    }
}
'''


def make_data(rnd):
    kind = rnd.choice(['random', 'text', 'runs', 'small_alphabet', 'mixed', 'empty'])
    n = rnd.choice([0, 1, 2, 3, 10, 100, 1000, 5000, 40000, 70000, 200000])
    if kind == 'empty' or n == 0:
        return b''
    if kind == 'random':
        return rnd.randbytes(n)
    if kind == 'small_alphabet':
        alpha = rnd.randbytes(rnd.randint(1, 6))
        return bytes(rnd.choice(alpha) for _ in range(n))
    if kind == 'runs':
        out = bytearray()
        while len(out) < n:
            out += bytes([rnd.randrange(256)]) * rnd.randint(1, 300)
        return bytes(out[:n])
    words = [rnd.randbytes(rnd.randint(1, 8)) for _ in range(rnd.randint(2, 60))]
    out = bytearray()
    while len(out) < n:
        out += rnd.choice(words)
        if kind == 'mixed' and rnd.random() < 0.05:
            out += rnd.randbytes(rnd.randint(1, 50))
    return bytes(out[:n])


def zlib_compress(rnd, data, container):
    level = rnd.randint(0, 9)
    strategy = rnd.choice([zlib.Z_DEFAULT_STRATEGY] * 4 + [zlib.Z_FILTERED, zlib.Z_HUFFMAN_ONLY, zlib.Z_RLE, zlib.Z_FIXED])
    c = zlib.compressobj(level, zlib.DEFLATED, WBITS[container], rnd.randint(1, 9), strategy)
    out = bytearray()
    pos = 0
    while pos < len(data):
        k = rnd.randint(1, max(1, len(data) // 3))
        out += c.compress(data[pos:pos + k])
        pos += k
        if rnd.random() < 0.3:
            out += c.flush(rnd.choice([zlib.Z_SYNC_FLUSH, zlib.Z_FULL_FLUSH]))
    out += c.flush()
    return bytes(out)


def corrupt(rnd, z):
    z = bytearray(z)
    how = rnd.choice(['flip', 'flip', 'truncate', 'splice', 'byte'])
    if not z:
        return bytes(z)
    if how == 'flip':
        for _ in range(rnd.randint(1, 3)):
            i = rnd.randrange(len(z))
            z[i] ^= 1 << rnd.randrange(8)
    elif how == 'byte':
        z[rnd.randrange(len(z))] = rnd.randrange(256)
    elif how == 'truncate':
        z = z[:rnd.randrange(len(z))]
    else:
        i = rnd.randrange(len(z))
        z = z[:i] + bytes(rnd.randbytes(rnd.randint(1, 20))) + z[i:]
    return bytes(z)


def zlib_decompress(z, container):
    try:
        d = zlib.decompressobj(WBITS[container])
        out = d.decompress(z)
        if not d.eof:
            return None
        # gzip 的后面可以接着下一个成员；raw / zlib 后面多的不算错（同 std.compress：留在 rest 里）
        while container == 'gzip' and d.unused_data:
            rest = d.unused_data
            d = zlib.decompressobj(31)
            out += d.decompress(rest)
            if not d.eof:
                return None
        return out
    except zlib.error:
        return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--cases', type=int, default=2000)
    ap.add_argument('--seed', type=int, default=1)
    args = ap.parse_args()
    rnd = random.Random(args.seed)
    tmp = tempfile.mkdtemp(prefix='basalt-compress-')
    try:
        prog = os.path.join(tmp, 'prog')
        os.makedirs(prog)
        with open(os.path.join(prog, 'main.bsl'), 'w', encoding='utf-8') as f:
            f.write(PROGRAM)
        compress_dir = os.path.join(ROOT, 'std', 'compress').replace('\\', '/')
        with open(os.path.join(prog, 'package.jsonc'), 'w', encoding='utf-8') as f:
            f.write('{ "name": "compress_check", "deps": { "std.compress": { "path": "%s" } } }\n' % compress_dir)
        exe = os.path.join(tmp, 'check' + ('.exe' if os.name == 'nt' else ''))
        r = subprocess.run([BASALT, 'build', os.path.join(prog, 'main.bsl'), '--release', '-o', exe], capture_output=True, text=True)
        if r.returncode:
            print(r.stdout, r.stderr)
            sys.exit(1)
        data_dir = os.path.join(tmp, 'data')
        os.makedirs(data_dir)
        expect = {}
        lines = []
        for i in range(args.cases):
            container = rnd.choice(['raw', 'zlib', 'gzip'])
            data = make_data(rnd)
            z = zlib_compress(rnd, data, container)
            name = f'c{i}'
            if rnd.random() < 0.35:
                z = corrupt(rnd, z)
                expect[name] = (container, zlib_decompress(z, container), None)
            else:
                expect[name] = (container, data, data)
                with open(os.path.join(data_dir, name + '.in'), 'wb') as f:
                    f.write(data)
            with open(os.path.join(data_dir, name + '.z'), 'wb') as f:
                f.write(z)
            lines.append(f'{name} {container} {rnd.randint(0, 9)}')
        # 量速度：几 MB 像文字的数据
        big = make_bench(rnd)
        with open(os.path.join(data_dir, 'bench.in'), 'wb') as f:
            f.write(big)
        c = zlib.compressobj(6, zlib.DEFLATED, -15)
        bz = c.compress(big) + c.flush()
        with open(os.path.join(data_dir, 'bench.z'), 'wb') as f:
            f.write(bz)
        lines.append('bench raw 6')
        with open(os.path.join(data_dir, 'list.txt'), 'w') as f:
            f.write('\n'.join(lines) + '\n')
        r = subprocess.run([exe, data_dir], capture_output=True, text=True)
        if r.returncode:
            print(r.stdout[-2000:], r.stderr[-4000:])
            sys.exit(1)
        bad = 0
        stats = {'decoded': 0, 'both_rejected': 0, 'compressed': 0}
        for line in r.stdout.splitlines():
            parts = line.split()
            if parts[0] == 'bench':
                n, t_in, t_de, size = map(int, parts[1:])
                t0 = time.perf_counter()
                for _ in range(5):
                    zlib.decompress(bz, -15)
                z_in = (time.perf_counter() - t0) / 5
                t0 = time.perf_counter()
                for _ in range(3):
                    c = zlib.compressobj(6, zlib.DEFLATED, -15)
                    zs = len(c.compress(big) + c.flush())
                z_de = (time.perf_counter() - t0) / 3
                mb = n / 1e6
                print(f'bench {mb:.1f} MB: inflate basalt {mb / (t_in / 1e9):.0f} MB/s, zlib-ng {mb / z_in:.0f} MB/s; '
                      f'deflate -6 basalt {mb / (t_de / 1e9):.0f} MB/s -> {size} bytes, zlib-ng {mb / z_de:.0f} MB/s -> {zs} bytes')
                continue
            name = parts[0]
            container, want, plain = expect[name]
            if parts[1] == 'ok':
                got_len, got_crc = int(parts[2]), int(parts[3])
                if want is None or got_len != len(want) or got_crc != zlib.crc32(want):
                    bad += 1
                    print(f'{name} ({container}): basalt decoded {got_len} bytes, zlib {"rejected" if want is None else len(want)}')
                else:
                    stats['decoded'] += 1
            else:
                if want is not None:
                    bad += 1
                    print(f'{name} ({container}): basalt {parts[2]}, zlib decoded {len(want)} bytes')
                else:
                    stats['both_rejected'] += 1
            if plain is not None:
                with open(os.path.join(data_dir, name + '.mine'), 'rb') as f:
                    mine = f.read()
                back = zlib_decompress(mine, container)
                if back != plain:
                    bad += 1
                    print(f'{name} ({container}): zlib could not read what basalt compressed')
                else:
                    stats['compressed'] += 1
        print(f'{args.cases} cases: {stats}, {bad} mismatches')
        sys.exit(1 if bad else 0)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def make_bench(rnd):
    words = [bytes(rnd.choice(b'abcdefghijklmnopqrstuvwxyz') for _ in range(rnd.randint(2, 9))) for _ in range(3000)]
    out = bytearray()
    while len(out) < 8_000_000:
        out += rnd.choice(words) + rnd.choice([b' ', b' ', b' ', b', ', b'.\n'])
    return bytes(out)


if __name__ == '__main__':
    main()
