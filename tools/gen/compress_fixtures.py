"""生成 std/compress/testdata/ 的解压用例：同样的几段数据用 zlib 按不同的级别、策略、容器压缩（贴进 std/compress/inflate.bsl 的测试），
用 libzstd（Python 3.14 起的 compression.zstd）按不同的级别、窗口、流式、几个帧压（贴进 std/compress/zstd.bsl 的测试），
Python 的 tarfile 打一个 tar（pax 格式：长路径、目录、可执行位、软链接，贴进 std/compress/tar.bsl 的测试），
zipfile 打一个 zip（不压缩的、deflate 的、目录、Unix 的可执行位、中文名字，贴进 std/compress/zip.bsl 的测试），
打出每个文件解出来应有的长度和 CRC32。数据是确定的（固定的种子），重跑结果一样（libzstd 换了版本压出来的字节可能变，解出来的不变）。

    python tools/gen/compress_fixtures.py
"""
import gzip
import io
import tarfile
import zipfile
import os
import random
import struct
import zlib
from compression import zstd

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, '..', '..', 'std', 'compress', 'testdata')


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


def zst(data, level=3, checksum=False, window_log=0, content_size=True):
    opts = {zstd.CompressionParameter.compression_level: level,
            zstd.CompressionParameter.checksum_flag: checksum,
            zstd.CompressionParameter.content_size_flag: content_size}
    if window_log:
        opts[zstd.CompressionParameter.window_log] = window_log
    return zstd.compress(data, options=opts)


def zst_stream(data, pieces):
    """流式压、每段后面 flush 一块：帧头没有内容长度，块的边界在段的边界上"""
    c = zstd.ZstdCompressor(level=3)
    out = b''
    step = (len(data) + pieces - 1) // pieces
    for i in range(0, len(data), step):
        out += c.compress(data[i:i + step]) + c.flush(zstd.ZstdCompressor.FLUSH_BLOCK)
    return out + c.flush()


def write_cases(cases, ext_note):
    total = 0
    for name, (packed, plain) in cases.items():
        with open(os.path.join(OUT, name), 'wb') as f:
            f.write(packed)
        total += len(packed)
        container = {'raw': '.raw', 'zlib': '.zlib', 'gz': '.gzip'}.get(name.rsplit('.', 1)[1])
        field = f', .container = {container}' if container else ''
        print(f'    .{{ .data = #embed_file("testdata/{name}"){field}, .len = {len(plain)}, .crc = 0x{zlib.crc32(plain):08x} }},')
    print(f'// {ext_note}: {len(cases)} files, {total} bytes')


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
    write_cases(cases, 'deflate')
    big = text(140000, 3)  # 过 128 KiB：两个压缩块，第二块复用霍夫曼树和序列的表
    period = bytes(range(256)) + t[:444]  # 700 字节一圈：1 KiB 的窗口里能往回找到
    window = period * 300
    skippable = struct.pack('<II', 0x184D2A5E, 3) + b'pad'
    zcases = {
        'text_l1.zst': (zst(t, 1), t),
        'text_l19.zst': (zst(t, 19, checksum=True), t),
        'text_fast.zst': (zst(t, -5), t),
        'noise.zst': (zst(noise, 3, checksum=True), noise),
        'runs.zst': (zst(runs, 3), runs),
        'empty.zst': (zst(b''), b''),
        'two_frames.zst': (zst(t[:5000], 3, checksum=True) + skippable + zst(runs, 1), t[:5000] + runs),
        'stream.zst': (zst_stream(t, 5), t),
        'big.zst': (zst(big, 19, checksum=True), big),
        'window_1k.zst': (zst(window, 3, checksum=True, window_log=10), window),
    }
    write_cases(zcases, 'zstd')
    tar_case()
    zip_case()


def tar_case():
    """别的工具打的 tar：std/compress/tar.bsl 读它，内容照下面的写进测试里"""
    buf = io.BytesIO()
    long_dir = 'pkg/' + '/'.join(f'dir{i:02}' for i in range(12))  # 超过 100 个字节：ustar 的前缀 + 名字放得下
    very_long = 'pkg/' + 'x' * 230 + '/leaf.txt'  # 超过 255：只能走 pax 的 path
    with tarfile.open(fileobj=buf, mode='w', format=tarfile.PAX_FORMAT) as tf:
        def add(name, data=None, mode=0o644, kind=tarfile.REGTYPE, link=''):
            info = tarfile.TarInfo(name)
            info.type = kind
            info.mode = mode
            info.mtime = 0
            info.linkname = link
            if data is not None:
                info.size = len(data)
                tf.addfile(info, io.BytesIO(data))
            else:
                tf.addfile(info)
        add('pkg', kind=tarfile.DIRTYPE, mode=0o755)
        add('pkg/package.jsonc', b'{ "name": "pkg" }\n')
        add('pkg/run.sh', b'#!/bin/sh\necho hi\n', mode=0o755)
        add('pkg/link', kind=tarfile.SYMTYPE, link='run.sh')
        add(long_dir + '/deep.bsl', b'pub const x = 1;\n')
        add(very_long, '中文内容'.encode())
        add('pkg/empty.txt', b'')
    with open(os.path.join(OUT, 'sample.tar'), 'wb') as f:
        f.write(buf.getvalue())
    print('sample.tar', len(buf.getvalue()))


def zip_case():
    """别的工具打的 zip：std/compress/zip.bsl 读它，内容照下面的写进测试里"""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, 'w') as zf:
        def add(name, data, compress, mode=0o644):
            info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED if compress else zipfile.ZIP_STORED
            info.create_system = 3  # Unix：外部属性的高 16 位是 mode
            info.external_attr = mode << 16
            zf.writestr(info, data)
        dinfo = zipfile.ZipInfo('pkg/', date_time=(1980, 1, 1, 0, 0, 0))
        dinfo.create_system = 3
        dinfo.external_attr = (0o40755 << 16) | 0x10
        zf.writestr(dinfo, b'')
        add('pkg/package.jsonc', b'{ "name": "pkg" }\n', False)
        add('pkg/run.sh', b'#!/bin/sh\necho hi\n', True, 0o755)
        add('pkg/中文.txt', ('中' * 1000).encode(), True)
        add('pkg/empty.txt', b'', False)
    with open(os.path.join(OUT, 'sample.zip'), 'wb') as f:
        f.write(buf.getvalue())
    print('sample.zip', len(buf.getvalue()))


if __name__ == '__main__':
    main()
