"""从 LSP 的 metaModel.json 生成 std/lsp/protocol.bsl（协议的类型：结构、枚举、别名、每个请求 / 通知的方法名和参数、结果类型）。

    python tools/gen/lsp.py [metaModel.json 的路径，默认 C:/code/refs/lsp-spec/metaModel.json]

metaModel.json 来自 microsoft/vscode-languageserver-node 的 protocol/metaModel.json（LSP 规格的机读版）。对应（自己定的）：
- 名字：类型照 basalt 的 PascalCase（缩写当一个词：LSPAny → LspAny），字段 snake_case（textDocument → text_document，撞关键字加 _），
  JSON 里的键靠 json 的 case = .camel 换回去（生成时验证每个字段都换得回原来的键）；
- 整数枚举 → enum(i32 / u32)（json 的 enums = .numbers 写成值）；字符串枚举、能加自定义值的整数枚举 → 一组常量，字段的类型是 []const u8 / i32；
- or：带 null 的 → ?T；只剩一个的 → 它；都是字符串字面量的 → []const u8；别的 → 联合，生成 json_parse（按顺序试变体，用 Arena 读）；
- 内联的对象（literal）→ 按所在的位置起名的结构体；LSPAny / LSPObject / LSPArray、and → json.Value；map → ArrayHashMap；
- 按值包含自己的字段（SelectionRange.parent）→ ?*const T；
- 可选的属性 → ?T = null；字符串字面量的属性 → []const u8 = "那个值"；
- 请求 / 通知 → 一个结构体：method、Params、Result（通知没有 Result）。
文档注释取规格里说明的第一段（去掉 @since 这类行）。
"""
import json
import os
import re
import sys

import bsl_fmt

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OUT = os.path.join(ROOT, 'std', 'lsp', 'protocol.bsl')
# 和 LSP 覆盖检查读取同一份关键字表，避免退回旧 C++ 词法器的保留字。
with open(os.path.join(ROOT, 'selfhost', 'syntax', 'lexer.bsl'), encoding='utf-8') as lexer:
    KEYWORDS = set(re.findall(r'\.text = "(\w+)", \.kind = \.kw_', lexer.read()))
if not KEYWORDS.issuperset({'fn', 'return', 'switch'}):
    raise RuntimeError('could not read the Basalt keyword table')
# 基本类型名、编译器认的名字：字段、成员撞上也加 _
RESERVED = KEYWORDS | {'type', 'bool', 'void', 'noreturn', 'anyopaque', 'u8', 'u16', 'u32', 'u64', 'i8', 'i16', 'i32', 'i64', 'f32', 'f64', 'usize', 'isize'}


# 位置、范围常要比一比（测试、找光标在哪一项上）：先后照行、列，正好是字段的先后
DERIVED = {'Position': '.eq, .order', 'Range': '.eq', 'Location': '.eq'}


def name_words(s):
    """同 selfhost/front/sema/module.bsl 的 name_words：按大小写和 _ 切词"""
    words, cur = [], ''
    for i, c in enumerate(s):
        if c == '_':
            if cur:
                words.append(cur)
                cur = ''
            continue
        if c.isupper() and cur and (not s[i - 1].isupper() or (i + 1 < len(s) and s[i + 1].islower())):
            words.append(cur)
            cur = ''
        cur += c
    if cur:
        words.append(cur)
    return words


def pascal(name):
    # 规格里 _ 开头的是给别的类型当底子的（_InitializeParams 是 InitializeParams 的一半）：去掉 _ 会撞名，改叫 …Base
    if name.startswith('_'):
        return pascal(name[1:]) + 'Base'
    return ''.join(w[0].upper() + w[1:].lower() for w in name_words(name))


def snake(name):
    return '_'.join(w.lower() for w in name_words(name))


def camel_of(snake_name):
    parts = snake_name.rstrip('_').split('_')
    return parts[0] + ''.join(p[:1].upper() + p[1:] for p in parts[1:])


def ident(name):
    n = snake(name)
    return n + '_' if n in RESERVED else n


def doc(text, indent):
    """说明的第一段，三行以内；去掉 @ 开头的行（@since、@proposed），basalt 的文档标签不认它们"""
    if not text:
        return []
    para = []
    for line in text.strip().split('\n'):
        line = line.strip()
        if not line:
            if para:
                break
            continue
        if line.startswith('@'):
            continue
        para.append(line)
    out = []
    for line in para[:3]:
        out.append(indent + '// ' + line)
    return out


class Gen:
    def __init__(self, model):
        self.model = model
        self.structs = {s['name']: s for s in model['structures']}
        self.enums = {e['name']: e for e in model['enumerations']}
        self.aliases = {a['name']: a for a in model['typeAliases']}
        self.extra = []          # 生成的联合、内联对象（按生成的先后写在后面）
        self.extra_names = set()
        self.bad_keys = []       # 换不回原来的键的字段
        self.value_deps = {}     # 结构体 → 它按值包含的结构体（找按值包含自己的字段）
        for s in model['structures']:
            self.value_deps[s['name']] = self.struct_value_refs(s)

    # ---- 按值包含的结构体（不经切片、map、LSPAny）
    def value_refs(self, t, out):
        k = t['kind']
        if k == 'reference':
            if t['name'] in self.structs:
                out.add(t['name'])
            elif t['name'] in self.aliases and t['name'] not in ('LSPAny', 'LSPObject', 'LSPArray'):
                self.value_refs(self.aliases[t['name']]['type'], out)
        elif k in ('or', 'and'):
            for i in t['items']:
                self.value_refs(i, out)
        elif k == 'literal':
            for p in t['value']['properties']:
                self.value_refs(p['type'], out)

    def struct_value_refs(self, s):
        out = set()
        for p in self.all_props(s):
            self.value_refs(p['type'], out)
        return out

    def reaches(self, start, target, seen=None):
        seen = seen or set()
        if start == target:
            return True
        if start in seen:
            return False
        seen.add(start)
        return any(self.reaches(n, target, seen) for n in self.value_deps.get(start, ()))

    def all_props(self, s):
        """展开 extends / mixins：父的在前，自己的覆盖同名的"""
        props = {}
        order = []
        for base in s.get('extends', []) + s.get('mixins', []):
            if base['kind'] == 'reference' and base['name'] in self.structs:
                for p in self.all_props(self.structs[base['name']]):
                    if p['name'] not in props:
                        order.append(p['name'])
                    props[p['name']] = p
        for p in s.get('properties', []):
            if p['name'] not in props:
                order.append(p['name'])
            props[p['name']] = p
        return [props[n] for n in order]

    # ---- 类型
    def ty(self, t, ctx):
        k = t['kind']
        if k == 'base':
            return {'string': '[]const u8', 'integer': 'i32', 'uinteger': 'u32', 'decimal': 'f64', 'boolean': 'bool',
                    'DocumentUri': '[]const u8', 'URI': '[]const u8', 'RegExp': '[]const u8', 'null': 'void'}[t['name']]
        if k == 'reference':
            n = t['name']
            if n in ('LSPAny', 'LSPObject', 'LSPArray'):
                return 'json.Value'
            if n in self.enums:
                e = self.enums[n]
                if self.enum_is_consts(e):
                    return '[]const u8' if e['type']['name'] == 'string' else ('i32' if e['type']['name'] == 'integer' else 'u32')
            return pascal(n)
        if k == 'array':
            return '[]const ' + self.ty(t['element'], ctx + 'Item')
        if k == 'map':
            return 'ArrayHashMap([]const u8, %s)' % self.ty(t['value'], ctx + 'Value')  # 键不是网址就是字符串；照放进去的先后写
        if k == 'and':
            return 'json.Value'
        if k == 'tuple':
            tys = [self.ty(i, ctx) for i in t['items']]
            return '[%d]%s' % (len(tys), tys[0]) if len(set(tys)) == 1 else 'json.Value'
        if k == 'literal':
            return self.literal(t, ctx)
        if k == 'stringLiteral':
            return '[]const u8'
        if k == 'integerLiteral':
            return 'i32'
        if k == 'booleanLiteral':
            return 'bool'
        if k == 'or':
            return self.or_type(t, ctx)
        raise ValueError('unknown kind ' + k)

    def or_type(self, t, ctx):
        items = t['items']
        nullable = any(i['kind'] == 'base' and i['name'] == 'null' for i in items)
        rest = [i for i in items if not (i['kind'] == 'base' and i['name'] == 'null')]
        if all(i['kind'] == 'stringLiteral' for i in rest):
            inner = '[]const u8'
        elif len(rest) == 1:
            inner = self.ty(rest[0], ctx)
        else:
            inner = self.union(rest, ctx)
        if nullable and not inner.startswith('?'):
            return '?' + inner
        return inner

    def variant_name(self, t, i):
        k = t['kind']
        if k == 'base':
            return {'DocumentUri': 'uri', 'URI': 'uri', 'RegExp': 'pattern'}.get(t['name'], snake(t['name']))
        if k == 'reference':
            return snake(t['name'])
        if k == 'array':
            return self.variant_name(t['element'], i) + '_array'
        if k == 'literal':
            return 'object' if i == 0 else 'object%d' % i
        return 'value%d' % i

    def union(self, items, ctx):
        name = pascal(ctx)
        if name in self.extra_names:
            return name
        self.extra_names.add(name)
        variants = []
        seen_types = set()
        for i, it in enumerate(items):
            vt = self.ty(it, ctx + 'V%d' % i if it['kind'] == 'literal' else ctx)
            if vt in seen_types:
                continue
            seen_types.add(vt)
            vn = self.variant_name(it, i)
            while vn in [v[0] for v in variants] or vn in RESERVED:
                vn += '_'
            variants.append((vn, vt))
        lines = ['pub const %s = union(enum) {' % name]
        for vn, vt in variants:
            lines.append('    %s: %s,' % (vn, vt))
        lines.append('')
        lines.append('    pub fn json_parse(p: *json.Parser) !%s {' % name)
        lines.append('        const m = p.mark();')
        for vn, vt in variants[:-1]:
            lines.append('        if (p.read(%s)) |v| return %s{ .%s = v } else |_| p.reset(m);' % (vt, name, vn))
        vn, vt = variants[-1]
        lines.append('        return %s{ .%s = try p.read(%s) };' % (name, vn, vt))
        lines.append('    }')
        lines.append('};')
        self.extra.append(lines)
        return name

    def literal(self, t, ctx):
        name = pascal(ctx)
        if name in self.extra_names:
            return name
        self.extra_names.add(name)
        lines = ['pub const %s = struct {' % name]
        for p in t['value']['properties']:
            lines += self.field(p, name)
        lines.append('};')
        self.extra.append(lines)
        return name

    def field(self, p, owner):
        fname = ident(p['name'])
        if camel_of(fname) != p['name']:
            self.bad_keys.append(owner + '.' + p['name'])
        t = p['type']
        recursive = t['kind'] == 'reference' and t['name'] in self.structs and self.reaches(t['name'], owner)
        ty = self.ty(t, owner + pascal(p['name']))
        if recursive:
            ty = '*const ' + ty
        default = ''
        if p.get('optional'):
            if not ty.startswith('?'):
                ty = '?' + ty
            default = ' = null'
        elif t['kind'] == 'stringLiteral':
            default = ' = "%s"' % t['value']
        out = doc(p.get('documentation'), '    ')
        out.append('    %s: %s%s,' % (fname, ty, default))
        return out

    def enum_is_consts(self, e):
        return e['type']['name'] == 'string' or e.get('supportsCustomValues', False)

    # ---- 一整段
    def emit(self):
        md = self.model.get('metaData', {})
        head = ['//*',
                '生成的（tools/gen/lsp.py，别手改）：LSP %s 的协议类型，取自 microsoft/vscode-languageserver-node 的 protocol/metaModel.json。' % md.get('version', '?'),
                '读写用 json 的 lsp.json_options（case = .camel、enums = .numbers、omit_null）；联合的 json_parse 按顺序试变体，读的时候用 Arena。',
                '*//',
                '',
                'import std.core.collections.{ArrayHashMap};',
                'import std.core.json;',
                '']
        body = []
        for e in self.model['enumerations']:
            body += doc(e.get('documentation'), '')
            name = pascal(e['name'])
            base = e['type']['name']
            if self.enum_is_consts(e):
                ty = '[]const u8' if base == 'string' else ('i32' if base == 'integer' else 'u32')
                body.append('pub const %s = struct {' % name)
                for v in e['values']:
                    body += doc(v.get('documentation'), '    ')
                    val = '"%s"' % v['value'] if base == 'string' else str(v['value'])
                    body.append('    pub const %s: %s = %s;' % (ident(v['name']), ty, val))
                body.append('};')
            else:
                body.append('pub const %s = enum(%s) {' % (name, 'i32' if base == 'integer' else 'u32'))
                for v in e['values']:
                    body += doc(v.get('documentation'), '    ')
                    body.append('    %s = %s,' % (ident(v['name']), v['value']))
                # 各家会发规格里没有的号（clangd 的 SymbolTag），新版协议也会加：一个不认识的不该让整个答复作废
                body.append('    @json.Other other = %d' % (0x7fffffff if base == 'integer' else 0xffffffff))
                body.append('};')
            body.append('')
        for a in self.model['typeAliases']:
            name = pascal(a['name'])
            t = a['type']
            body += doc(a.get('documentation'), '')
            if a['name'] in ('LSPAny', 'LSPObject', 'LSPArray'):
                body.append('pub const %s = json.Value;' % name)
            elif t['kind'] == 'or' and len([i for i in t['items'] if not (i['kind'] == 'base' and i['name'] == 'null')]) > 1 \
                    and not all(i['kind'] == 'stringLiteral' for i in t['items'] if not (i['kind'] == 'base' and i['name'] == 'null')):
                inner = self.or_type(t, a['name'])  # 联合直接用别名的名字
                if inner != name:
                    body.append('pub const %s = %s;' % (name, inner))
            else:
                body.append('pub const %s = %s;' % (name, self.ty(t, a['name'])))
            body.append('')
        for s in self.model['structures']:
            body += doc(s.get('documentation'), '')
            name = pascal(s['name'])
            if name in DERIVED:
                body.append('@derive(%s)' % DERIVED[name])
            body.append('pub const %s = struct {' % name)
            for p in self.all_props(s):
                body += self.field(p, name)
            body.append('};')
            body.append('')
        msgs = []
        for kind, items in (('request', self.model['requests']), ('notification', self.model['notifications'])):
            for r in items:
                tname = r.get('typeName') or pascal(r['method'].replace('$/', '').replace('/', '_')) + kind.capitalize()
                tname = pascal(tname)
                direction = {'clientToServer': 'client → server', 'serverToClient': 'server → client', 'both': 'both ways'}.get(r.get('messageDirection'), '')
                msgs += doc(r.get('documentation'), '')
                msgs.append('// %s (%s)' % (r['method'], direction))
                msgs.append('pub const %s = struct {' % tname)
                msgs.append('    pub const method = "%s";' % r['method'])
                params = r.get('params')
                if params is None:
                    msgs.append('    pub const Params = void;')
                elif isinstance(params, list):
                    msgs.append('    pub const Params = json.Value;')
                else:
                    msgs.append('    pub const Params = %s;' % self.ty(params, tname + 'Params'))
                if kind == 'request':
                    res = r.get('result')
                    msgs.append('    pub const Result = %s;' % (self.ty(res, tname + 'Result') if res else 'void'))
                msgs.append('};')
                msgs.append('')
        extra = []
        for lines in self.extra:
            extra += lines + ['']
        text = '\n'.join(head + body + extra + msgs).rstrip() + '\n'
        return text


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else 'C:/code/refs/lsp-spec/metaModel.json'
    model = json.load(open(path, encoding='utf-8'))
    g = Gen(model)
    text = g.emit()
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, 'w', encoding='utf-8', newline='\n') as f:
        f.write(text)
    bsl_fmt.fmt(OUT)
    print('wrote %s: %d lines, %d structures, %d enums, %d aliases, %d generated types' %
          (os.path.relpath(OUT, ROOT), text.count('\n'), len(model['structures']), len(model['enumerations']), len(model['typeAliases']), len(g.extra)))
    if g.bad_keys:
        print('keys that do not round-trip through snake_case:', ', '.join(g.bad_keys))
        sys.exit(1)


if __name__ == '__main__':
    main()
