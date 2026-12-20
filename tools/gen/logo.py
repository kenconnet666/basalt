# 生成 assets/ 下的 logo 和各处用的图标：python -I tools/gen/logo.py（在仓库根跑）
# basalt 标志：三四根高低不同的玄武岩柱（六棱柱，炭灰色，左边受光），脚下和柱缝里透着火山红的熔岩光；柱顶和脚边撒着一粒粒立方的盐晶（带高光）
import math
S3=math.sqrt(3)
def P(pts): return ' '.join('%.2f,%.2f'%q for q in pts)
def prism(cx,cy,r,h,c,glow=None,gw=1.0):
    """六棱柱（等轴测）：(cx,cy) 是底面中心，h 是高；c = (顶, 左, 前, 右) 四个面的颜色"""
    def hexv(y): return [(cx+r*math.cos(math.radians(a)), y+r*math.sin(math.radians(a))*0.5) for a in range(0,360,60)]
    b=hexv(cy); t=hexv(cy-h)
    o=[]
    # 下半的三个侧面：0-60 右、60-120 前、120-180 左（屏幕 y 向下）
    o.append(f'<polygon points="{P([t[2],t[3],b[3],b[2]])}" fill="{c[1]}"/>')
    o.append(f'<polygon points="{P([t[1],t[2],b[2],b[1]])}" fill="{c[2]}"/>')
    o.append(f'<polygon points="{P([t[0],t[1],b[1],b[0]])}" fill="{c[3]}"/>')
    o.append(f'<polygon points="{P(t)}" fill="{c[0]}"/>')
    if glow:  # 柱棱上的一线红光：冷却时裂开的缝
        for i in (1,2):
            o.append(f'<line x1="{t[i][0]:.2f}" y1="{t[i][1]:.2f}" x2="{b[i][0]:.2f}" y2="{b[i][1]:.2f}" stroke="{glow}" stroke-width="{gw}" stroke-linecap="round" opacity="0.9"/>')
    return o,t
def grain(x,y,s,faces=('#ffffff','#d6e4ee','#a6bccd')):
    k=S3/2
    t=(x,y-s);ur=(x+k*s,y-s/2);lr=(x+k*s,y+s/2);b=(x,y+s);ll=(x-k*s,y+s/2);ul=(x-k*s,y-s/2);c=(x,y)
    return [f'<polygon points="{P([t,ur,c,ul])}" fill="{faces[0]}"/>',f'<polygon points="{P([ul,c,b,ll])}" fill="{faces[1]}"/>',f'<polygon points="{P([ur,lr,b,c])}" fill="{faces[2]}"/>']
def sparkle(x,y,s):
    k=s*0.22
    return f'<path d="M{x},{y-s} L{x+k},{y-k} L{x+s},{y} L{x+k},{y+k} L{x},{y+s} L{x-k},{y+k} L{x-s},{y} L{x-k},{y-k}Z" fill="#fff" stroke="#8fa8bb" stroke-width="0.6" stroke-linejoin="round"/>'
ROCK=[('#4b515d','#3a3f4a','#2d313a','#1f2229'),   # 顶、左、前、右
      ('#454b57','#353a44','#292d35','#1c1f25'),
      ('#40454f','#31353f','#262a31','#191c21')]
ROCK_LIGHT=[('#6a7282','#515968','#3f4551','#2b2f38')]*3  # 深色背景上的小图标：整体提亮
def mark(size,grains=True,rock=ROCK,detail=True,defs=True):
    u=size/128; o=[]; d=[]
    if defs:
        d.append('<defs><radialGradient id="lava" cx="50%" cy="50%" r="50%"><stop offset="0" stop-color="#ffb347"/><stop offset="0.45" stop-color="#ff5a1f"/><stop offset="1" stop-color="#b3150e" stop-opacity="0"/></radialGradient></defs>')
        o.append(f'<ellipse cx="{64*u}" cy="{99*u}" rx="{58*u}" ry="{21*u}" fill="url(#lava)"/>')
    else:
        o.append(f'<ellipse cx="{64*u}" cy="{99*u}" rx="{50*u}" ry="{17*u}" fill="#ff5a1f" opacity="0.85"/>')
    r=19*u; ys=-2*u+8*u
    # 后高前低：A 中后、B 左、C 右、D 前（最矮）
    cols=[(64,70,44,0),(64-1.5*19,70+0.433*19,29,1),(64+1.5*19,70+0.433*19,19,2),(64,70+0.866*19,9,1)]
    tops=[]
    for (x,y,h,k) in cols:
        # A 在最后先画；B、C 次之；D 最前
        pass
    order=[0,1,2,3]
    for i in order:
        x,y,h,k=cols[i]
        g,t=prism(x*u,(y+6)*u,r,h*u,rock[k],glow='#ff6a2a' if detail else None,gw=1.3*u)
        o+=g; tops.append((x*u,(y+6-h)*u))
    if grains:
        ax,ay=tops[0]; cx_,cy_=tops[2]; bx,by=tops[1]
        o+=grain(ax-3*u,ay-1*u,5.2*u); o+=grain(ax+7*u,ay+2.5*u,3.6*u); o+=grain(ax-9*u,ay+3*u,2.6*u)
        o+=grain(cx_+3*u,cy_,3.4*u); o+=grain(bx-2*u,by+1*u,2.8*u)
        # 脚边的盐粒（落在熔岩上）
        o+=grain(30*u,108*u,3.4*u); o+=grain(100*u,110*u,4.2*u); o+=grain(78*u,116*u,2.6*u); o+=grain(52*u,117*u,2.2*u)
        o.append(sparkle(ax+10*u,ay-9*u,5.5*u)); o.append(sparkle(cx_+11*u,cy_-7*u,3*u))
    return ''.join(d)+'\n  '+'\n  '.join(o)
def svg(size,body,w=None,title='basalt'):
    return f'<svg xmlns="http://www.w3.org/2000/svg" width="{w or size}" height="{size}" viewBox="0 0 {w or size} {size}">\n  <title>{title}</title>\n  {body}\n</svg>\n'
def put(n,s): open('assets/'+n,'w',encoding='utf-8',newline='').write(s)
put('logo.svg','<!-- basalt 的标志：玄武岩柱（六棱柱）+ 火山红的熔岩光 + 盐晶（立方的盐粒） -->\n'+svg(128,mark(128)))
put('logo-wide.svg',svg(128,mark(128)+'\n  <text x="150" y="84" font-family="Inter, \'Segoe UI\', \'Helvetica Neue\', Arial, sans-serif" font-size="66" font-weight="700" letter-spacing="1" fill="#3d424d">basalt</text>',w=430))
put('icon-40.svg',svg(40,mark(40,detail=True,defs=False)))
put('icon-16.svg',svg(16,mark(16,grains=False,detail=False,defs=False)))
put('icon-16-dark.svg',svg(16,mark(16,grains=False,detail=False,defs=False,rock=ROCK_LIGHT)))
# 单色：柱子的轮廓，IDE 按主题染色
mono=mark(14,grains=False,detail=False,defs=False,rock=[('#6E6E6E',)*4]*3).replace('<ellipse','<ellipse display="none"')
put('icon-mono.svg',svg(14,mono))
