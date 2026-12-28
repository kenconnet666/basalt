// Go 的写法：一组 import、type … struct、带接收者的方法、go f()、没有值的 switch、空映射；改了参数
import ( // #error(P001): a module is named by its path, without quotes
    "fmt"
    "os"
)

type Shape interface { // #error(P001): a type is declared as a value
    Area() float64
}

const Rect = struct { w: f64, h: f64 };

func (r Rect) Area() float64 { return r.w * r.h } // #error(P001): a method is written inside its type's braces: 'fn Area(r: *const Rect) float64 { … }'

fn grow(n: i32) i32 {
    n += 1; // #error(S009): 'n' is a parameter and can't be changed: copy it into a 'var'
    return n;
}

pub fn main() void {
    const seen = make(map[string]int); // #error(P001): an empty map is 'HashMap(string, int){}' (import std.core.collections.{HashMap})
    go grow(2); // #error(P001): a call runs to its end here: to run it alongside, start a thread
    switch { // #error(P001): a switch takes a value to look at; a row of conditions is 'if (a) { … } else if (b) { … } else { … }'
        case 1 > 0: grow(1);
    }
    _ = grow(1);
}
