// 规格 L 7、L 8：字符、字符串、插值字符串
const a = "原样 { 花括号 } 是文字";
const b = '中';
const c = 'ab';                 // #error(L004): exactly one code point
const d = "\q";                 // #error(L005): unknown escape
const e = $"共 {n} 项，{{字面的花括号}}";
const f = $"按 {Kbd("Ctrl N")} 新建，合计 {sum:.2}";
const g = $"多出来的 } 号";        // #error(L006): unmatched '}'
const h =
    \\第一行
    \\第二行
;
