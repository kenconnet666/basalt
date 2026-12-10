// 规格 L 6：数字
const a = 10_000;
const b = 0xFF_FF;
const c = 1.5e3;
const d = 0x1.8p3;
const e = 16px;  // #error(L003): no unit suffixes
const f = 1__0;  // #error(L003): malformed number
const g = 0b102; // #error(L003): invalid character in number
