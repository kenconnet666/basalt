# 从 Unicode 字符数据库（UCD）生成 std.core.text 用的表（std/core/text/ucd/*.bin，#embed_file 进 std/core/text/index.bsl）。
# 用法：python tools/gen/ucd.py（在仓库根目录跑）；UCD 的文件下载到 basalt-out/ucd-<版本>/（不进 git），生成的表进 git。
#
# 表都是小端的二进制，三种格式：
# - 值表（gcb / wb / lb / width / ccc / gc / script / bidi / emoji）：每个码点一个字节的值，三级：u32 第三级从哪开始；0x880 个 u8（码点 >> 9 → 第二级的第几块）；
#   第二级每块 32 个 u16（再看 5 位 → 第三级的第几块）；第三级每块 16 个 u8（低 4 位 → 值）。查一次读三个数，没列的码点是 0。
# - 区间表（gc_ranges / script_ranges，内容同上）：每条 8 字节，u32 lo、u32 (hi | 值 << 21)，按 lo 排好；给要整张走一遍的用。
# - 映射表（decomp / decomp1 / kdecomp / lower / upper / fold / bracket / mirror）：u32 条数 n；n 条 8 字节的 u32 码点、u32 (起点 << 8 | 个数)，按码点排好；后面是 u32 的码点池。
# - 组合表（comp）：每条 12 字节，u32 第一个、u32 第二个、u32 合成的；按（第一个，第二个）排好。
# - 名字表（script_names）：文字的名字（Scripts.txt 里的长名字，同 RE2 的 \p{Greek}），一行一个，第 k 行是 script.bin 里的值 k + 1。
# - 代码表（script_codes）：同样的次序，每个文字四个字母的代码（ISO 15924：Latn、Hani；OpenType、BCP 47 用的就是它），一个接一个。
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
    'WordBreakProperty.txt': 'auxiliary/WordBreakProperty.txt',
    'WordBreakTest.txt': 'auxiliary/WordBreakTest.txt',
    'LineBreak.txt': 'LineBreak.txt',
    'LineBreakTest.txt': 'auxiliary/LineBreakTest.txt',
    'NormalizationTest.txt': 'NormalizationTest.txt',
    'emoji-data.txt': 'emoji/emoji-data.txt',
    'Scripts.txt': 'Scripts.txt',
    'PropertyValueAliases.txt': 'PropertyValueAliases.txt',
    'BidiMirroring.txt': 'BidiMirroring.txt',
    'DerivedBidiClass.txt': 'extracted/DerivedBidiClass.txt',
    'BidiBrackets.txt': 'BidiBrackets.txt',
    'BidiTest.txt': 'BidiTest.txt',
    'BidiCharacterTest.txt': 'BidiCharacterTest.txt',
}
CACHE = os.path.join('basalt-out', f'ucd-{VERSION}')
OUT = os.path.join('std', 'core', 'text', 'ucd')

# 字素的断开属性（UAX #29）：值的低 4 位；第 4 位是 Extended_Pictographic；第 5、6 位是 InCB（印度文字的连写）
GCB = {'Other': 0, 'CR': 1, 'LF': 2, 'Control': 3, 'Extend': 4, 'ZWJ': 5, 'Regional_Indicator': 6, 'Prepend': 7,
       'SpacingMark': 8, 'L': 9, 'V': 10, 'T': 11, 'LV': 12, 'LVT': 13}
EXT_PICT = 1 << 4
INCB = {'Consonant': 1 << 5, 'Linker': 2 << 5, 'Extend': 3 << 5}

# 词的断开属性（UAX #29）：值的低 5 位；第 5 位是 Extended_Pictographic（WB3c 用）
WB = {'Other': 0, 'CR': 1, 'LF': 2, 'Newline': 3, 'Extend': 4, 'ZWJ': 5, 'Regional_Indicator': 6, 'Format': 7,
      'Katakana': 8, 'Hebrew_Letter': 9, 'ALetter': 10, 'Single_Quote': 11, 'Double_Quote': 12, 'MidNumLet': 13,
      'MidLetter': 14, 'MidNum': 15, 'Numeric': 16, 'ExtendNumLet': 17, 'WSegSpace': 18}
WB_EXT_PICT = 1 << 5

# 换行的类（UAX #14）：LB1 在这里就解析好（AI / SG / XX → AL、SA → Mn / Mc 的是 CM 别的是 AL；CJ 留着、运行时按选项定 NS 还是 ID），
# 值的低 6 位是下面的下标（顺序和 std.core.text 的 Lb 一样）；第 6 位是 $EastAsian（East_Asian_Width 是 F / W / H），第 7 位是 Extended_Pictographic
LB = ['AL', 'BK', 'CR', 'LF', 'NL', 'SP', 'ZW', 'ZWJ', 'CM', 'WJ', 'GL', 'CL', 'CP', 'EX', 'IS', 'SY', 'OP', 'QU', 'NS', 'B2',
      'BA', 'BB', 'HY', 'HH', 'CB', 'IN', 'NU', 'PR', 'PO', 'HL', 'ID', 'EB', 'EM', 'JL', 'JV', 'JT', 'H2', 'H3', 'RI', 'AK',
      'AP', 'AS', 'VF', 'VI', 'CJ']
LB_EA = 1 << 6
LB_PICT = 1 << 7
# 没列出的码点是 XX / N：文件头注释里说的未分配的默认区间（ID / PR / W）文件里都写明了（Cn 的那些行），
# 不再另外套一遍（套了反而错：LineBreakTest 把 <reserved-1F8FF> 当 XX）

# 一般类别：值是下面的下标（0 是 Cn，没分配的码点不在表里）；顺序和 std.core.text.Category 一样
GC = ['Cn', 'Lu', 'Ll', 'Lt', 'Lm', 'Lo', 'Mn', 'Mc', 'Me', 'Nd', 'Nl', 'No', 'Pc', 'Pd', 'Ps', 'Pe', 'Pi', 'Pf', 'Po',
      'Sm', 'Sc', 'Sk', 'So', 'Zs', 'Zl', 'Zp', 'Cc', 'Cf', 'Cs', 'Co']

# 双向类别（UAX #9）：值是下面的下标（0 是 L，不进表）；顺序和 std.core.text.bidi.Class 一样
BIDI = ['L', 'R', 'AL', 'EN', 'ES', 'ET', 'AN', 'CS', 'NSM', 'BN', 'B', 'S', 'WS', 'ON', 'LRE', 'LRO', 'RLE', 'RLO', 'PDF',
        'LRI', 'RLI', 'FSI', 'PDI']
BIDI_LONG = {'Left_To_Right': 'L', 'Right_To_Left': 'R', 'Arabic_Letter': 'AL', 'European_Terminator': 'ET'}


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


def write_ranges(name, values):
    # {码点: 值}（没列的是 0）→ 相邻、值一样的并成一段
    out = []
    for cp in sorted(cp for cp in values if values[cp]):
        if out and out[-1][1] == cp - 1 and out[-1][2] == values[cp]:
            out[-1][1] = cp
        else:
            out.append([cp, cp, values[cp]])
    with open(os.path.join(OUT, name), 'wb') as f:
        for lo, hi, v in out:
            f.write(struct.pack('<II', lo, hi | (v << 21)))
    return len(out)


def write_values(name, values):
    # {码点: 值}（没列的是 0）→ 三级表：码点的高 12 位、中 5 位、低 4 位；一样的块只存一份
    assert max(values.values()) < 256
    def share(xs, n):
        blocks = {}
        index = [blocks.setdefault(tuple(xs[i:i + n]), len(blocks)) for i in range(0, len(xs), n)]
        return index, [x for block in blocks for x in block]
    middle, leaves = share([values.get(cp, 0) for cp in range(0x110000)], 16)
    top, middle = share(middle, 32)
    assert len(top) == 0x880 and max(top) < 256 and max(middle) < 65536
    with open(os.path.join(OUT, name), 'wb') as f:
        f.write(struct.pack('<I', 4 + len(top) + 2 * len(middle)))
        f.write(bytes(top) + struct.pack(f'<{len(middle)}H', *middle) + bytes(leaves))
    return len(values)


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

    # 词：WordBreakProperty + emoji 的 Extended_Pictographic
    wb = {}
    for f in lines('WordBreakProperty.txt'):
        lo, hi = cp_range(f[0])
        for c in range(lo, hi + 1):
            wb[c] = WB[f[1]]
    for f in lines('emoji-data.txt'):
        if f[1] == 'Extended_Pictographic':
            lo, hi = cp_range(f[0])
            for c in range(lo, hi + 1):
                wb[c] = wb.get(c, 0) | WB_EXT_PICT

    # 换行：LineBreak、East_Asian_Width 的 F / W / H、Extended_Pictographic
    raw_lb = {}
    for f in lines('LineBreak.txt'):
        lo, hi = cp_range(f[0])
        for c in range(lo, hi + 1):
            raw_lb[c] = f[1]
    east_asian = set()
    for f in lines('EastAsianWidth.txt'):
        if f[1] in ('F', 'W', 'H'):
            lo, hi = cp_range(f[0])
            east_asian.update(range(lo, hi + 1))
    pict = set()
    for f in lines('emoji-data.txt'):
        if f[1] == 'Extended_Pictographic':
            lo, hi = cp_range(f[0])
            pict.update(range(lo, hi + 1))
    lb = {}
    for c in set(raw_lb) | east_asian | pict:
        v = raw_lb.get(c, 'XX')
        if v in ('AI', 'SG', 'XX'):
            v = 'AL'
        elif v == 'SA':
            v = 'CM' if c in data and data[c][2] in ('Mn', 'Mc') else 'AL'
        val = LB.index(v) | (LB_EA if c in east_asian else 0) | (LB_PICT if c in pict else 0)
        if val:
            lb[c] = val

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
    short = {f[2]: f[1] for f in lines('PropertyValueAliases.txt') if f[0] == 'sc'}
    with open(os.path.join(OUT, 'script_codes.bin'), 'wb') as f:
        f.write(''.join(short[name] for name in names).encode())

    # 表情（UTS #51）：1 是默认就按表情显示的（Emoji_Presentation），2 是能画成图的（Extended_Pictographic），可以都有
    emoji = {}
    for f in lines('emoji-data.txt'):
        bit = {'Emoji_Presentation': 1, 'Extended_Pictographic': 2}.get(f[1])
        if bit:
            lo, hi = cp_range(f[0])
            for c in range(lo, hi + 1):
                emoji[c] = emoji.get(c, 0) | bit

    # 双向类别：没分配的码点按所在的区间有默认值（文件头 @missing 的那几行，后面的盖前面的），再盖上写明的
    bidi = {}
    with open(os.path.join(CACHE, 'DerivedBidiClass.txt'), encoding='utf-8') as f:
        for line in f:
            if line.startswith('# @missing:'):
                rng, name = (x.strip() for x in line[len('# @missing:'):].split(';'))
                lo, hi = cp_range(rng)
                for c in range(lo, hi + 1) if lo else ():
                    bidi[c] = BIDI.index(BIDI_LONG[name])
    for f in lines('DerivedBidiClass.txt'):
        lo, hi = cp_range(f[0])
        for c in range(lo, hi + 1):
            bidi[c] = BIDI.index(f[1])
    bidi = {c: v for c, v in bidi.items() if v}

    # 配对括号：每个括号 → 它那一对的开括号（规范等价的归到一起：〈 U+2329 和 〈 U+3008）、自己是不是开的
    bracket = {}
    for f in lines('BidiBrackets.txt'):
        cp, other = int(f[0], 16), int(f[1], 16)
        if f[2] != 'n':
            bracket[cp] = [full(cp if f[2] == 'o' else other)[0], 1 if f[2] == 'o' else 0]

    # 镜像：从右往左排时换成哪个字（( → )）；拆一步的规范分解（整形、输入法要一步一步拆，decomp 是拆到底的）
    mirror = {int(f[0], 16): [int(f[1], 16)] for f in lines('BidiMirroring.txt')}

    n = {
        'mirror.bin': write_map('mirror.bin', mirror),
        'decomp1.bin': write_map('decomp1.bin', {c: v for c, v in raw.items() if v != decomp[c]}),
        'emoji.bin': write_values('emoji.bin', emoji),
        'bidi.bin': write_values('bidi.bin', bidi),
        'bracket.bin': write_map('bracket.bin', bracket),
        'gc.bin': write_values('gc.bin', gc),
        'script.bin': write_values('script.bin', script),
        'gc_ranges.bin': write_ranges('gc_ranges.bin', gc),
        'script_ranges.bin': write_ranges('script_ranges.bin', script),
        'gcb.bin': write_values('gcb.bin', gcb),
        'wb.bin': write_values('wb.bin', wb),
        'lb.bin': write_values('lb.bin', lb),
        'width.bin': write_values('width.bin', width),
        'ccc.bin': write_values('ccc.bin', ccc),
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
