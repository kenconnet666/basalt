# 文档的检查（ci.ps1 调）：
# 1. 表格每行的格数要和表头一样——代码里的 | 要写成 \|，不然把格子切开（Markdown 的表格按没转义的 | 分格）；
# 2. 不能有退格符、制表符这类控制字符——Bash 的 heredoc 会把 Python 字符串里的 "\b"、"\t" 吞成控制字符（2026-12-09 踩过三次）；
# 3. 同一个文件里不能有一模一样的两行表格——脚本改文档时整张表重复插了一遍（2026-12-09 plan.md 踩过）；
# 4. 内容都在表格里：表格的行后面紧跟着不是 | 开头的文字，是一行备注断成了几行——表格到那里就断了，后面的成了一大段乱字
#    （2026-12-17 用户指出 plan.md 这样，定的是“都放表格里面”）；
# 5. 文件里的 `](#锚点)` 要有对应的标题或 <a id="锚点">。
# 用法：python tools/check_docs.py（在仓库根目录跑）；有问题时退出码是 1。
import glob, io, pathlib, re, subprocess, sys

SPLIT = re.compile(r'(?<!\\)\|')
SEP = re.compile(r'^\|[\s:|-]+\|\s*$')
CONTROL = re.compile(r'[\x00-\x09\x0b\x0c\x0e-\x1f]')  # 连制表符也算：文档里不用制表符，出现了多半是 \t 被吞了


def cells(line):
    return len(SPLIT.split(line.strip().strip('|')))


def slug(title):
    # GitHub 的标题锚点：小写，去掉字母、数字、空格、- 以外的字符，空格换成 -
    t = re.sub(r'`|\*\*|\[([^\]]*)\]\([^)]*\)', lambda m: m.group(1) or '', title.strip().lower())
    return re.sub(r'[^\w\- ]', '', t).replace(' ', '-')



problems = []
files = sorted(glob.glob('docs/**/*.md', recursive=True) + glob.glob('spec/*.md') + ['AGENTS.md', 'README.md'])
for path in files:
    lines = io.open(path, encoding='utf-8').read().split('\n')
    for n, line in enumerate(lines, 1):
        if CONTROL.search(line):
            problems.append('%s:%d: control character %r' % (path, n, CONTROL.search(line).group()))
    seen = {}
    for n, line in enumerate(lines, 1):
        if line.startswith('| ') and not SEP.match(line) and len(line) > 40:
            if line in seen:
                problems.append('%s:%d: table row repeats line %d' % (path, n, seen[line]))
            seen.setdefault(line, n)
    i = 0
    while i < len(lines):
        if lines[i].startswith('|') and i + 1 < len(lines) and SEP.match(lines[i + 1]):
            header = cells(lines[i])
            j = i + 2
            while j < len(lines) and lines[j].startswith('|'):
                if cells(lines[j]) != header:
                    problems.append('%s:%d: table row has %d cells, header has %d' % (path, j + 1, cells(lines[j]), header))
                j += 1
            i = j
        else:
            i += 1
    # 表格的行后面紧跟着文字（不管表头在不在：断过一次以后后面的行也不成表了）
    for n in range(len(lines) - 1):
        if lines[n].startswith('|') and lines[n + 1].strip() and not lines[n + 1].startswith('|'):
            problems.append('%s:%d: text right after a table row (a row split over several lines breaks the table; keep it in the row)' % (path, n + 2))
    # 文件里的锚点
    anchors = set(re.findall(r'<a id="([^"]+)"></a>', '\n'.join(lines)))
    in_code = False
    for line in lines:
        if line.startswith('```'):
            in_code = not in_code
        elif not in_code and line.startswith('#'):
            anchors.add(slug(line.lstrip('#')))
    for n, line in enumerate(lines, 1):
        for target in re.findall(r'\]\(#([^)]+)\)', line):
            if target not in anchors:
                problems.append('%s:%d: link to #%s, no such heading or anchor in this file' % (path, n, target))

# 编译器自带的属性、内建的说明（selfhost/ide/lang_docs.bsl）是从 docs/syntax.md 生成的：文档改了要重新生成（tools/gen_lang_docs.py）
# 运行时清单的名称直接核对头文件。目标文件的对拍另按 docs/toolchain.md 第 6 节执行。
for script, args in [('gen_lang_docs.py', ['--check']), ('check_runtime_abi.py', [])]:
    command = [sys.executable, str(pathlib.Path(__file__).with_name(script)), *args]
    result = subprocess.run(command, capture_output=True, text=True, encoding='utf-8')
    if result.returncode != 0:
        problems.append(result.stderr.strip() or result.stdout.strip() or f'{script} failed')

for p in problems:
    print(p)
print('check_docs: %d files, %d problems' % (len(files), len(problems)))
sys.exit(1 if problems else 0)
