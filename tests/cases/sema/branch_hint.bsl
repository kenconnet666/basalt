// #branch_hint 的位置和实参（syntax.md 第 11 节）：只能是 if / else、switch 的分支、catch、orelse 的块的第一句；
// 实参是 .likely / .unlikely / .cold / .unpredictable；两边的提示不能说反了（都 likely、都 unlikely）
fn f(x: i32) i32 {
    #branch_hint(.cold); // #error(S002): goes first in the block of an if / else
    if (x > 0) {
        const y = x + 1;
        #branch_hint(.likely); // #error(S002): goes first in the block of an if / else
        return y;
    }
    if (x < -5) {
        #branch_hint(.often); // #error(S002): takes .likely, .unlikely, .cold or .unpredictable
        return 1;
    }
    if (x == -1) { // #error(S002): the branch hints of the two sides say opposite things
        #branch_hint(.likely);
        return 2;
    } else {
        #branch_hint(.likely);
        return 3;
    }
}

const E = error{bad};

fn g(x: i32) !i32 {
    if (x < 0) return error.bad;
    return x;
}

// 用得对的：if / else、switch 的分支、catch、orelse 的块，#unpredictable 当条件
fn ok(x: i32, o: ?i32) i32 {
    var r: i32 = 0;
    if (x > 100) {
        #branch_hint(.unlikely);
        r = 1;
    } else {
        #branch_hint(.likely);
        r = 2;
    }
    switch (x) {
        0 => {
            #branch_hint(.cold);
            r += 1;
        },
        else => {},
    }
    const v = g(x) catch {
        #branch_hint(.cold);
        return -1;
    };
    const w = o;
    if (w == null) {
        #branch_hint(.unlikely);
        return -2;
    }
    return r + v + w + (if (#unpredictable(x < w)) x else w);
}

pub fn main() void {
    _ = f(1);
    _ = ok(1, 2);
}
