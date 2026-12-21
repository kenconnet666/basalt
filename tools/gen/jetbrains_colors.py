"""JetBrains 插件在 Rider 系配色方案里的颜色（editors/jetbrains/src/main/resources/colorSchemes/Basalt*.xml）。

用户 2026-12-11 要插件适配 JetBrains/rider-theme-pack（用的是 Rider Melon Dark）。做法（自己定的）：basalt 的写法按 C++ / C# 里
对应的写法取这个方案里的颜色，同一个方案里 basalt 和 C++ 看着一样——结构体、枚举、名字空间照 C++ 的，枚举成员照 C++ 的枚举值，
插值字符串的 {…} 照 C# 的格式项，#内建 照 C++ 的宏；关键字、函数、参数、局部变量、字段、字符串、数这些平台的默认键方案里本来就有，
basalt 的键退到它们（BasaltHighlighting.kt 的 createTextAttributesKey 的第二个参数），这里不写。
方案里是 baseAttributes 引用的顺着引用找到具体颜色（引用到平台的 DEFAULT_* 键的照抄引用），是具体颜色的照抄颜色。主题包更新了重跑一遍：

    python tools/gen/jetbrains_colors.py [rider-theme-pack 的目录，默认 C:/code/refs/rider-theme-pack]
"""
import os
import sys
import xml.etree.ElementTree as ET

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OUT = os.path.join(ROOT, 'editors', 'jetbrains', 'src', 'main', 'resources', 'colorSchemes')

# basalt 的键 → 方案里按顺序找的键（找到第一个就用）
MAPPING = {
    'BASALT_STRUCT': ['ReSharper.CPP_STRUCT_IDENTIFIER', 'ReSharper.STRUCT_IDENTIFIER'],
    'BASALT_ENUM': ['ReSharper.CPP_ENUM_IDENTIFIER', 'ReSharper.ENUM_IDENTIFIER'],
    'BASALT_NAMESPACE': ['ReSharper.NAMESPACE_IDENTIFIER'],
    'BASALT_ENUM_LITERAL': ['ReSharper.CPP_ENUM_ENUMERATOR_IDENTIFIER'],
    'BASALT_FIELD': ['ReSharper.CPP_STRUCT_FIELD_IDENTIFIER', 'ReSharper.CPP_CLASS_FIELD_IDENTIFIER', 'ReSharper.FIELD_IDENTIFIER'],
    'BASALT_INTERPOLATION': ['ReSharper.FORMAT_STRING_ITEM'],
    'BASALT_FORMAT_SPEC': ['ReSharper.FORMAT_STRING_ITEM'],
    'BASALT_BUILTIN': ['ReSharper.CPP_PREPROCESSOR_MACRO_IDENTIFIER'],
    'BASALT_CONSTANT': ['ReSharper.CPP_GLOBAL_VARIABLE_IDENTIFIER', 'ReSharper.CONSTANT_IDENTIFIER'],
    'BASALT_TYPE_PARAMETER': ['ReSharper.CPP_TEMPLATE_TYPE_PARAMETER_IDENTIFIER', 'ReSharper.TYPE_PARAMETER_IDENTIFIER'],
}

WHAT = {
    'BASALT_STRUCT': '结构体（C++ 的 struct）',
    'BASALT_ENUM': '枚举（C++ 的 enum）',
    'BASALT_NAMESPACE': '模块（名字空间）',
    'BASALT_ENUM_LITERAL': '枚举成员（C++ 的枚举值）',
    'BASALT_FIELD': '结构体字段（C++ 的 struct 成员）',
    'BASALT_INTERPOLATION': '插值字符串的 {…}（C# 的格式项）',
    'BASALT_FORMAT_SPEC': '插值里的格式（C# 的格式项）',
    'BASALT_BUILTIN': '#内建（C++ 的宏）',
    'BASALT_CONSTANT': '模块里的 const（C++ 的全局变量 / 常量）',
    'BASALT_TYPE_PARAMETER': '类型参数 T（C++ 模板的类型参数、C# 的类型参数）',
}


def options(scheme_file):
    root = ET.parse(scheme_file).getroot()
    found = {}
    attrs = root.find('attributes')
    for opt in (attrs if attrs is not None else []):
        found[opt.get('name')] = opt
    return root.get('name'), found


def emit(scheme_file):
    name, found = options(scheme_file)
    lines = ['<!-- 生成的（tools/gen/jetbrains_colors.py，别手改）：basalt 在「%s」配色方案里的颜色，照这个方案里 C++ / C# 对应的写法；' % name,
             '     别的跟着平台的默认配色。取自 JetBrains/rider-theme-pack 的 colorSchemes/%s。 -->' % os.path.basename(scheme_file),
             '<list>']
    for key, sources in MAPPING.items():
        src = next((found[s] for s in sources if s in found), None)
        if src is None:
            continue
        source = src.get('name')
        # baseAttributes 顺着方案里的引用找到具体颜色（插件的附加配色里引用 ReSharper.* 这样的键解析不了，退回默认，沙箱 CLion 里看到过）；
        # 引用到平台的 DEFAULT_* 并且方案里没写它的，照抄引用（平台的键都认）；引用到方案里没有的别的键，这一项不写（退到平台的默认）
        seen = set()
        while src.get('baseAttributes') and src.get('baseAttributes') in found and src.get('baseAttributes') not in seen:
            seen.add(src.get('baseAttributes'))
            src = found[src.get('baseAttributes')]
        base = src.get('baseAttributes')
        if base and not base.startswith('DEFAULT_'):
            continue
        if not base and src.find('value') is None:  # 空的项（方案里这个键跟着默认）：不写
            continue
        lines.append('  <!-- %s：%s -->' % (WHAT[key], source))
        if base:
            lines.append('  <option name="%s" baseAttributes="%s"/>' % (key, base))
            continue
        lines.append('  <option name="%s">' % key)
        lines.append('    <value>')
        for o in src.find('value'):
            lines.append('      <option name="%s" value="%s"/>' % (o.get('name'), o.get('value')))
        lines.append('    </value>')
        lines.append('  </option>')
    lines.append('</list>')
    return name, '\n'.join(lines) + '\n'


def main():
    pack = sys.argv[1] if len(sys.argv) > 1 else 'C:/code/refs/rider-theme-pack'
    src_dir = os.path.join(pack, 'src', 'main', 'resources', 'colorSchemes')
    entries = []
    for f in sorted(os.listdir(src_dir)):
        if not f.endswith('.xml'):
            continue
        name, text = emit(os.path.join(src_dir, f))
        out = 'Basalt' + f
        with open(os.path.join(OUT, out), 'w', encoding='utf-8', newline='\n') as fp:
            fp.write(text)
        entries.append('        <additionalTextAttributes scheme="%s" file="colorSchemes/%s"/>' % (name, out))
    print('\n'.join(entries))  # plugin.xml 里的登记（对一下有没有漏的）


if __name__ == '__main__':
    main()
