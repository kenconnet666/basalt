"""随机挑几个顶层的声明挪到同一个文件夹里的另一个文件（basalt mv --names），挪完查整个包：一条错都不该有，挪不了的要说为什么。

    python -X utf8 tools/check/move_names.py --exe build/win-debug/basalt.exe --times 60 --seed 1 --jobs 3

拿 selfhost 和 std 的一份拷贝（已提交的那版）做，每次挪完还原。一次几秒，--jobs 份拷贝一起跑。2026-12-30 加的：头一遍 150 次里
4 次挪坏了（局部变量撞上那边模块级的名字、index.bsl 转出着同名的、两边各有一个 Open），都改成挪之前就说挪不了。
"""
import argparse
import collections
import concurrent.futures
import os
import pathlib
import random
import re
import subprocess
import sys
import tarfile
import tempfile
import io

ROOT = pathlib.Path(__file__).resolve().parents[2]
DECL = re.compile(r'(?m)^(?:pub )?(?:fn|const|var) ([A-Za-z_]\w*)')


class Copy:
    def __init__(self, folder, exe):
        self.home, self.exe, self.package = folder, exe, folder / 'selfhost'
        self.env = dict(os.environ, BASALT_DAEMON='0', BASALT_HOME=str(folder))
        self.files = [f for f in sorted(self.package.rglob('*.bsl'))]

    def run(self, *args):
        p = subprocess.run([self.exe, *map(str, args)], capture_output=True, encoding='utf-8', errors='backslashreplace',
                           env=self.env, stdin=subprocess.DEVNULL, timeout=600)
        return p.returncode, p.stdout + p.stderr

    def once(self, rnd):
        """挪一次：(挪坏了的几条错, 说挪不了的原因)"""
        file = rnd.choice(self.files)
        names = [x for x in DECL.findall(file.read_text('utf-8')) if x != 'main']
        if len(names) < 3:
            return None, None
        if rnd.random() < .5:
            i = rnd.randrange(len(names))
            pick = [names[i] + '..' + names[min(len(names) - 1, i + rnd.randrange(1, 12))]]
        else:
            pick = rnd.sample(names, min(len(names), rnd.randrange(1, 5)))
        beside = [f for f in file.parent.glob('*.bsl') if f != file and f.name.count('.') == 1 and f.name != 'index.bsl']
        to = rnd.choice(beside) if beside and rnd.random() < .4 else file.parent / 'zz_new.bsl'
        before = {f: f.read_bytes() for f in file.parent.glob('*.bsl')}
        try:
            code, out = self.run('mv', file, to, '--names=' + ','.join(pick))
            if code:
                why = re.sub(r"'[^']*'", "'…'", out.strip().split('\n')[-1].split(': ', 2)[-1])
                return None, re.sub(r'\S+\.bsl', '….bsl', why)
            code, out = self.run('check', self.package)
            wrong = [x for x in out.split('\n') if 'error[' in x]
            if not wrong and not code:
                return None, None
            return f'{file.relative_to(self.home)} -> {to.name}: {",".join(pick)}\n    ' + '\n    '.join(x[:220] for x in wrong[:4]), None
        finally:
            for f in file.parent.glob('*.bsl'):
                if f not in before:
                    f.unlink()
            for f, text in before.items():
                if f.read_bytes() != text:
                    f.write_bytes(text)


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--exe', required=True)
    p.add_argument('--times', type=int, default=60)
    p.add_argument('--seed', type=int, default=1)
    p.add_argument('--jobs', type=int, default=3)
    o = p.parse_args()
    exe = str(pathlib.Path(o.exe).resolve())
    packed = subprocess.run(['git', 'archive', 'HEAD', 'selfhost', 'std'], cwd=ROOT, capture_output=True, check=True).stdout
    bad, why = [], collections.Counter()

    def work(k):
        with tempfile.TemporaryDirectory(prefix='basalt-move-') as t:
            tarfile.open(fileobj=io.BytesIO(packed)).extractall(t, filter='data')
            c, rnd = Copy(pathlib.Path(t).resolve(), exe), random.Random(o.seed * 1000 + k)
            for _ in range(o.times // o.jobs):
                wrong, said = c.once(rnd)
                if said:
                    why[said] += 1
                if wrong:
                    bad.append(wrong)
                    print('BAD', wrong, flush=True)

    with concurrent.futures.ThreadPoolExecutor(o.jobs) as pool:
        for r in pool.map(work, range(o.jobs)):
            pass
    for x, n in why.most_common():
        print(f'{n:4} {x}')
    print(f'{o.times // o.jobs * o.jobs} moves, {sum(why.values())} refused, {len(bad)} bad')
    sys.exit(1 if bad else 0)


if __name__ == '__main__':
    main()
