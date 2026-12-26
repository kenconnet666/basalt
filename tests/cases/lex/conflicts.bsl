// 没解决的合并冲突：一处只报一条，照这边的（上面那一半）接着解析；配不上的标记当运算符
fn total(xs: []const u32) u32 {
<<<<<<< HEAD // #error(L012): a merge conflict that isn't settled
    var sum: u32 = 0;
    for x in xs { sum += x; }
    return sum;
=======
    var n: u64 = 0;
    for x in xs { n += x; }
    return n as u32;
>>>>>>> feature/sum
}

<<<<<<< ours // #error(L012): a merge conflict that isn't settled
const width = 80;
||||||| 58b11d1
const width = 72;
=======
const width = 100;
>>>>>>> theirs

const text =
    \\<<<<<<< in a string
    \\=======
    \\>>>>>>> is only text
;
