# 界面库：架构方案（2026-12-22）

用户 2026-12-22 的目标：用 basalt 写组件库；和 HTML、DOM、CSS、属性、行为保持一定的一致；`vue-tsx-pro` 的组件用 AST 转换加代理手改映射过来；
画到 canvas（WebGPU）、Vulkan、Metal。这篇回答：架构怎么分、怎么模拟运行来验证、无障碍和输入怎么做、文字排版依赖什么、组件怎么写、状态怎么映射。

**用户 2026-12-22 定：组件是结构体、树是返回值**（第 4 节的甲）。标“自己定的”是建议；第 13 节是还没定的。
同一天又定：**新开仓库做**（`C:\code\basalt-ui`，这个仓库只做配合，`std.core.ui_state` 是给立即模式的、对不上，删掉了，状态存储在新仓库重写）；**热重载要做好**；组件分到几个工作树和分支并行做，和 ORM 等主线一起推进；
**做大部分合适的组件、不是全部，以后做 IDE 要用的要做好**；**要有像素对照的工具**，辅助从 `vue-tsx-pro` 映射、保证一致。旧的研究在 `C:\code\basalt-llvm\docs`（ui-syntax、ui-runtime、styles、props），C++ 版的实现和设计在 `C:\code\basalt-cpp`，能沿用的都沿用。

## 1. 结论

1. **中间是一份和平台无关的“文档”**：元素树、属性、事件、焦点、样式、排版、无障碍都在这里，名字和行为照 HTML / DOM / CSS / ARIA；它只产出绘制指令，不碰窗口和 GPU。
2. **两头都薄**：GPU 三个后端（WebGPU、Vulkan、Metal）只会画六七种图元；系统外壳（窗口、输入、输入法、剪贴板、读屏）一个平台一份。
3. **组件是结构体，树是返回值**：字段就是属性，`render` 返回元素树。和 TSX 一一对应，能机械转换；**现在的 basalt 不加语法就能写**（已经编过、跑过一个原型，第 4 节）。
4. **拿真浏览器当标准答案**：同一棵树导出成 HTML 交给 Chrome 排版，逐个比盒子；同一个组件在 `vue-tsx-pro` 里和在这边各跑一遍，比无障碍树、键盘行为和截图。

```
组件库 kit（Button、Select、DataTable……）   应用
        │ 返回元素树、收事件
文档 ui.dom        元素、属性、事件派发、焦点、选区、表单、顶层（popover / dialog）
   ├ ui.style      sx、token、状态条件、过渡和动画 → 算好的样式
   ├ ui.text       字体、整形、断行、双向、光标和选区的位置
   ├ ui.layout     block / inline / flex / grid / table / 定位 → 每个节点的盒子
   ├ ui.a11y       无障碍树（ARIA 的角色、名字、状态）
   └ ui.paint      绘制指令（和平台无关）
        │                                          │ 事件、无障碍操作
ui.gpu：webgpu │ vulkan │ metal │ 软件光栅      ui.shell：windows │ web │ macos │ linux │ 无窗口（测试）
```

箭头只往下：`ui.dom` 不认识任何平台，`ui.gpu` 不认识元素。放独立仓库（用户 2026-12-13 定的：界面组合在独立的仓库做），每个框是一个包。

## 2. 规模：`vue-tsx-pro` 实际用到多少（2026-12-22 量的）

| | 数 | 说明什么 |
|---|---|---|
| 组件文件 | 262 个 `.tsx` | 其中 **190 个不直接碰 DOM 接口**，只有 72 个用 `getBoundingClientRect`、`querySelector`、`scrollTop` 这些 |
| 文档站的例子 | 742 个 `.tsx` | 现成的一致性测试输入（第 9 节） |
| HTML 标签 | `div` 439、`span` 302 处，其余 40 来种 | 不用实现整个 HTML |
| 事件 | `click` 290、`keydown` 128、`change` 100，其余 20 来种 | 同上 |
| CSS | 一百多个属性；选择器只有零星几处（`:has`、`:nth-child`、伪元素） | 样式都写在元素自己身上，**不用做选择器和层叠** |
| 特别的 | `popover` / `dialog` 的顶层、`@starting-style` 29 处、容器查询约 20 处、表格布局 | 要做的“硬骨头”就这几样 |

C++ 版已经照 `vue-tsx-pro` 移植过约 140 个组件（5.5 万行）、界面部分有 474 个测试：行为上的坑大多踩过，是移植时的第二份参照。

## 3. 和 HTML / DOM / CSS 一致到什么程度

原则（自己定的）：**名字和语义照抄，机制不照抄**。写过网页的人、见过大量 HTML 的代理，看名字就知道是什么；不搬浏览器为了历史和不可信内容背的东西。

| | 照抄 | 不做 |
|---|---|---|
| 元素 | 标签名和自带的行为：`button` 能聚焦、空格松开触发，`label` 点了转给控件，`input` 的各种 `type`，`dialog` / `popover` 进顶层、Esc 关闭 | HTML 解析、`innerHTML`、自定义元素、`iframe` |
| 属性 | `id`、`title`、`tabindex`、`disabled`、`aria_*`、`data_*`、`inert`、`hidden`：同名，横线换下划线 | 属性和 DOM 属性两套：只有一套、有类型 |
| 事件 | 名字、捕获 → 目标 → 冒泡、`prevent_default`、`stop_propagation`、`pointer` 捕获、`beforeinput`、`composition*` | 旧的 `mouse*` / `touch*` 兼容事件 |
| 查询 | `rect(node)`、`contains`、`closest`、`scroll_into_view`、`focus`；尺寸变化、进入视口做成声明式的监听 | 字符串选择器 `querySelector`：用节点引用 |
| CSS 值 | 属性名、`em` / `rem` / `%` / `calc`、盒模型、flex、grid、table、`position`（含 `sticky`）、溢出滚动、渐变、阴影、变换、滤镜、过渡 | 字符串值：都有类型，写错是编译错误 |
| CSS 规则 | 状态条件（`hover`、`focus_visible`、`checked`、`open`……）、容器查询、媒体条件、`starting_style`、继承 | 选择器、优先级、`!important`、全局样式表 |

一处有意不同：C++ 版只许 `hover` 改外观（保证悬停不重排）。这里照 CSS 允许改任何属性，改到影响排版的在 `ui why` 里标出来——移植时不用逐个改写。

## 4. 组件怎么写

同一个开关，先看 TSX，再看两种 basalt 写法。

```tsx
<Switch _checked={notify} loading={saving} propsThumb={{ sx: styles.big }}>接收通知</Switch>
<Button variant="ghost" tone="danger" icon={Trash2} onClick={remove}>删除</Button>
{items.length > 0 && <List>{items.map(it => <Row key={it.id} item={it} />)}</List>}
```

**甲：组件是结构体，树是返回值**（用户 2026-12-22 定的）

```zig
return div(c, .{ .sx = .{ .display = .flex, .gap = .sm } }, .{
    Switch{ .checked = .to(&s.notify), .loading = s.saving, .thumb = .{ .sx = big }, .children = "接收通知" },
    Button{ .variant = .ghost, .tone = .danger, .icon = &lucide.trash_2, .on_click = c.on(remove), .children = "删除" },
    if (items.len > 0) List{ .children = c.each(items, |it| => Row{ .key = it.id, .item = it }) } else null,
});
```

**乙：立即模式，事件是返回值**（C++ 版、zig-world 的写法）

```zig
const row = c.flex(.{ .gap = .sm });
defer row.end();
_ = c.switch_(&s.notify, "接收通知", .{ .loading = s.saving, .parts = .{ .thumb = .{ .sx = big } } });
if (c.button("删除", .{ .variant = .ghost, .tone = .danger, .icon = &lucide.trash_2 }).clicked) remove(s);
if (items.len > 0) { … for it in items { c.push_key(it.id); row_item(c, it); c.pop_key(); } }
```

| | 甲：返回树 | 乙：立即模式 |
|---|---|---|
| 和 TSX 对应 | 一一对应：标签 → 结构体，属性 → 字段，孩子 → 元组。转换器能直接出 | 要改写结构：`onClick` 变成 `if (….clicked)`，孩子变成语句 |
| DOM 的事件 | 冒泡、捕获、“使用方先处理、`prevent_default` 就跳过组件自己的”照原样 | 只有返回值，这些要另想办法 |
| 组件只重跑变了的 | 天然（组件是值，轮到它时才跑 `render`，属性没变就不跑） | 要靠运行时跳过，事件来了还得重跑一遍拿返回值 |
| 写法 | 嵌套深，结尾一串 `})` | 平，就是语句；`for` / `if` 直接写 |
| 回调 | 要把用到的变量存进闭包 | 没有闭包 |
| 工具 | 都是普通代码，补全、跳转、重命名现成 | 同左 |

用户 2026-12-22 定用甲：这次的目标是**对齐 DOM、能从 TSX 转**，甲在这两条上都直接。2026-12-06 旧稿建议乙，当时的目标是“写起来最短”。

组件的定义：

```zig
/// 开关：立即生效的开 / 关
pub const Switch = struct {
    checked: Bind(bool) = .own(false),   // 可双向绑定
    loading: bool = false,
    disabled: bool = false,
    children: Children = .{},
    thumb: Part(span) = .{},             // 部件：对应 propsThumb
    ..Attrs(input),                      // 没单独列出的属性落到主元素上，对应 ...rest

    pub fn render(p: *const Switch, c: *Cx) Node { … }
};
```

2026-12-22 用现在的 basalt 写了一个小原型：组件当值、孩子是混着文字 / 组件 / 可选组件的元组、双向绑定、点击改状态再画一遍，都编得过、跑出来对。`..Attrs(input)` 这种字段展开和 `c.on(…)` 还没有，见第 11 节。

属性层层合并（配方 → 主题 → Provider → 使用方 → 组件受管）照旧稿 `props.md`，规则和 `vue-tsx-pro` 的 `mergeAttrs` 相同；受管的属性使用方写了是编译错误。

## 5. 状态怎么映射

组件函数的执行时机和 Vue 不同，这是转换时最要留意的一处：Vue 的组件函数体只跑一次、`return` 的渲染函数每次重跑；这里 `render` 每次重跑，状态放在 `State` 结构体里，跨次保留。

| `vue-tsx-pro` | basalt | 说明 |
|---|---|---|
| `let n = _state(0)` | `State` 里的字段 `n: i32 = 0`，`const s = c.state(State)` | 每个组件实例一份 |
| `_derived(expr)` | 直接写表达式；算得贵的 `c.memo(.{依赖}, …)` | |
| `_effect(fn)` | `c.effect(.{依赖}, …)`，返回清理函数 | 画完以后跑；依赖要写出来（没有代理，看不见读了什么） |
| `_checked={x}` | `.checked = .to(&s.x)` | 取地址，一眼看出会写回 |
| 只给值 | `.checked = .of(x)`（受控）、`.own(true)`（组件自己记） | 三种写法各有名字，不靠“值可不可写”去猜 |
| `createContext` / Provider | `c.provide(Theme{…}, 子树)`、`c.use(Theme)` | |
| pinia、共享的 `_state` | `Signal(T)`：读的时候登记，写了只让读过它的组件重跑 | |
| `ref` 拿元素 | `NodeRef` 字段 | |
| `data-state`、`aria-checked` | 元素的状态位；`sx` 里的 `.checked = .{…}` 按它生效 | 组件不用自己拼样式，和 `_checked` 条件别名一样 |

**什么时候重画**（自己定的）：事件处理完，拥有这个处理函数的组件自动标脏；`Signal` 写了标脏读过它的；属性变了标脏那个组件。标脏的重跑 `render`，新旧两棵树按“类型 + 位置或 key”对上，只更新变了的节点。不用写“通知界面更新”。

漏标的防线：测试和 debug 档定期把跳过的组件真跑一遍，结果不一样就报出是哪个组件。

## 6. 一帧怎么走

输入 → 事件派发 → 重跑标脏的组件 → 算样式 → 排版 → 绘制指令 → GPU。每步只做脏的部分，没事不出帧。

- 改颜色只重录那个节点的指令；滚动、位移、透明度动画只改变换，内容不重排。
- 排版的“脏”往上冒到尺寸不依赖孩子的节点就停。
- 树和属性放每次重跑各自的内存区，稳定时不分配。
- 目标沿用旧稿：1000 个节点从头建和排版 < 0.3 ms，改一个叶子 ≤ 0.05 ms。C++ 版量到的是 0.26～0.30 ms 和 0.67～0.79 ms，后一项靠“只重跑变了的”去改进。

## 7. 画：一份着色器，三个后端

绘制指令只有几种：圆角矩形（填充、边框、渐变）、阴影、字形、图片、矢量路径、裁剪、分层（透明度、背景模糊）。每帧一次上传、按顺序实例化地画。

| | 做法 | 现状 |
|---|---|---|
| 着色器 | 只写一份 `.bsl`，编译器出各家的格式 | SPIR-V、WGSL 已经能出图形着色器，在真 WebGPU 里画过；**MSL 没有**，照 WGSL 那份（约 740 行）写一个 |
| Vulkan | Windows、Linux、安卓 | 要写；参考 zed 的 gpui、vello、wgpu（用户 2026-12-22 定：basalt-cpp 的窗口、画布、Vulkan 不够好，不从它移植） |
| WebGPU | 浏览器：basalt 编成 wasm，经一层很薄的 JS 调浏览器 | 目标有了，JS 那层没有 |
| Metal | macOS、iOS，经 Objective-C 运行时调 | 没有；靠 GitHub 的 macOS 机器验证 |
| 软件光栅 | 没有显卡的机器、测试的标准图 | ✅ `basalt-ui` 的 `paint/`：每个像素按准确的面积算，参考 font-rs、stb_truetype（2026-12-22） |

**为什么不只写 WebGPU 一套、桌面用 Dawn / wgpu 转**：那样只写一个后端，但要带一个很大的 C++ / Rust 依赖、启动时翻译着色器，也没法和引擎共用一个 Vulkan 设备。界面只要六七条管线，估计一个后端一两千行，自己写更合算（自己定的）。接口照 WebGPU 的样子设计，以后想换也接得上。

浏览器的 WebGPU：Chrome、Edge、Safari 26、Firefox 都已有，但 Linux 和安卓覆盖还不全（查到的资料是 2025 年底的），做到那一步时再查一次，要不要 WebGL2 兜底到时定。

## 8. 文字

| 环节 | 用什么 | 理由 |
|---|---|---|
| 整形（字形选择、连字、定位） | ✅ 自己的 `shape/`（用户 2026-12-22 定，从 harfrust、HarfBuzz 用语法树转过来再改） | 去掉一个 C++ 依赖；拿 HarfBuzz 自带的用例和本机 512 个字体逐条对过，HarfBuzz 只留在核对测试里 |
| 画字形 | `hb-gpu` 的格式，编码是自己的 `font/`（从 HarfBuzz 转来） | 任意缩放清晰、有彩色字形；**自带 WGSL、MSL、GLSL、HLSL 四种着色器**，正好盖住三个后端 |
| 字素、词、断行 | `std.core.text` | 已经有了（UAX #29、#14，含中文断行规则） |
| 双向文字、文字方向 | ✅ `std.core.text.bidi`（UAX #9） | 不靠系统的 ICU |
| 段落、行盒 | 自己写，照 CSS 的规则 | ✅ `text/paragraph.bsl` |
| 找字体、缺字回退 | 系统的：DirectWrite、CoreText、fontconfig | 不打包字体 |

**浏览器里拿不到系统字体**，这是网页版最大的麻烦。两条路：自带字体（中文几 MB，按字分片下载，和桌面一致）；或者让浏览器的 2D canvas 把字画进贴图再给 GPU 用（不用下载字体，但排版细节和桌面会有出入）。建议先做自带字体加分片（自己定的），第二条留着。

编辑（光标、选区、撤销、输入法预编辑）用已有的 `engine/text`（rope、selection、patch）加 C++ 版 `text_edit` 的行为。

## 9. 怎么模拟运行来验证

核心不依赖窗口和 GPU，所以测试就是普通的 `basalt test`：时间由测试拨，输入由测试给。

```zig
test "开关：空格切换，加载中不切换" {
    var t = ui.Harness.init(testing.allocator(), .{ .width = 400 });
    defer t.deinit();
    t.show(App{});
    const sw = t.get_by_role(.switch_, "接收通知");
    t.tab();
    try #expect(t.focused() == sw);
    t.press(.space);
    try #expect(sw.checked() and t.state(App).notify);
    t.advance(200); // 毫秒：过渡走完
}
```

一层比一层贵，下面的先跑：

| 层 | 比什么 | 标准答案从哪来 |
|---|---|---|
| 1 逻辑 | 事件、焦点、状态、无障碍树 | 断言（查找方式同 Testing Library：按角色和名字，不按内部结构） |
| 2 排版 | 每个节点的盒子 | **真 Chrome**：同一棵树导出成 HTML，在无头 Chrome 里取 `getBoundingClientRect` 比。另有 Taffy 的 1691 个现成排版用例 |
| 3 组件行为 | 角色、名字、状态、键盘走一遍的结果、部件的位置 | **原版 `vue-tsx-pro`**：742 个例子两边各跑一遍，喂同样的操作，比无障碍树 |
| 4 画面 | 截图，允许小差异 | 软件光栅的标准图；再抽样和原版的截图比 |
| 5 后端 | 三个后端离屏画同一组指令，结果一致 | 软件光栅；CI 上没有显卡，用软件实现的 Vulkan |
| 6 随机 | 随机事件序列不崩、焦点不丢、“跳过”和“全部重跑”结果相同 | 不变量 |

标准答案在本机或 CI 里生成一次、存成文件，平时测试不用开浏览器。

**给代理用的入口**：无窗口跑一个界面、打印无障碍树、截图、点击、输入，做成命令行和 MCP。代理移植组件时能自己看见结果、自己对照。

## 10. 输入和无障碍

**输入**：外壳把各平台的消息翻成同一套事件（指针、键盘、滚轮、输入法、拖放），时间戳一起带上。

- 键盘事件分“哪个键”（`code`，物理位置）和“打出什么”（`key`），同 DOM；快捷键写 `mod+s`，macOS 上是 ⌘，别处是 Ctrl。
- 命中测试用用户正看着的那一帧的盒子。
- 各元素的键盘行为照 WAI-ARIA 的键盘规范；C++ 版和旧稿已经列清楚（空格松开才触发、焦点环只在键盘聚焦时画……）。
- 输入法：预编辑文字画在光标处、候选窗跟着光标。Windows 的做法 C++ 版有。

**无障碍**：元素对齐 HTML，角色和名字大多自动有（`button` 就是按钮，名字取它的文字）。`ui.a11y` 按 ARIA 的规则算出一棵树，各平台只做转交：

| 平台 | 做法 |
|---|---|
| Windows | UI Automation，移植 C++ 版（支持虚拟表格里还没建出来的行，有用真客户端读的测试） |
| 浏览器 | canvas 旁边放一棵**看不见的真 DOM**，只有语义；文字输入用真的 `<input>`，手机键盘、自动填充、输入法才正常。Flutter 的网页版就是这样做的 |
| macOS、Linux、手机 | **AccessKit** 的 C 接口（现成覆盖 macOS、iOS、Linux、安卓） |

读屏发来的操作（点击、设值、滚动）排进同一个事件队列，组件分不出是人点的还是读屏点的。

另有几样一开始就要留位置：高对比度、减少动效、系统字号缩放、从右到左；以及 debug 档的检查——能点的东西没有名字、焦点进不去、对比度不够，直接报。

Chrome 正在试用“把真 HTML 画进 canvas”的接口，能省掉那棵隐藏的 DOM，但还是试用期、接口名还在改，先不依赖。

## 11. 语言和标准库要补的

| 要补 | 为什么 | 大小 |
|---|---|---|
| `#fn_box(…)` 能直接交给可空的回调字段（`?Fn(…)`） | 原型里碰到：普通 lambda 认，它不认 | 小，是缺口 |
| 事件处理的短写法 `c.on(…)`：lambda 用到的变量按值存进组件的内存 | 现在要写 `#fn_box(c.a, [s] \|e\| => …)`，每个事件都写一遍太啰嗦 | 中，写法要再定 |
| 把一组字段展开进结构体（`..Attrs(input)`） | 每个组件都要带上元素的全部属性 | 中 |
| MSL 后端 | Metal | 中 |
| 双向文字（UAX #9） | 阿拉伯文、希伯来文 | 中 |
| wasm 调浏览器的接口层 | 网页版 | 中 |

## 12. 从 `vue-tsx-pro` 转过来

转换器用 TypeScript 写（直接用 TypeScript 的语法树和类型），一个 `.tsx` 出一个 `.bsl`：

| 机械转 | 留给代理 |
|---|---|
| `Props` 接口 → 结构体字段，注释、默认值照搬 | `getBoundingClientRect`、`ResizeObserver`、手动滚动这些命令式代码（72 个文件） |
| JSX → 结构体和元组；`&&`、三元、`.map` → `if`、`c.each` | `_effect` 的依赖 |
| `css.create` / 配方 → 常量样式，token 同名 | 只在 setup 里跑一次的代码 |
| `_state`、`_derived`、`_bindable` → 第 5 节的写法 | Vue 生态的库（pinia、vue-router、CodeMirror） |
| `aria-*`、`data-*`、事件名 | |

转不了的地方留下原文和标记，不猜。代理改完，用第 9 节第 3 层和原版对照，**过了才算移植完**；进度看清单，做法同 ORM 移植 easy-query 测试那样。

先移植工具模块（浮层定位、焦点、漫游焦点、虚拟列表、拖动），再移植组件：组件大多只是用它们。

## 13. 还没定的（先照建议做，用户另有指示再改）

1. **先做哪个平台**：建议 Windows + Vulkan 先打通，再浏览器，最后 Metal。这台电脑上能直接看、直接验。
2. **网页版的定位**：建议当“同一个程序也能在浏览器里开”，不取代 `vue-tsx-pro`。画在 canvas 上就没有页内查找、浏览器翻译、搜索引擎收录，首次要下载 wasm 和字体；纯网页产品继续用原来的更好。
3. **第三方库**：AccessKit（macOS、Linux、手机）直接调。它是 Rust 写的，要用编好的库；不想带的话 macOS、Linux 各自写一份。

## 14. 顺序

每一步都能单独验证，过了再往下：

1. **骨架**：元素树、事件、焦点、状态、无窗口测试；Button、Switch、TextField 三个组件只过第 1 层。目的是把写法定死。
2. **排版和文字**：和 Chrome 比盒子；软件光栅出第一张图。
3. **Windows 能用**：窗口、Vulkan、输入法、读屏；一个真的窗口程序。
4. **转换器 + 第一批组件**：约 30 个（按钮、输入、选择、浮层、对话框、列表），742 个例子里对应的那些两边对照。
5. **其余组件**，按目录分批。
6. **浏览器**，再 **Metal**。两步都不动上面的代码；动了说明分层错了，回头改分层。
