// 接口的值上方法名写错：提示它有的方法里相近的（差几个字的、多写了几个词的）
import std.io;

const Shape = interface {
    fn area(self: *Self) f64;
    fn move_by(self: *Self, x: f64) void;
};

fn use(s: Shape) void {
    s.move_byy(1); // #error(S012): Shape has no method 'move_byy'; did you mean 'move_by'?
    _ = s.areas(); // #error(S012): Shape has no method 'areas'; did you mean 'area'?
    _ = s.volume(); // #error(S012): Shape has no method 'volume'
}

pub fn main() !void {
    const fs = io.blocking();
    fs.delete_file("x") catch {}; // #error(S012): Io has no method 'delete_file'; did you mean 'delete'?
    fs.renam("x", "y") catch {}; // #error(S012): Io has no method 'renam'; did you mean 'rename'?
    use(undefined);
}
