// defer 没有东西可拿：要哪个错误写 errdefer |e|；后面用到 e 的不连带着报
fn f() !void {
    defer |e| _ = #error_name(e); // #error(P001): a 'defer' has nothing to capture: 'errdefer |e| …' gets the error the function leaves with
    return error.x;
}

pub fn main() void { f() catch {}; }
