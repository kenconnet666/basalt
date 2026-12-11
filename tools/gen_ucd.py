# 从 Unicode 字符数据库（UCD）生成 std.core.text 用的表（std/core/text/*.bin，#embed_file 进 std/core/text/index.bsl）。
# 用法：python tools/gen_ucd.py（在仓库根目录跑）；UCD 的文件下载到 basalt-out/ucd-<版本>/（不进 git），生成的表进 git。
#
# 表都是小端的二进制，三种格式：
# - 区间表（gcb / width / ccc / gc / script）：每条 8 字节，u32 lo、u32 (hi | 值 << 21)；按 lo 排好、不重叠，没列的码点是值 0；查的时候二分。
# - 映射表（decomp / kdecomp / lower / upper / fold）：u32 条数 n；n 条 8 字节的 u32 码点、u32 (起点 << 8 | 个数)，按码点排好；后面是 u32 的码点池。
# - 组合表（comp）：每条 12 字节，u32 第一个、u32 第二个、u32 合成的；按（第一个，第二个）排好。
# - 名字表（script_names）：文字的名字（Scripts.txt 里的长名字，同 RE2 的 \p{Greek}），一行一个，第 k 行是 script.bin 里的值 k + 1。
# 谚文音节（AC00..D7A3）的分解、组合按算法做，不在表里。
import os, struct, sys, urllib.request

VERSION = '17.0.0'
BASE = f'https://www.unicode.org/Public/{VERSION}/ucd/'
FILES = {
    'UnicodeData.txt': 'UnicodeData.txt',
    'EastAsianWidth.txt': 'EastAsianWidth.txt',
    'DerivedCoreProperties.txt': 'DerivedCoreProperties.txt',
    'DerivedNormalizationProps.txt': 'DerivedNormalizationProps.txt',
    'SpecialCasing.txt': 'SpecialCasing.txt',
    'CaseFolding.txt': 'CaseFolding.txt',
    'GraphemeBreakProperty.txt': 'auxiliary/GraphemeBreakProperty.txt',
    'GraphemeBreakTest.txt': 'auxiliary/GraphemeBreakTest.txt',
    'NormalizationTest.txt': 'NormalizationTest.txt',
    'emoji-data.txt': 'emoji/emoji-data.txt',
    'Scripts.txt': 'Scripts.txt',
}
CACHE = os.path.join('basalt-out', f'ucd-{VERSION}')
OUT = os.path.join('std', 'core', 'text')

# 字素的断开属性（UAX #29）：值的低 4 位；第 4 位是 Extended_Pictographic；第 5、6 位是 InCB（印度文字的连写）
GCB = {'Other': 0, 'CR': 1, 'LF': 2, 'Control': 3, 'Extend': 4, 'ZWJ': 5, 'Regional_Indicator': 6, 'Prepend': 7,
       'SpacingMark': 8, 'L': 9, 'V': 10, 'T': 11, 'LV': 12, 'LVT': 13}
EXT_PICT = 1 << 4
INCB = {'Consonant': 1 << 5, 'Linker': 2 << 5, 'Extend': 3 << 5}

# 一般类别：值是下面的下标（0 是 Cn，没分配的码点不在表里）；顺序和 std.core.text.Category 一样
GC = ['Cn', 'Lu', 'Ll', 'Lt', 'Lm', 'Lo', 'Mn', 'Mc', 'Me', 'Nd', 'Nl', 'No', 'Pc', 'Pd', 'Ps', 'Pe', 'Pi', 'Pf', 'Po',
      'Sm', 'Sc', 'Sk', 'So', 'Zs', 'Zl', 'Zp', 'Cc', 'Cf', 'Cs', 'Co']


def fetch():
    os.makedirs(CACHE, exist_ok=True)
    for name, rel in FILES.items():
        path = os.path.join(CACHE, name)
        if not os.path.exists(path):
            print('download', rel)
            with urllib.request.urlopen(BASE + rel, timeout=60) as r, open(path + '.tmp', 'wb') as f:
                f.write(r.read())
            os.replace(path + '.tmp', path)


def lines(name):
    with open(os.path.join(CACHE, name), encoding='utf-8') as f:
        for line in f:
            line = line.split('#', 1)[0].strip()
            if line:
                yield [x.strip() for x in line.split(';')]


def cp_range(s):
    if '..' in s:
        a, b = s.split('..')
        return int(a, 16), int(b, 16)
    return int(s, 16), int(s, 16)


def unicode_data():
    # 返回 {码点: 字段}；First / Last 成对的区间（汉字、谚文……）展开成同一份字段
    data, first = {}, None
    for f in lines('UnicodeData.txt'):
        cp = int(f[0], 16)
        if f[1].endswith(', First>'):
            first = cp
            continue
        if f[1].endswith(', Last>'):
            for c in range(first, cp + 1):
                data[c] = f
            continue
        data[cp] = f
    return data


def ranges_from(values):
    # {码点: 值}（值非 0）→ 合并相邻、值一样的区间
    out = []
    for cp in sorted(values):
        v = values[cp]
        if out and out[-1][1] == cp - 1 and out[-1][2] == v:
            out[-1][1] = cp
        else:
            out.append([cp, cp, v])
    return out


def write_ranges(name, values):
    rs = ranges_from(values)
    with open(os.path.join(OUT, name), 'wb') as f:
        for lo, hi, v in rs:
            assert v < (1 << 11) and hi < (1 << 21)
            f.write(struct.pack('<II', lo, hi | (v << 21)))
    return len(rs)


def write_map(name, m):
    keys = sorted(m)
    pool, index = [], []
    for k in keys:
        seq = m[k]
        assert 0 < len(seq) < 256
        index.append((k, (len(pool) << 8) | len(seq)))
        pool.extend(seq)
    with open(os.path.join(OUT, name), 'wb') as f:
        f.write(struct.pack('<I', len(keys)))
        for k, v in index:
            f.write(struct.pack('<II', k, v))
        for c in pool:
            f.write(struct.pack('<I', c))
    return len(keys)


def main():
    fetch()
    os.makedirs(OUT, exist_ok=True)
    data = unicode_data()

    # 字素：GraphemeBreakProperty + emoji 的 Extended_Pictographic + DerivedCoreProperties 的 InCB
    gcb = {}
    for f in lines('GraphemeBreakProperty.txt'):
        lo, hi = cp_range(f[0])
        for c in range(lo, hi + 1):
            gcb[c] = GCB[f[1]]
    for f in lines('emoji-data.txt'):
        if f[1] == 'Extended_Pictographic':
            lo, hi = cp_range(f[0])
            for c in range(lo, hi + 1):
                gcb[c] = gcb.get(c, 0) | EXT_PICT
    for f in lines('DerivedCoreProperties.txt'):
        if f[1] == 'InCB':
            lo, hi = cp_range(f[0])
            for c in range(lo, hi + 1):
                gcb[c] = gcb.get(c, 0) | INCB[f[2]]

    # 终端里的宽度：值 1 是零宽（组合符号 Mn / Me、格式字符 Cf 除了软连字符、谚文的中声和终声），值 2 是占两列（东亚宽度 W / F），
    # 没列的占一列；控制字符在代码里判（C0、C1 是零宽）
    width = {}
    for f in lines('EastAsianWidth.txt'):
        if f[1] in ('W', 'F'):
            lo, hi = cp_range(f[0])
            for c in range(lo, hi + 1):
                width[c] = 2
    for cp, f in data.items():
        if f[2] in ('Mn', 'Me') or (f[2] == 'Cf' and cp != 0x00AD):
            width[cp] = 1
    for c in list(range(0x1160, 0x1200)) + list(range(0xD7B0, 0xD800)):
        width[c] = 1

    # 规范组合类
    ccc = {cp: int(f[3]) for cp, f in data.items() if int(f[3]) != 0}

    # 规范分解（递归展开到底）；兼容分解（<…> 开头的）不要
    raw = {}
    for cp, f in data.items():
        if f[5] and not f[5].startswith('<'):
            raw[cp] = [int(x, 16) for x in f[5].split()]

    def full(cp):
        if cp not in raw:
            return [cp]
        out = []
        for c in raw[cp]:
            out.extend(full(c))
        return out
    decomp = {cp: full(cp) for cp in raw}

    # 兼容分解（NFKC / NFKD）：规范的和 <…> 开头的都用、递归展开到底；只留和规范分解不一样的（查的时候先查它、没有再查 decomp）
    kraw = {}
    for cp, f in data.items():
        if f[5]:
            kraw[cp] = [int(x, 16) for x in f[5].split() if not x.startswith('<')]

    def kfull(cp):
        if cp not in kraw:
            return [cp]
        out = []
        for c in kraw[cp]:
            out.extend(kfull(c))
        return out
    kdecomp = {}
    for cp in kraw:
        k = kfull(cp)
        if k != decomp.get(cp, [cp]):
            kdecomp[cp] = k

    # 组合对：分解是两个码点、不在 Full_Composition_Exclusion 里的
    excluded = set()
    for f in lines('DerivedNormalizationProps.txt'):
        if f[1] == 'Full_Composition_Exclusion':
            lo, hi = cp_range(f[0])
            excluded.update(range(lo, hi + 1))
    comp = sorted((seq[0], seq[1], cp) for cp, seq in raw.items() if len(seq) == 2 and cp not in excluded)

    # 大小写：UnicodeData 的简单映射，SpecialCasing 里没有条件的整串映射盖上去（ß → SS 这类）
    lower, upper = {}, {}
    for cp, f in data.items():
        if f[13]:
            lower[cp] = [int(f[13], 16)]
        if f[12]:
            upper[cp] = [int(f[12], 16)]
    for f in lines('SpecialCasing.txt'):
        if len(f) > 4 and f[4]:
            continue  # 有条件的（Final_Sigma、语言相关）不要
        cp = int(f[0], 16)
        lo = [int(x, 16) for x in f[1].split()]
        up = [int(x, 16) for x in f[3].split()]
        if lo != [cp]:
            lower[cp] = lo
        elif cp in lower:
            del lower[cp]
        if up != [cp]:
            upper[cp] = up
        elif cp in upper:
            del upper[cp]
    # 大小写折叠：C（通用）和 F（整串）
    fold = {}
    for f in lines('CaseFolding.txt'):
        if f[1] in ('C', 'F'):
            fold[int(f[0], 16)] = [int(x, 16) for x in f[2].split()]

    # 一般类别、文字（正则的 \p{…}、text.category / text.script）
    gc = {cp: GC.index(f[2]) for cp, f in data.items() if f[2] != 'Cn'}
    names, script = [], {}
    for f in lines('Scripts.txt'):
        if f[1] not in names:
            names.append(f[1])
        lo, hi = cp_range(f[0])
        for c in range(lo, hi + 1):
            script[c] = names.index(f[1]) + 1
    with open(os.path.join(OUT, 'script_names.bin'), 'wb') as f:
        f.write(''.join(name + chr(10) for name in names).encode())

    n = {
        'gc.bin': write_ranges('gc.bin', gc),
        'script.bin': write_ranges('script.bin', script),
        'gcb.bin': write_ranges('gcb.bin', gcb),
        'width.bin': write_ranges('width.bin', width),
        'ccc.bin': write_ranges('ccc.bin', ccc),
        'decomp.bin': write_map('decomp.bin', decomp),
        'kdecomp.bin': write_map('kdecomp.bin', kdecomp),
        'lower.bin': write_map('lower.bin', lower),
        'upper.bin': write_map('upper.bin', upper),
        'fold.bin': write_map('fold.bin', fold),
    }
    with open(os.path.join(OUT, 'comp.bin'), 'wb') as f:
        for a, b, c in comp:
            f.write(struct.pack('<III', a, b, c))
    n['comp.bin'] = len(comp)
    n['script_names.bin'] = len(names)
    for k, v in n.items():
        print(f'{k}: {v} entries, {os.path.getsize(os.path.join(OUT, k))} bytes')


if __name__ == '__main__':
    sys.exit(main())
