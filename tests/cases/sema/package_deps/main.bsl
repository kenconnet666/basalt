// 依赖的包的编译期检查：没转出的模块看不见、不是 pub 的、不认识的包
import lib.hidden; // #error(S012): module 'lib' has no 'hidden'
import lib.hidden.h; // #error(S004): doesn't export a module 'hidden'
import lib.{secret}; // #error(S017): 'secret' is not pub
import lib.{shown};
import lib.deeper.{thing}; // #error(S004): doesn't export a module 'deeper'
import nope.x; // #error(S004): unknown package 'nope'
import fam.one.{one};
import fam.two.{two}; // #error(S004): add "fam.two": { "path": "../_deps/fam/two" }

pub fn main() void {
    _ = shown();
    one();
}
