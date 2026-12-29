// 依赖的包的编译期检查：没转出的模块看不见、不是 pub 的、不认识的包
import lib.hidden; // #error(S012): module 'lib' has no 'hidden'
import lib.hidden.h; // #error(S004): doesn't export a module 'hidden'
import lib.{secret}; // #error(S017): 'secret' is not pub
import lib.{shown};
import lib.deeper.{thing}; // #error(S004): doesn't export a module 'deeper'
import nope.x; // #error(S004): unknown package 'nope'
import fam.one.{one};
import lib.{Only}; // #error(S012): module 'lib' has no 'Only': it's in 'fam.one': 'import fam.one.{Only};'
import lib.{Tint}; // #error(S012): it's in 'lib.colors': 'import lib.colors;', then 'colors.Tint'
import fam.two.{two}; // #error(S004): add "fam.two": { "path": "../_deps/fam/two" }
import fam.three.{three}; // #error(S004): there's no package 'fam.three': "deps" of package.jsonc has 'fam.one'

const S = struct {
    @Mark(.{ .n = 1 }) x: i32 = 0, // #error(S001): unknown attribute 'Mark': the module 'fam.one' exports it
};

pub fn main() void {
    _ = shown();
    one();
}
