// 生成 basics.bsl：vscode-tmgrammar-test 的断言按子串的位置算列号（不用手数空格）。
// 加用例只改下面的 CASES：[源码行, [[子串, 期望的作用域, 第几次出现 = 0, 只标前几个字符 = 子串长度], …]]
import { writeFileSync } from 'node:fs';

const CASES = [
  ['pub fn area(s: Shape) u32 {', [
    ['pub', 'storage.modifier.basalt'],
    ['fn', 'storage.type.function.basalt'],
    ['area', 'entity.name.function.basalt'],
    ['Shape', 'entity.name.type.basalt'],
    ['u32', 'support.type.primitive.basalt'],
  ]],
  ['    return scale(s.w, .twice) +% 0x1.8p3;', [
    ['return', 'keyword.control.flow.basalt'],
    ['scale', 'entity.name.function.call.basalt'],
    ['w', 'variable.other.member.basalt'],
    ['.twice', 'punctuation.accessor.basalt', 0, 1],
    ['twice', 'constant.other.enum.basalt'],
    ['+%', 'keyword.operator.arithmetic.basalt'],
    ['0x1.8p3', 'constant.numeric.float.hexadecimal.basalt'],
  ]],
  ['}', []],
  ['const msg = $"n={n:>4} {{ \\t \\q";', [
    ['const', 'storage.type.basalt'],
    ['$"', 'string.quoted.double.interpolated.basalt punctuation.definition.string.begin.basalt'],
    ['{n', 'meta.interpolation.basalt punctuation.section.interpolation.begin.basalt', 0, 1],
    ['n:', 'meta.interpolation.basalt source.basalt.embedded', 0, 1],
    [':', 'punctuation.separator.format.basalt'],
    ['>4', 'constant.other.format-spec.basalt'],
    ['} ', 'punctuation.section.interpolation.end.basalt', 0, 1],
    ['{{', 'constant.character.escape.basalt'],
    ['\\t', 'constant.character.escape.basalt'],
    ['\\q', 'invalid.illegal.unrecognized-escape.basalt'],
  ]],
  ['const s = $"a {f("x")} {.{ .k = 1 }}";', [
    ['f', 'meta.interpolation.basalt entity.name.function.call.basalt'],
    ['"x"', 'meta.interpolation.basalt string.quoted.double.basalt'],
    ['k', 'meta.interpolation.basalt constant.other.enum.basalt'],
    ['}}"', 'meta.interpolation.basalt punctuation.section.braces.end.basalt', 0, 1],
    ['}"', 'punctuation.section.interpolation.end.basalt', 0, 1],
    ['"', 'string.quoted.double.interpolated.basalt punctuation.definition.string.end.basalt', 3],
  ]],
  // 注释：不分普通注释和文档注释，行首的块标签和 `代码` 都标出
  ['// doc', [['// doc', 'comment.line.double-slash.basalt']]],
  ['// @param old 旧的 `xs`', [
    ['@param', 'comment.line.double-slash.basalt storage.type.class.jsdoc.basalt'],
    ['old', 'comment.line.double-slash.basalt variable.other.jsdoc.basalt'],
    ['`xs`', 'comment.line.double-slash.basalt markup.inline.raw.basalt'],
  ]],
  ['// @returns 新的', [['@returns', 'comment.line.double-slash.basalt storage.type.class.jsdoc.basalt']]],
  ['// @error missing 文件不在', [
    ['@error', 'comment.line.double-slash.basalt storage.type.class.jsdoc.basalt'],
    ['missing', 'comment.line.double-slash.basalt variable.other.jsdoc.basalt'],
  ]],
  ['// @see Vec2.len2', [
    ['@see', 'comment.line.double-slash.basalt storage.type.class.jsdoc.basalt'],
    ['Vec2.len2', 'comment.line.double-slash.basalt variable.other.jsdoc.basalt'],
  ]],
  ['// @example', [['@example', 'comment.line.double-slash.basalt storage.type.class.jsdoc.basalt']]],
  // 块注释：单独一行的 //* 到单独一行的 *//，能嵌套；块里的块标签、const 都是注释；关上以后又是代码；//* 后面跟了字的是行注释
  ['//*', [['//*', 'comment.block.basalt']]],
  ['@param w 宽', [
    ['@param', 'comment.block.basalt storage.type.class.jsdoc.basalt'],
    ['w', 'comment.block.basalt variable.other.jsdoc.basalt'],
  ]],
  ['    //*', [['//*', 'comment.block.basalt comment.block.basalt']]],
  ['const inner = 1;', [['const', 'comment.block.basalt comment.block.basalt']]],
  ['    *//', [['*//', 'comment.block.basalt comment.block.basalt']]],
  ['const still = 2;', [['const', 'comment.block.basalt - storage.type.basalt']]],
  ['*//', [['*//', 'comment.block.basalt']]],
  ['const x = 1; //* 行注释', [
    ['const', 'storage.type.basalt'],
    ['//*', 'comment.line.double-slash.basalt'],
  ]],
  ['@orm.column(.length = 50) id: i64,', [ // 限定名的注解整个是注解的颜色
    ['@orm.column', 'storage.type.annotation.basalt'],
    ['i64', 'support.type.primitive.basalt'],
  ]],
  ['@min_len(1) title: []const u8 = #embed_file("x");', [
    ['@min_len', 'storage.type.annotation.basalt'],
    ['const', 'storage.type.basalt'],
    ['u8', 'support.type.primitive.basalt'],
    ['#embed_file', 'support.function.builtin.basalt'],
  ]],
  ['pub import std.core.{List, mem.Allocator as A};', [
    ['pub', 'storage.modifier.basalt'],
    ['import', 'keyword.control.import.basalt'],
    ['as', 'keyword.operator.word.basalt'],
  ]],
  ['pub import .helper;', [
    ['import', 'keyword.control.import.basalt'],
  ]],
  ['fn max($T: type, a: T) T { return x orelse .none; }', [
    ['fn', 'storage.type.function.basalt'],
    ['$T', 'entity.name.type.parameter.basalt'],
    ['type', 'support.type.primitive.basalt'],
    ['orelse', 'keyword.operator.word.basalt'],
    ['none', 'constant.other.enum.basalt'],
  ]],
  ['const r = 1..n;', [
    ['1', 'constant.numeric.integer.decimal.basalt'],
    ['..', 'keyword.operator.range.basalt'],
  ]],
  ['return error.NotFound;', [
    ['error', 'storage.type.error.basalt'],
    ['NotFound', 'constant.other.error.basalt'],
  ]],
  ['x <<|= 1; y = a == b;', [
    ['<<|=', 'keyword.operator.assignment.basalt'],
    ['= a', 'keyword.operator.assignment.basalt', 0, 1],
    ['==', 'keyword.operator.comparison.basalt'],
  ]],
  ['    \\\\raw "no" \\t', [
    ['\\\\', 'string.quoted.other.multiline.basalt punctuation.definition.string.begin.basalt'],
    ['\\t', 'string.quoted.other.multiline.basalt - constant.character.escape.basalt'],
  ]],
  ['    $\\\\共 {n} 项', [
    ['$\\\\', 'string.quoted.other.multiline.interpolated.basalt punctuation.definition.string.begin.basalt'],
    ['n', 'meta.interpolation.basalt source.basalt.embedded'],
  ]],
  ['const pick = |n|=>n.xx;', [['=>', 'keyword.operator.arrow.basalt']]],
  ['const get = ||=>7;', [['=>', 'keyword.operator.arrow.basalt']]],
  ['mask |= 1;', [['|=', 'keyword.operator.assignment.basalt']]],
  ['test "name" {}', [['test', 'keyword.other.test.basalt']]],
  // test const / test fn：只给测试用的声明（规格 S 16.4）；别处叫 test 的名字不算
  ['test const cases = 1;', [['test', 'keyword.other.test.basalt'], ['const', 'storage.type.basalt']]],
  ['test "name" for (cases) |c| {}', [['test', 'keyword.other.test.basalt'], ['for', 'keyword.control.repeat.basalt']]],
  ['fuzz "parse" |data| {}', [['fuzz', 'keyword.other.test.basalt']]],
  ['pub const Shape = interface { fn area(self: Self) u32; };', [['interface', 'storage.type.basalt']]],
  ['const f = async work(); _ = await f;', [['async', 'keyword.control.flow.basalt'], ['await', 'keyword.control.flow.basalt']]],
  // 查询的 14 个词只在 from 名字 in 开头的表达式里是关键字（syntax.md 第 14 节）
  ['const n = from u in users where u.age >= 18 select u into count;', [
    ['from', 'keyword.other.query.basalt'],
    ['in', 'keyword.other.query.basalt'],
    ['where', 'keyword.other.query.basalt'],
    ['select', 'keyword.other.query.basalt'],
    ['into', 'keyword.other.query.basalt'],
  ]],
  ['const by = on + group;', [
    ['by', 'source.basalt - keyword.other.query.basalt'],
    ['on +', 'source.basalt - keyword.other.query.basalt', 0, 2],
    ['group', 'source.basalt - keyword.other.query.basalt'],
  ]],
  // 这些名字都能作为普通标识符
  ['    using(x); defer(x); errdefer(y); scope == 1; take(y);', [
    ['defer', 'entity.name.function.call.basalt'],
    ['errdefer', 'entity.name.function.call.basalt'],
    ['using', 'entity.name.function.call.basalt'],
    ['scope', 'source.basalt - keyword.control.scope.basalt'],
    ['take', 'entity.name.function.call.basalt'],
  ]],
  ['const p = .{ .x = 1 };', [
    ['.{', 'punctuation.section.braces.begin.basalt'],
    ['x', 'constant.other.enum.basalt'],
  ]],
  ['if (a) |v| b.* else c.?;', [
    ['if', 'keyword.control.conditional.basalt'],
    ['.*', 'keyword.operator.unwrap.basalt'],
    ['else', 'keyword.control.conditional.basalt'],
    ['.?', 'keyword.operator.unwrap.basalt'],
  ]],
  ["const `type` = 'x' + '\\u{4e2d}';", [
    ['`type`', 'variable.other.quoted.basalt'],
    ["'x'", 'string.quoted.single.basalt'],
    ['\\u{4e2d}', 'constant.character.escape.basalt'],
  ]],
];

function assertion(line, sub, scope, nth = 0, length = sub.length) {
  let col = -1;
  for (let i = 0; i <= nth; i++) col = line.indexOf(sub, col + 1);
  if (col < 0) throw new Error(`'${sub}' not in '${line}'`);
  if (col < 2) {
    if (col !== 0) throw new Error(`'${sub}' at column 1 cannot be asserted`);
    return `// <${'-'.repeat(length)} ${scope}`;
  }
  return `//${' '.repeat(col - 2)}${'^'.repeat(length)} ${scope}`;
}

const out = ['// SYNTAX TEST "source.basalt" "generated by generate.mjs: edit the cases there"', ''];
for (const [line, checks] of CASES) {
  out.push(line, ...checks.map((c) => assertion(line, ...c)), '');
}
writeFileSync(new URL('./basics.bsl', import.meta.url), out.join('\n'));
