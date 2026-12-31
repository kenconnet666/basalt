"""归档和 Python 的 zipfile、tarfile 对拍：我们打的它读，它打的我们读（.tar.zst 自己读自己的）；七万项的走 zip64。

    python -X utf8 tools/check/archive_same.py build/win-debug/basalt.exe [随机种子]
"""
import calendar
import io
import os
import random
import shutil
import subprocess
import sys
import tarfile
import zipfile

PROGRAM = r'''import std.compress;
import std.core.mem;
import std.heap;
import std.io;
import std.io.process;

pub fn main() !void {
    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    const a = arena.allocator();
    const args = (try process.args(a)).list;
    const fs = io.blocking();
    switch (args[1]) {
        "pack" => try compress.pack(fs, a, args[2], args[3]),
        "unpack" => _ = try compress.unpack(fs, a, try io.read_file(fs, a, args[2]), args[3]),
        else => {
            const es = try compress.read_archive(a, try io.read_file(fs, a, args[2]));
            if (es.len != 70000) return error.lost_some;
            try io.write_file(fs, args[3], try compress.zip.write(a, es));
        },
    }
}
'''
work = os.path.abspath("basalt-out/archive_same")
shutil.rmtree(work, ignore_errors=True)
os.makedirs(work + "/src/a/b")
open(work + "/main.bsl", "w", encoding="utf-8", newline="\n").write(PROGRAM)
exe = work + "/main.exe"
subprocess.run([os.path.abspath(sys.argv[1]), "build", work + "/main.bsl", "-o", exe], check=True, stdout=subprocess.DEVNULL)
r = random.Random(int(sys.argv[2]) if len(sys.argv) > 2 else 5)
files = {}
for i in range(60):
    n=r.choice(['a/','a/b/',''])+r.choice(['文件','file','x y','é'])+str(i)+'.dat'
    k=r.randrange(4); size=r.choice([0,1,15,16,1000,70000,400000])
    data=bytes(size) if k==0 else r.randbytes(size) if k==1 else (b'hello world '*(size//12+1))[:size] if k==2 else bytes(r.randrange(4)+65 for _ in range(size))
    files[n]=data; open(work+'/src/'+n,'wb').write(data)
def go(*a):
    p=subprocess.run([exe,*a],capture_output=True); assert p.returncode==0,(a,p.stdout[-500:],p.stderr[-800:])
for ext in ('zip','tar','tar.gz','tar.zst'):
    f=f'{work}/ours.{ext}'; go('pack',work+'/src',f)
    if ext=='zip':
        z=zipfile.ZipFile(f); assert z.testzip() is None; got={i.filename:z.read(i) for i in z.infolist()}
        for i in z.infolist(): assert abs(calendar.timegm(i.date_time+(0,0,0))-os.path.getmtime(work+'/src/'+i.filename))<3,i
    elif ext=='tar.zst': continue
    else:
        t=tarfile.open(f); got={m.name:t.extractfile(m).read() for m in t if m.isfile()}
    assert got==files,(ext,set(files)^set(got))
def same(d):
    got={}
    for root,_,fs in os.walk(d):
        for x in fs: p=os.path.join(root,x); got[os.path.relpath(p,d).replace(os.sep,'/')]=open(p,'rb').read()
    assert got==files,(d,len(got))
with zipfile.ZipFile(work+'/theirs.zip','w',zipfile.ZIP_DEFLATED) as z:
    for n,d in files.items(): z.writestr(n,d)
with tarfile.open(work+'/theirs.tar.gz','w:gz') as t:
    for n,d in files.items(): i=tarfile.TarInfo(n); i.size=len(d); t.addfile(i,io.BytesIO(d))
with zipfile.ZipFile(work+'/many.zip','w') as z:
    for i in range(70000): z.writestr(f'n{i}','')
for f in ('ours.zip','ours.tar','ours.tar.gz','ours.tar.zst','theirs.zip','theirs.tar.gz'):
    go('unpack',work+'/'+f,work+'/out-'+f); same(work+'/out-'+f)
p=subprocess.run([exe,'many',work+'/many.zip',work+'/many2.zip'],capture_output=True); assert p.returncode==0,p.stderr[-500:]
assert len(zipfile.ZipFile(work+'/many2.zip').infolist())==70000
print('ok',len(files),'files, 6 archives, 70000 entries')
