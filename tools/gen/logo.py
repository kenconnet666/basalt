# 生成 assets/ 下的 logo 和各处用的图标：python -I tools/gen/logo.py（在仓库根跑）
# basalt 标志（平面）：一块黑色的六边形玄武岩柱的顶面，细线勾内框，上面撒着几粒白色的盐（旋转的小方块）
import math
def hexpts(cx, cy, r):  # 尖顶朝上的六边形
    return ' '.join('%.2f,%.2f' % (cx + r * math.cos(math.radians(90 + 60 * k)), cy - r * math.sin(math.radians(90 + 60 * k))) for k in range(6))
def grain(x, y, s, rot, fill='#ffffff', line='#7d8da0', lw=0.8):
    return f'<rect x="{x - s / 2:.2f}" y="{y - s / 2:.2f}" width="{s:.2f}" height="{s:.2f}" rx="{s * 0.12:.2f}" fill="{fill}" stroke="{line}" stroke-width="{lw}" stroke-linejoin="round" transform="rotate({rot} {x:.2f} {y:.2f})"/>'
def mark(size, grains=True, fill='#2b2f38', inner='#4a505c', line='#14161a', salt_line='#7d8da0'):
    u = size / 128
    c = size / 2
    r = 60 * u
    o = [f'<polygon points="{hexpts(c, c, r)}" fill="{fill}" stroke="{line}" stroke-width="{max(2.4 * u, 0.5):.2f}" stroke-linejoin="round"/>']
    if size >= 32:
        o.append(f'<polygon points="{hexpts(c, c, r * 0.8)}" fill="none" stroke="{inner}" stroke-width="{max(1.6 * u, 0.5):.2f}" stroke-linejoin="round"/>')
    if grains:
        lw = max(1.4 * u, 0.4)
        for (dx, dy, s, rot) in [(-12, -8, 21, 14), (14, 6, 15, -18), (-20, 18, 10, 32), (2, 24, 7, 8), (24, -20, 8, -30)]:
            o.append(grain(c + dx * u, c + dy * u, s * u, rot, line=salt_line, lw=lw))
    return '\n  '.join(o)
def svg(size, body, w=None, title='basalt'):
    return f'<svg xmlns="http://www.w3.org/2000/svg" width="{w or size}" height="{size}" viewBox="0 0 {w or size} {size}">\n  <title>{title}</title>\n  {body}\n</svg>\n'
def put(n, s): open('assets/' + n, 'w', encoding='utf-8', newline='').write(s)
put('logo.svg', '<!-- basalt 的标志：黑色的六边形玄武岩柱顶面（平面），上面撒着几粒白色的盐 -->\n' + svg(128, mark(128)))
put('logo-wide.svg', svg(128, mark(128) + '\n  <text x="150" y="84" font-family="Inter, \'Segoe UI\', \'Helvetica Neue\', Arial, sans-serif" font-size="66" font-weight="700" letter-spacing="1" fill="#8a95a5">ba<tspan fill="#ffffff" stroke="#8a95a5" stroke-width="2" paint-order="stroke" stroke-linejoin="round">salt</tspan></text>', w=430))
put('icon-40.svg', svg(40, mark(40)))
put('icon-16.svg', svg(16, mark(16, grains=False) + '\n  <circle cx="8" cy="8" r="2.2" fill="#fff"/>'))
put('icon-16-dark.svg', svg(16, mark(16, grains=False, fill='#5a6270', line='#c9d1db') + '\n  <circle cx="8" cy="8" r="2.2" fill="#fff"/>'))
put('icon-mono.svg', svg(14, f'<polygon points="{hexpts(7, 7, 6.2)}" fill="none" stroke="#6E6E6E" stroke-width="1.2" stroke-linejoin="round"/><circle cx="7" cy="7" r="1.8" fill="#6E6E6E"/>'))
