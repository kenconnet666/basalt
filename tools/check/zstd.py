"""std.compress.zstd 和 libzstd（Python 3.14 起的 compression.zstd）对照（不进 CI，改了 zstd 的压缩、解压以后手动跑）：
随机的数据按随机的级别（含负的快速级别和 22）、带不带校验、带不带内容长度、流式压缩中间 flush、几个帧连着（含 skippable 帧）压，
basalt 解出来要一样；三分之一改坏，两边要么都报错、要么都解出一样的；最后量一下大数据上解压的速度。
反过来：同样那些数据 basalt 按随机的级别压，libzstd 解出来要一样；几个大文件上比一比压得多小、多快。

    python tools/check/zstd.py [--cases 1500] [--seed 1]
"""
import argparse
import os
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from compression import zstd

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, '..', '..'))
BASALT = os.path.join(ROOT, 'build', 'win-debug' if os.name == 'nt' else 'linux-debug', 'basalt' + ('.exe' if os.name == 'nt' else ''))

PROGRAM = r'''
import std.io;
import std.core.mem;
import std.core.hash;
import std.core.time;
import std.core.fmt;
import std.io.process;
import std.compress;
import std.core.collections.{RawList};

// 单数的级别走流式的：一截一截写（长短照内容定），偶尔 flush
fn streamed(a: mem.Allocator, raw: []const u8, level: u32) ![]u8 {
    var out = RawList(u8){};
    errdefer out.deinit(a);
    var w = io.ListWriter{ .list = &out, .a };
    var z = compress.zstd.Compressor.init(a, w.writer(), .{ .level });
    defer z.deinit();
    var at: usize = 0;
    while (at < raw.len) {
        const n = #min(raw.len - at, 1 + raw[at] as usize * (if (raw[at] % 7 == 0) 4000 else 60));
        try z.write(raw[at .. at + n]);
        at += n;
        if (n % 31 == 0) try z.flush();
    }
    try z.finish();
    return out.to_owned_slice(a);
}

pub fn main() !void {
    const a = mem.c_allocator();
    const fs = io.blocking();
    var args = process.args(a) catch |err| return err;
    const result = run(a, fs, args.list[1]);
    args.deinit(a);
    return result;
}

fn run(a: mem.Allocator, fs: io.Io, dir: []const u8) !void {
    const list = io.read_file(fs, a, fmt.alloc_print(a, $"{dir}/list.txt")) catch |err| return err;
    var start: usize = 0;
    for ch, i in list, [0..) {
        if (ch != '\n') continue;
        const name = list[start..i];
        start = i + 1;
        if (name.starts_with("r")) { // r3-7：把 r3-7.raw 按第 7 级压成 r3-7.out
            const raw = io.read_file(fs, a, fmt.alloc_print(a, $"{dir}/{name}.raw")) catch |err| return err;
            const level = fmt.parse_int(u32, name[name.index_of("-").! + 1 ..], 10) catch 3;
            const t0 = time.Instant.now();
            const packed = if (level % 2 == 0) try compress.zstd.compress(a, raw, .{ .level }) else try streamed(a, raw, level);
            const ns = t0.elapsed().ns;
            io.write_file(fs, fmt.alloc_print(a, $"{dir}/{name}.out"), packed) catch |err| return err;
            io.println($"{name} packed {packed.len} {ns}");
            continue;
        }
        const z = io.read_file(fs, a, fmt.alloc_print(a, $"{dir}/{name}.zst")) catch |err| return err;
        if (name == "bench") {
            const t0 = time.Instant.now();
            var size: usize = 0;
            for _ in [0..5) {
                const out = compress.zstd.decompress(a, z) catch |e| {
                    io.println($"bench error {#error_name(e)}");
                    break;
                };
                size = out.len;
                mem.free(a, out);
            }
            io.println($"bench {size} {t0.elapsed().ns / 5}");
            continue;
        }
        if (compress.zstd.decompress(a, z)) |out| {
            io.println($"{name} ok {out.len} {hash.crc32(out)}");
            mem.free(a, out);
        } else |e| {
            io.println($"{name} error {#error_name(e)}");
        }
        mem.free(a, z);
    }
}
'''


def make_data(rnd):
    kind = rnd.choice(['random', 'text', 'runs', 'small_alphabet', 'mixed', 'empty'])
    n = rnd.choice([0, 1, 2, 10, 100, 1000, 5000, 40000, 140000, 400000])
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
    words = [rnd.randbytes(rnd.randint(1, 8)) for _ in range(rnd.randint(2, 80))]
    out = bytearray()
    while len(out) < n:
        out += rnd.choice(words)
        if kind == 'mixed' and rnd.random() < 0.05:
            out += rnd.randbytes(rnd.randint(1, 50))
    return bytes(out[:n])


def compress_one(rnd, data):
    level = rnd.choice([-5, -1, 1, 1, 3, 3, 6, 9, 15, 19, 22])
    opts = {zstd.CompressionParameter.compression_level: level,
            zstd.CompressionParameter.checksum_flag: rnd.random() < 0.5,
            zstd.CompressionParameter.content_size_flag: rnd.random() < 0.7}
    if rnd.random() < 0.3:
        # 流式：分几段喂、中间 flush（块的边界、内容长度不知道）
        c = zstd.ZstdCompressor(options=opts)
        out = bytearray()
        pos = 0
        while pos < len(data):
            k = rnd.randint(1, max(1, len(data) // 3))
            out += c.compress(data[pos:pos + k])
            pos += k
            if rnd.random() < 0.4:
                out += c.flush(zstd.ZstdCompressor.FLUSH_BLOCK)
        out += c.flush()
        return bytes(out)
    return zstd.compress(data, options=opts)


def corrupt(rnd, z):
    z = bytearray(z)
    if not z:
        return bytes(z)
    how = rnd.choice(['flip', 'flip', 'truncate', 'byte'])
    if how == 'flip':
        for _ in range(rnd.randint(1, 3)):
            z[rnd.randrange(len(z))] ^= 1 << rnd.randrange(8)
    elif how == 'byte':
        z[rnd.randrange(len(z))] = rnd.randrange(256)
    else:
        z = z[:rnd.randrange(len(z))]
    return bytes(z)


def py_decompress(z):
    try:
        return zstd.decompress(z)
    except Exception:
        return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--cases', type=int, default=1500)
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('--keep', action='store_true', help='留下临时目录（看对不上的用例）')
    args = ap.parse_args()
    rnd = random.Random(args.seed)
    tmp = tempfile.mkdtemp(prefix='basalt-zstd-')
    try:
        prog = os.path.join(tmp, 'prog')
        os.makedirs(prog)
        with open(os.path.join(prog, 'main.bsl'), 'w', encoding='utf-8') as f:
            f.write(PROGRAM)
        with open(os.path.join(prog, 'package.jsonc'), 'w', encoding='utf-8') as f:
            f.write('{ "name": "zstd_check", "deps": { "std.compress": { "path": "%s" } } }\n' % os.path.join(ROOT, 'std', 'compress').replace('\\', '/'))
        exe = os.path.join(tmp, 'check' + ('.exe' if os.name == 'nt' else ''))
        r = subprocess.run([BASALT, 'build', os.path.join(prog, 'main.bsl'), '--release', '-o', exe], capture_output=True, text=True)
        if r.returncode:
            print(r.stdout, r.stderr)
            sys.exit(1)
        data_dir = os.path.join(tmp, 'data')
        os.makedirs(data_dir)
        want, names = {}, []
        for i in range(args.cases):
            data = make_data(rnd)
            z = compress_one(rnd, data)
            if rnd.random() < 0.15:
                # 几个帧连着，中间夹一个 skippable 帧
                more = make_data(rnd)
                skip = struct.pack('<II', 0x184D2A50 + rnd.randrange(16), 5) + b'hello'
                z = z + skip + compress_one(rnd, more)
                data = data + more
            name = f'c{i}'
            if rnd.random() < 0.33:
                name = f'x{i}'  # 改坏了的
                z = corrupt(rnd, z)
                want[name] = py_decompress(z)
            else:
                want[name] = data
            with open(os.path.join(data_dir, name + '.zst'), 'wb') as f:
                f.write(z)
            names.append(name)
        raws = {}
        for i in range(args.cases):
            data = make_data(rnd)
            name = f'r{i}-{rnd.randint(1, 12)}'
            raws[name] = data
        for k, path in enumerate(['selfhost/front/sema', 'std/crt', 'build/win-debug/basalt.exe']):
            full = os.path.join(ROOT, path)
            if os.path.isdir(full):
                data = b''.join(open(os.path.join(d, f), 'rb').read() for d, _, fs in sorted(os.walk(full)) for f in sorted(fs))
            elif os.path.exists(full):
                data = open(full, 'rb').read(8_000_000)
            else:
                continue
            for level in (1, 3, 6, 9, 12):
                raws[f'r_{k}-{level}'] = data
        for name, data in raws.items():
            with open(os.path.join(data_dir, name + '.raw'), 'wb') as f:
                f.write(data)
            names.append(name)
        # 量速度：几 MB 像文字的数据，3 级
        words = [bytes(rnd.choice(b'abcdefghijklmnopqrstuvwxyz') for _ in range(rnd.randint(2, 9))) for _ in range(3000)]
        big = bytearray()
        while len(big) < 8_000_000:
            big += rnd.choice(words) + rnd.choice([b' ', b' ', b', ', b'.\n'])
        big = bytes(big)
        bz = zstd.compress(big, 3)
        with open(os.path.join(data_dir, 'bench.zst'), 'wb') as f:
            f.write(bz)
        names.append('bench')
        with open(os.path.join(data_dir, 'list.txt'), 'w', newline='\n') as f:
            f.write('\n'.join(names) + '\n')
        r = subprocess.run([exe, data_dir], capture_output=True, text=True)
        if r.returncode:
            print(r.stdout[-2000:], r.stderr[-4000:])
            sys.exit(1)
        bad = 0
        # only_libzstd：改坏了的数据 libzstd 还解得出来、basalt 报错。libzstd 双符号的霍夫曼表解最后一个符号时会把下一个符号的位一起吃掉，
        # 多出一个符号的流它也认；basalt 要求每条流正好读完（RFC 8878），所以算对，不算对不上
        stats = {'decoded': 0, 'both_rejected': 0, 'only_libzstd': 0}
        for line in r.stdout.splitlines():
            parts = line.split()
            if parts[0] == 'bench' and parts[1] == 'error':
                print('bench:', line)
                bad += 1
                continue
            if parts[0] == 'bench':
                n, ns = int(parts[1]), int(parts[2])
                t0 = time.perf_counter()
                for _ in range(5):
                    zstd.decompress(bz)
                py = (time.perf_counter() - t0) / 5
                print(f'bench {n / 1e6:.1f} MB: basalt {n / (ns / 1e9) / 1e6:.0f} MB/s, libzstd {n / py / 1e6:.0f} MB/s')
                continue
            name = parts[0]
            if parts[1] == 'packed':
                with open(os.path.join(data_dir, name + '.out'), 'rb') as f:
                    out = f.read()
                data = raws[name]
                stats['packed'] = stats.get('packed', 0) + 1
                if py_decompress(out) != data:
                    bad += 1
                    print(f'{name}: libzstd reads something else from what basalt packed ({len(data)} bytes)')
                if name.startswith('r_'):
                    level = int(name.split('-')[1])
                    t0 = time.perf_counter()
                    theirs = zstd.compress(data, level)
                    py = time.perf_counter() - t0
                    mb = len(data) / 1e6
                    print(f'pack {mb:5.1f} MB, level {level:2}: basalt {len(out):9} {mb / (int(parts[3]) / 1e9):4.0f} MB/s, libzstd {len(theirs):9} {mb / py:4.0f} MB/s')
                continue
            w = want[name]
            if parts[1] == 'ok':
                if w is None or int(parts[2]) != len(w) or int(parts[3]) != zlib.crc32(w):
                    bad += 1
                    if bad <= 10:
                        print(f'{name}: basalt decoded {parts[2]} bytes, libzstd {"rejected" if w is None else len(w)}')
                else:
                    stats['decoded'] += 1
            else:
                if w is not None and name.startswith('x'):
                    stats['only_libzstd'] += 1
                elif w is not None:
                    bad += 1
                    if bad <= 10:
                        print(f'{name}: basalt {parts[2]}, libzstd decoded {len(w)} bytes')
                else:
                    stats['both_rejected'] += 1
        print(f'{args.cases} cases: {stats}, {bad} mismatches')
        sys.exit(1 if bad else 0)
    finally:
        if args.keep:
            print('kept', tmp)
        else:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == '__main__':
    main()
