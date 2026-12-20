import math
# 生成 assets/ 下的 logo 和各处用的图标：python -I tools/gen/logo.py（在仓库根跑）
# basalt 标志：玄武岩柱的俯视（外圈六根灰蓝的柱子，左上亮右下暗）+ 中心一根浅色的盐柱，顶面是氯化钠的晶胞（立方体，每个面是 Na⁺ / Cl⁻ 交替的棋盘格）；外圈的六边形柱是玄武岩柱状节理的断面
def hp(cx,cy,r): return [(cx+r*math.cos(math.radians(90+60*k)), cy-r*math.sin(math.radians(90+60*k))) for k in range(6)]
def pts(p): return ' '.join('%.2f,%.2f'%q for q in p)
G=[('#58616f','#4a5260'),('#7b8696','#6c7788'),('#8a95a5','#7b8696'),('#6d7787','#5e6978'),('#4d5562','#414854'),('#434a56','#383e49')]
GD=[('#6a7586','#5a6676'),('#8d99ab','#7d899b'),('#9ca8b9','#8d99ab'),('#7f8a9c','#6f7a8c'),('#5d6675','#505968'),('#525a68','#464d5a')]
def shade(h,k):
    h=h.lstrip('#'); return '#%02x%02x%02x'%tuple(round(int(h[i:i+2],16)*k) for i in (0,2,4))
def checker(A,B,C,D,col,k=0.76):
    # 四边形 ABCD（A→B、A→D 为两条边）切成 2×2，对角两格同色、相邻两格深浅交替
    out=[]
    for i in range(2):
        for j in range(2):
            def at(x,y): return (A[0]+(B[0]-A[0])*x/2+(D[0]-A[0])*y/2, A[1]+(B[1]-A[1])*x/2+(D[1]-A[1])*y/2)
            q=[at(i,j),at(i+1,j),at(i+1,j+1),at(i,j+1)]
            out.append(f'<polygon points="{pts(q)}" fill="{(col if (i+j)%2==0 else shade(col,k))}" stroke="{(col if (i+j)%2==0 else shade(col,k))}" stroke-width="0.25"/>')
    return out
def cube(cx,cy,r,top,left,right,edge=None):
    v=hp(cx,cy,r); t,ur,lr,b,ll,ul=v[0],v[5],v[4],v[3],v[2],v[1]
    c=(cx,cy)
    return checker(t,ur,c,ul,top)+checker(ul,c,b,ll,left)+checker(c,ur,lr,b,right)
def sparkle(x,y,s,fill='#ffffff'):
    k=s*0.28
    return f'<path d="M{x},{y-s} L{x+k},{y-k} L{x+s},{y} L{x+k},{y+k} L{x},{y+s} L{x-k},{y+k} L{x-s},{y} L{x-k},{y-k}Z" fill="{fill}"/>'
def grain(x,y,s,rot,fill='#f4f8fb',op=0.95):
    return f'<rect x="{x-s/2:.2f}" y="{y-s/2:.2f}" width="{s}" height="{s}" fill="{fill}" opacity="{op}" transform="rotate({rot} {x} {y})"/>'
def cluster(size,r,gap,greys,stroke,inset=True,grains=True,faces=('#ffffff','#d3e6f1','#9dbfd4')):
    w=math.sqrt(3)*r; d=w+gap; cx=cy=size/2; o=[]
    for k in range(6):
        a=math.radians(60*k); x=cx+d*math.cos(a); y=cy-d*math.sin(a); f,t=greys[k]
        sw=f' stroke="{f}" stroke-width="{stroke}" stroke-linejoin="round"' if stroke else ''
        o.append(f'<polygon points="{pts(hp(x,y,r))}" fill="{f}"{sw}/>')
        if inset: o.append(f'<polygon points="{pts(hp(x,y,r*0.56))}" fill="{t}"/>')
    f='#e3ebf1'
    sw=f' stroke="{f}" stroke-width="{stroke}" stroke-linejoin="round"' if stroke else ''
    o.append(f'<polygon points="{pts(hp(cx,cy,r))}" fill="{f}"{sw}/>')
    o+=cube(cx,cy,r*(0.8 if inset else 0.72),'#ffffff','#c5d8e4','#98b6c9')
    return '\n  '.join(o)
def svg(size,body,title='basalt',w=None):
    return f'<svg xmlns="http://www.w3.org/2000/svg" width="{w or size}" height="{size}" viewBox="0 0 {w or size} {size}">\n  <title>{title}</title>\n  {body}\n</svg>\n'
def put(n,s): open('assets/'+n,'w',encoding='utf-8',newline='').write(s)
body=cluster(128,19.5,3.2,G,2.2)
put('logo.svg','<!-- basalt 的标志：玄武岩柱（六棱柱）的俯视，外圈灰蓝的柱子左上亮右下暗；中心一根浅色的盐柱，顶面是一粒盐晶（立方体，轮廓也是六边形） -->\n'+svg(128,body))
put('icon-16.svg',svg(16,cluster(16,2.35,0.55,G,0.3,inset=False,grains=False)))
put('icon-16-dark.svg',svg(16,cluster(16,2.35,0.55,GD,0.3,inset=False,grains=False)))
put('icon-40.svg',svg(40,cluster(40,6.1,1.0,G,0.7)))
wide=svg(128,body+'\n  <text x="146" y="82" font-family="Inter, \'Segoe UI\', \'Helvetica Neue\', Arial, sans-serif" font-size="64" font-weight="700" letter-spacing="1" fill="#5c6675">basalt</text>',w=420)
put('logo-wide.svg',wide)
# 单色：外圈六个空心六边形，中心一个实心立方体
size=14;r=2.05;gap=.45;d=math.sqrt(3)*r+gap;c=7
m=[f'<polygon points="{pts(hp(c+d*math.cos(math.radians(60*k)),c-d*math.sin(math.radians(60*k)),r))}" fill="none" stroke="#6E6E6E" stroke-width="0.8" stroke-linejoin="round"/>' for k in range(6)]
m+=cube(c,c,r,'#6E6E6E','#6E6E6E','#6E6E6E')
m[-2]=m[-2].replace('#6E6E6E','#6E6E6E" opacity="0.55'); m[-1]=m[-1]
put('icon-mono.svg',svg(14,'\n  '.join(m)))
