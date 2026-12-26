// error 当类型写（错误值的类型是 anyerror）、错误集：各报一句，后面的照常解析
fn code(n: u32) error { // #error(P001): the type of an error value is 'anyerror' (one error is 'error.name')
    return if (n == 1) error.busy else error.gone;
}

const Oops = error{ busy, gone }; // #error(P001): error sets are gone: just 'return error.name;' and write the return type as '!T'

fn one(e: error) void { // #error(P001): the type of an error value is 'anyerror'
    _ = e;
}

fn two() error{ busy }!u32 { // #error(P001): error sets are gone: write '!T'
    return error.busy;
}

pub fn main() !void {
    one(code(2));
    _ = try two();
    const x: u32 = "s"; // #error(S002): expected u32
    _ = x;
}
