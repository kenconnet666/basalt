// #Vector / #Matrix 的编译期检查（syntax.md 第 6.2、6.3 节）：长度、分量的类型；两边的类型、矩阵乘的尺寸；
// 常量下标越界、矩阵要两个下标；#shuffle 的下标、#select 的长度、#reduce 的分量、#identity 要方阵；转换；编译期不算向量；
// #masked_load / #gather 的分量（不收 bool 和不整字节的整数）、下标向量、mask 的长度
const F4 = #Vector(4, f32);
const I4 = #Vector(4, i32);
const M23 = #Matrix(2, 3, f32);
const M33 = #Matrix(3, 3, f32);

const Zero = #Vector(0, f32); // #error(S007): the length of '#Vector' is a constant from 1 to 256
const Slices = #Vector(4, []u8); // #error(S002): '#Vector' holds integers, floats or bool
const Flags = #Matrix(2, 2, bool); // #error(S002): '#Matrix' holds integers or floats
const Huge = #Matrix(32, 32, f32); // #error(S007): '#Matrix' holds at most 256 elements

fn types(a: F4, b: I4, m: M23, n: M33, c: #Vector(8, f32)) void {
    _ = a + c; // #error(S002): expected #Vector(4, f32), found #Vector(8, f32)
    _ = a % 2.0; // #error(S002): '%' needs integers, found f32
    _ = m * m; // #error(S002): can't multiply #Matrix(2, 3, f32) by #Matrix(2, 3, f32): 3 columns against 2 rows
    _ = n * a; // #error(S002): can't multiply #Matrix(3, 3, f32) by #Vector(4, f32): 3 columns against 4 rows
    _ = n == n; // #error(S002): can't compare #Matrix(3, 3, f32)
    _ = b << b; // #error(S002): the shift amount of #Vector(4, i32) is an unsigned integer or a #Vector(4, u32)
    _ = 1.0 as F4; // #error(S002): can't convert
    _ = b as F4;
    _ = a as [4]f32;
    _ = m as #Vector(6, f32);
}

fn indexes(a: F4, m: M33) void {
    _ = a[4]; // #error(S007): index 4 is out of bounds for #Vector(4, f32)
    _ = m[1]; // #error(S002): a matrix takes a row and a column
    _ = m[0, 3]; // #error(S007): column 3 is out of bounds for #Matrix(3, 3, f32)
    _ = a[0, 1]; // #error(S002): a vector takes one index
}

fn builtins(a: F4, b: I4, m: M23, c: #Vector(8, f32)) void {
    _ = #shuffle(a, .{ 0, 4 }); // #error(S007): shuffle index 4 is out of range (0..3)
    _ = #shuffle(a, a, .{ 0, 7 });
    _ = #select(a > 1.0, b, b);
    _ = #select(a > 1.0, c, c); // #error(S002): '#select' needs vectors as long as the mask
    _ = #select(#Vector(4, bool){ true, false, true, false }, a, 0.0);
    _ = #reduce_and(a); // #error(S002): '#reduce_and' takes integer or bool elements
    _ = #reduce_max(b);
    _ = #identity(M23); // #error(S002): '#identity' takes a square matrix
    _ = #transpose(a); // #error(S002): '#transpose' takes a #Matrix
    _ = #checked_add(b, b); // #error(S002): '#checked_add' takes integers
    _ = #splat(F4, true); // #error(S002): expected f32, found bool
    _ = #load(F4, &b); // #error(S002): expected []const f32
}

fn written(x: f32) void {
    _ = M23{ 1, 2, 3, 4, 5, x };
    _ = M23{ .{ 1, 2, 3 }, .{ 4, 5, x } }; // #error(S002): a matrix is written as one list, column by column
    _ = M23{ .{ 1, 2 }, .{ 3, 4 }, .{ 5, x } }; // #error(S002): a matrix is written as one list, column by column
    _ = M23{ 1, 2, 3 }; // #error(S002): #Matrix(2, 3, f32) needs 6 elements, got 3
}

fn strided(xs: []f32, n: M33) void {
    _ = #load(M33, xs, .{ .stride = 2 }); // #error(S007): the stride 2 is shorter than a column (3 rows)
    _ = #load(F4, xs, .{ .stride = 4 }); // #error(S010): only a #Matrix takes '#load' / '#store' options
    #store(xs, n, .{ .step = 4 }); // #error(S010): a matrix's '#load' / '#store' options are '.{ .stride = n }'
    _ = #load(M33, xs, .{ .stride = 3 });
}

fn compound(m: M33, v: F4) void {
    var x = m;
    x *= m; // #error(S002): '*=' on a matrix only scales it
    x *= 2.0;
    var y = v;
    y += 1.0;
    y <<= 1; // #error(S002): '<<' needs integers, found f32
}

fn masked(xs: []f32, bs: []bool, us: []u3) void {
    const m = #Vector(4, bool){ true, true, false, false };
    _ = #masked_load(F4, xs, m);
    _ = #masked_load(#Vector(4, bool), bs, m); // #error(S002): '#masked_load' takes vectors of floats or whole-byte integers
    _ = #masked_load(#Vector(4, u3), us, m); // #error(S002): '#masked_load' takes vectors of floats or whole-byte integers
    _ = #gather(F4, xs, #Vector(2, u32){ 0, 1 }); // #error(S002): the indices of '#gather' are a #Vector(4, integer)
    _ = #gather(F4, xs, F4{ 0, 1, 2, 3 }); // #error(S002): the indices of '#gather' are a #Vector(4, integer)
    #masked_store(xs, F4{ 1, 2, 3, 4 }, #Vector(8, bool){ true, true, true, true, true, true, true, true }); // #error(S002): expected #Vector(4, bool)
}

fn runtime_only() void {
    comptime {
        const xs = [_]f32{ 1, 2, 3, 4 };
        _ = #load(F4, xs[0..]);
        _ = #load(F4, xs[1..]); // #error(S028): a vector of 4 is read or written here, and only 3 are left
    }
}

// 分量：x y z w；超出向量的分量、别的字母报错；常量下标也可以显式书写
fn swizzle_errors(v: #Vector(2, f32)) void {
    _ = v.z; // #error(S012): 'z' is lane 2
    _ = v.q; // #error(S012): has no field 'q'
    _ = v[1];
    _ = "a" ++ v; // #error(S002): '++' joins strings and arrays known when compiling
}

// 给优化器的写法写错了
fn perf_errors(xs: []f32, p: *f32) void {
    @vectorize(.always) // #error(S025): .independent or .require
    for *x in xs { x.* = 0; }
    @float_mode(.quick) // #error(S025): takes .fast or .strict
    for *x in xs { x.* = 1; }
    #assume_aligned(p, 3); // #error(S007): a power of two
    #assume_aligned(1, 8); // #error(S002): takes a pointer or a slice
    #store(xs, #splat(#Vector(4, f32), 1.0), .{ .fast = true }); // #error(S010): '.{ .nontemporal = true }'
}

// #where 的块里只收给向量的赋值、局部常量和套着的 #where；掩码是 bool 向量
fn where_errors(x: #Vector(4, f32), n: f32) f32 {
    var y = x;
    var k: f32 = 0;
    #where (x > y) {
        k = 1; // #error(S002): an assignment goes to a vector of 4 lanes
        return k; // #error(S002): inside '#where' go assignments
    }
    #where (n > 0) { // #error(S002): the mask of '#where' is a bool vector
        y = x;
    }
    return n;
}
