"""生成 std/compress/testdata/ 的解压用例：同样的几段数据用 zlib 按不同的级别、策略、容器压缩，
打出每个文件解出来应有的长度和 CRC32（贴进 std/compress/inflate.bsl 的测试）。数据是确定的（固定的种子），重跑结果一样。

    python tools/compress_fixtures.py
"""
import gzip
import io
import os
import random
import struct
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, '..', 'std', 'compress', 'testdata')


def text(n, seed):
    """像文字的数据：小词表里随机挑词，有长有短的重复"""
    rnd = random.Random(seed)
    words = ['the', 'basalt', 'compiler', 'deflate', 'window', 'match', 'literal', 'huffman', 'block', '编译器', '压缩',
             'stream', 'reader', 'writer', 'zlib', 'gzip', '\n', '. ', ', ', 'a', 'of', 'to', 'in', 'is']
    out = []
    size = 0
    while size < n:
        w = rnd.choice(words)
        out.append(w)
        size += len(w.encode()) + 1
    return ' '.join(out).encode()[:n]


def raw(data, level=6, strategy=zlib.Z_DEFAULT_STRATEGY, wbits=-15):
    c = zlib.compressobj(level, zlib.DEFLATED, wbits, 9, strategy)
    return c.compress(data) + c.flush()


def gzip_with_fields(data):
    """带 FEXTRA、FNAME、FCOMMENT、FHCRC 的 gzip 头（Python 的 gzip 模块只写 FNAME）"""
    flags = 4 | 8 | 16 | 2
    head = b'\x1f\x8b\x08' + bytes([flags]) + struct.pack('<I', 1700000000) + b'\x00\x03'
    head += struct.pack('<H', 6) + b'ab\x02\x00xy'
    head += 'name-名字.txt'.encode() + b'\x00' + b'a comment\x00'
    head += struct.pack('<H', zlib.crc32(head) & 0xffff)
    return head + raw(data) + struct.pack('<II', zlib.crc32(data), len(data) & 0xffffffff)


def main():
    os.makedirs(OUT, exist_ok=True)
    t = text(24000, 1)
    rnd = random.Random(2)
    noise = bytes(rnd.getrandbits(8) for _ in range(2000))
    runs = b'a' * 3000 + b'ab' * 1000 + bytes(range(256)) * 4
    cases = {
        'text_l1.raw': (raw(t, 1), t),
        'text_l9.raw': (raw(t, 9), t),
        'text_fixed.raw': (raw(t, 6, zlib.Z_FIXED), t),
        'text_huffman.raw': (raw(t, 6, zlib.Z_HUFFMAN_ONLY), t),
        'text_stored.raw': (raw(t[:3000], 0), t[:3000]),
        'noise.raw': (raw(noise, 9), noise),
        'runs.raw': (raw(runs, 9), runs),
        'empty.raw': (raw(b''), b''),
        'text.zlib': (zlib.compress(t, 6), t),
        'text.gz': (gzip.compress(t, 6, mtime=0), t),
        'fields.gz': (gzip_with_fields(runs), runs),
        'two_members.gz': (gzip.compress(t[:5000], mtime=0) + gzip.compress(runs, mtime=0), t[:5000] + runs),
    }
    total = 0
    for name, (packed, plain) in cases.items():
        with open(os.path.join(OUT, name), 'wb') as f:
            f.write(packed)
        total += len(packed)
        print(f'    .{{ .file = "{name}", .len = {len(plain)}, .crc = 0x{zlib.crc32(plain):08x} }},')
    print(f'// {len(cases)} files, {total} bytes')


if __name__ == '__main__':
    main()
