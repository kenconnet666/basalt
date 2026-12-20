# 生成 assets/ 下的 logo 和各处用的图标：python -I tools/gen/logo.py（在仓库根跑）
# basalt 标志：一根扁平的玄武岩柱（六棱柱，黑石头，细线勾边），柱顶放着几粒立方的盐晶
import math
S3=math.sqrt(3)
def P(pts): return ' '.join('%.2f,%.2f'%q for q in pts)
def prism(cx,cy,r,h,c,line='#14161a',lw=1.2):
    """六棱柱（等轴测）：(cx,cy) 是底面中心，h 是高；c = (顶, 左, 前, 右) 四个面的颜色"""
    def hexv(y): return [(cx+r*math.cos(math.radians(a)), y+r*math.sin(math.radians(a))*0.62) for a in range(0,360,60)]
    b=hexv(cy); t=hexv(cy-h)
    o=[]
    # 下半的三个侧面：0-60 右、60-120 前、120-180 左（屏幕 y 向下）
    o.append(f'<polygon points="{P([t[2],t[3],b[3],b[2]])}" fill="{c[1]}" stroke="{line}" stroke-width="{lw:.2f}" stroke-linejoin="round"/>')
    o.append(f'<polygon points="{P([t[1],t[2],b[2],b[1]])}" fill="{c[2]}" stroke="{line}" stroke-width="{lw:.2f}" stroke-linejoin="round"/>')
    o.append(f'<polygon points="{P([t[0],t[1],b[1],b[0]])}" fill="{c[3]}" stroke="{line}" stroke-width="{lw:.2f}" stroke-linejoin="round"/>')
    o.append(f'<polygon points="{P(t)}" fill="{c[0]}" stroke="{line}" stroke-width="{lw:.2f}" stroke-linejoin="round"/>')
    return o,t
def grain(x,y,s,faces=('#ffffff','#d6e4ee','#a6bccd')):
    k=S3/2
    t=(x,y-s);ur=(x+k*s,y-s/2);lr=(x+k*s,y+s/2);b=(x,y+s);ll=(x-k*s,y+s/2);ul=(x-k*s,y-s/2);c=(x,y)
    return [f'<polygon points="{P([t,ur,c,ul])}" fill="{faces[0]}" stroke="#6f8294" stroke-width="0.5" stroke-linejoin="round"/>',f'<polygon points="{P([ul,c,b,ll])}" fill="{faces[1]}" stroke="#6f8294" stroke-width="0.5" stroke-linejoin="round"/>',f'<polygon points="{P([ur,lr,b,c])}" fill="{faces[2]}" stroke="#6f8294" stroke-width="0.5" stroke-linejoin="round"/>']
def sparkle(x,y,s):
    k=s*0.22
    return f'<path d="M{x},{y-s} L{x+k},{y-k} L{x+s},{y} L{x+k},{y+k} L{x},{y+s} L{x-k},{y+k} L{x-s},{y} L{x-k},{y-k}Z" fill="#fff" stroke="#8fa8bb" stroke-width="0.6" stroke-linejoin="round"/>'
ROCK=[('#4b515d','#3a3f4a','#2d313a','#1f2229'),   # 顶、左、前、右
      ('#454b57','#353a44','#292d35','#1c1f25'),
      ('#40454f','#31353f','#262a31','#191c21')]
ROCK_LIGHT=[('#6a7282','#515968','#3f4551','#2b2f38')]*3  # 深色背景上的小图标：整体提亮
def mark(size,grains=True,rock=ROCK,line='#14161a',defs=True,detail=True):
    u=size/128; o=[]; d=[]
    r=(60 if size < 32 else 55)*u  # 小图标：柱子更高更满，文件树里才看得清
    # 后高前低：A 中后、B 左、C 右（三根）
    cols=[(64, 60, 24, 0)] if size < 32 else [(64, 56, 16, 0)]  # 一根柱子：占满画布、不要太扁
    tops=[]
    for (x,y,h,k) in cols:
        # A 在最后先画；B、C 次之；D 最前
        pass
    order=[0]
    for i in order:
        x,y,h,k=cols[i]
        g,t=prism(x*u,(y+16)*u,r,h*u,rock[k],line=line,lw=max(0.9*u,0.4))
        o+=g; tops.append((x*u,(y+16-h)*u))
    if grains:
        ax,ay=tops[0]
        if size < 32: # 小图标：只放两粒、画大一点
            o+=grain(ax-9*u,ay-1*u,24*u); o+=grain(ax+22*u,ay+6*u,16*u)
            return ''.join(d)+'\n  '+'\n  '.join(o)
        o+=grain(ax-8*u,ay-2*u,12*u); o+=grain(ax+18*u,ay+6*u,8.4*u); o+=grain(ax-27*u,ay+7*u,6*u); o+=grain(ax+5*u,ay+15*u,4.4*u); o+=grain(ax+30*u,ay-5*u,3.6*u)
    return ''.join(d)+'\n  '+'\n  '.join(o)
def svg(size,body,w=None,title='basalt'):
    return f'<svg xmlns="http://www.w3.org/2000/svg" width="{w or size}" height="{size}" viewBox="0 0 {w or size} {size}">\n  <title>{title}</title>\n  {body}\n</svg>\n'
def put(n,s): open('assets/'+n,'w',encoding='utf-8',newline='').write(s)
put('logo.svg','<!-- basalt 的标志：玄武岩柱（六棱柱）+ 黑石头 + 盐晶（立方的盐粒），细线勾边 -->\n'+svg(128,mark(128)))
put('logo-wide.svg',svg(128,mark(128)+'\n  <text x="150" y="84" font-family="Inter, \'Segoe UI\', \'Helvetica Neue\', Arial, sans-serif" font-size="66" font-weight="700" letter-spacing="1" fill="#8a95a5">ba<tspan fill="#ffffff" stroke="#8a95a5" stroke-width="2" paint-order="stroke" stroke-linejoin="round">salt</tspan></text>',w=430))
put('icon-40.svg',svg(40,mark(40,detail=True,defs=False)))
put('icon-16.svg',svg(16,mark(16,detail=False,defs=False)))
put('icon-16-dark.svg',svg(16,mark(16,detail=False,defs=False,rock=ROCK_LIGHT,line='#c9d1db')))
# 单色：柱子的轮廓，IDE 按主题染色
mono=mark(14,grains=False,detail=False,defs=False,rock=[('#6E6E6E',)*4]*3).replace('<ellipse','<ellipse display="none"')
put('icon-mono.svg',svg(14,mono))
