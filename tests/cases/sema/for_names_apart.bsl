// for a in xs, b in ys（Python 的推导式、别的语言里常这么写）：说名字写在一起，后面照样查
pub fn main() void {
    const xs = [_]i32{ 1, 2 };
    const ys = [_]bool{ true, false };
    var sum: i32 = 0;
    for x in xs, y in ys { // #error(P001): the names come first
        if (y) sum += x;
    }
    for x in xs, i in [0..) { // #error(P001): the names come first
        sum += x * i as i32;
    }
    for x, y in xs, ys { sum += if (y) x else 0; }
    _ = sum;
}
