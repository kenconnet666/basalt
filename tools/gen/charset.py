# 从 WHATWG 的编码标准（https://encoding.spec.whatwg.org/）生成 std.core.text.charset 用的表（std/core/text/charset/ 下的 *.bin、labels.txt）。
# 用法：python tools/gen/charset.py [放到哪]（在仓库根目录跑）；下载的原件在 basalt-out/whatwg-encoding/（不进 git），生成的提交进仓库。
#
# 表都是小端的二进制：
# - gb18030 / big5 / jis0208 / jis0212 / euc_kr：标准里的 index，第几个（pointer）→ 码点，一个 u16，没有的是 0。
#   big5 里 U+20000 以上的都在第 2 平面：存低 16 位，big5_plane2.bin 是一位一个的标记。
# - gb18030_ranges：四字节那部分，每条两个 u32（pointer 从哪起、码点从哪起）。
# - single：单字节的编码，每个 128 个 u16（0x80 起），次序同 labels.txt。cp437 标准里没有（网页不用），从 Python 的编解码表来：老的 zip 要它。
# - labels.txt：一行一个编码：正式的名字、制表符、认的别名（空格隔开）。前 10 行是多字节的，次序同 Charset。
import json, os, struct, sys, urllib.request

BASE = 'https://encoding.spec.whatwg.org/'
CACHE = os.path.join('basalt-out', 'whatwg-encoding')
OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join('std', 'core', 'text', 'charset')
MANY = ['UTF-8', 'UTF-16LE', 'UTF-16BE', 'GBK', 'gb18030', 'Big5', 'Shift_JIS', 'EUC-JP', 'ISO-2022-JP', 'EUC-KR']


def get(name):
    path = os.path.join(CACHE, name)
    if not os.path.exists(path):
        os.makedirs(CACHE, exist_ok=True)
        with urllib.request.urlopen(BASE + name) as r, open(path, 'wb') as f:
            f.write(r.read())
    with open(path, encoding='utf-8') as f:
        return json.load(f)


def put(name, data):
    with open(os.path.join(OUT, name), 'wb') as f:
        f.write(data)
    print(f'{name}: {len(data)}')


def words(xs):
    return struct.pack(f'<{len(xs)}H', *[(x or 0) & 0xffff for x in xs])


def main():
    os.makedirs(OUT, exist_ok=True)
    index = get('indexes.json')
    labels = {e['name']: e['labels'] for h in get('encodings.json') for e in h['encodings']}
    for name in ['gb18030', 'big5', 'jis0208', 'jis0212', 'euc-kr']:
        xs = index[name]
        assert all(x is None or 0 < x <= 0xffff or (name == 'big5' and x >> 16 == 2) for x in xs), name
        put(name.replace('-', '_') + '.bin', words(xs))
    plane2 = bytearray((len(index['big5']) + 7) // 8)
    for i, x in enumerate(index['big5']):
        if x and x > 0xffff:
            plane2[i // 8] |= 1 << i % 8
    put('big5_plane2.bin', bytes(plane2))
    put('gb18030_ranges.bin', b''.join(struct.pack('<II', *r) for r in index['gb18030-ranges']))

    # ISO-8859-8-I 和 ISO-8859-8 的表一样（差在从左往右还是从右往左存），别名并过去；replacement、x-user-defined 不是给人用的编码
    single = [n for n in labels if n.lower() in index and n not in MANY]
    labels['ISO-8859-8'] = labels['ISO-8859-8'] + labels['ISO-8859-8-I']
    labels['IBM437'] = ['ibm437', 'cp437', '437', 'cspc8codepage437']
    table = {n: index[n.lower()] for n in single}
    single.insert(0, 'IBM437')
    table['IBM437'] = [ord(bytes([b]).decode('cp437')) for b in range(128, 256)]
    single.sort(key=lambda n: (n != 'windows-1252', not n.startswith('windows'), n.lower().split('-')[0], int(n.split('-')[-1]) if n.split('-')[-1].isdigit() else 0))
    put('single.bin', b''.join(words(table[n]) for n in single))
    labels['GBK'] = labels['GBK'] + ['cp936', 'ms936', '936']
    labels['Shift_JIS'] = labels['Shift_JIS'] + ['cp932', '932']
    labels['Big5'] = labels['Big5'] + ['cp950', '950']
    labels['EUC-KR'] = labels['EUC-KR'] + ['cp949', 'ms949', '949', 'uhc']
    lines = []
    for n in MANY + single:
        seen = dict.fromkeys(x for x in labels[n] if x != n.lower())
        lines.append(f"{n}\t{' '.join(seen)}\n")
    put('labels.txt', ''.join(lines).encode())
    print('pub const Charset:', ', '.join(n.lower().replace('-', '_') for n in MANY + single))


main()
