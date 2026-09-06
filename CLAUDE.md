# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 项目是什么

Amber（琥珀护眼）是一个 macOS 菜单栏应用，按用户作息连续调整屏幕**色温**与**相对亮度**。
纯 SwiftPM 可执行目标，无第三方依赖，无网络请求。

它有**两个**目标，任何改动都要说清服务的是哪一个：

1. 让亮度与色温在**任何时间**都处于人眼舒适区间 —— 自变量是**环境照度**（目前几乎未实现，只有一个常数下限）
2. 减少**夜间**光对昼夜节律和睡眠的干扰 —— 自变量是**时刻**（实现扎实）

两个目标在夜间直接冲突（舒适要光，节律要暗）。文献里的 cd/m² 数字测的**不是同一件事**
（容许边界 / 主观最优 / 任务绩效 / 生理终点），并排放进一个区间就会得出「文献相差六倍」
这种错误结论。引用数值时必须带上它的构念和实验条件。

## 命令

```bash
swift build                                    # debug；本地开发用这个
TZ=Asia/Shanghai ./.build/debug/Amber --selftest   # 11 项自检，✗ 计数必须为 0
python3 Scripts/check-localization.py          # 四语言 key 一致性
python3 Scripts/check-readme-parity.py         # 两份 README 的语言无关部分对齐
./build.sh                                     # 打包 arm64 .app 到 build/
./build.sh --install                           # 打包并安装到 /Applications 后启动
./build.sh --universal                         # arm64 + x86_64（发布用）
```

**没有 `Tests/` 目录，也没有 XCTest。** `--selftest` 的 11 项检查就是事实上的单元测试
（`Diagnostics.run()`，`Diagnostics.swift:1212`）。要跑「单个测试」就直接改那里的调用清单，
或读它打印的分节输出。CI 跨 UTC / Asia/Shanghai / Asia/Kolkata / America/New_York /
Pacific/Auckland 五个时区各跑一遍。

**自检必须跑 debug 产物。** release 会把 `assert()` 整个编译掉，跑 release 二进制等于什么都没验，
而且照样全部打 ✓。发布流水线因此另外用 `--print-locale` 兜底（它不依赖 assert，资源丢了就
原样吐 key 并非零退出）。

### 诊断 CLI（`Diagnostics.runIfRequested()`，在 GUI 启动之前拦截）

```bash
./.build/debug/Amber --apply 2700 0.62          # 写 LUT → 回读比对 → 还原 → 再验
./.build/debug/Amber --compare-presets          # 预设落点、出厂亮度阶梯、交叉验证
./.build/debug/Amber --restore-test             # 还原保真度
./.build/debug/Amber --ambient [--watch <秒>] [--interval <秒>] [--out <csv>] [--guided]
./.build/debug/Amber --auto-brightness [on|off] # 读/写系统「自动调节亮度」
./.build/debug/Amber --print-locale             # 四语言资源能否加载
./.build/debug/Amber --render-ui <png> [--advanced]
```

用 `--auto-brightness off` 测完**必须用 `on` 还原**。

## 架构

### 一次决策的完整链路

**没有轮询循环。** 单个 `DispatchSourceTimer`，每轮结束时按 `Schedule` 算出的下次时刻重新武装
（平台段睡 15 分钟，爬坡段二分求 `holdTime`）。所有入口汇到 `Engine.refresh(force:)`
（[Engine.swift:88](Sources/Amber/Core/Engine.swift:88)）：

```
solar.events()                    天文/系统外观事件，纯钟表算术
BacklightReader.currentNits()     ★ 决策路径上唯一的环境输入（内置屏；外接屏返回 nil）
AutoBrightness.isEnabled()        只发布给 UI，不进 Schedule
Schedule.evaluate(...)            → LightTarget（关键帧 smoothstep + mired 空间 lerp CCT）
gamma.reassertIfStomped()         检查是否被 f.lux / Lunar 等抢走 LUT
applyToDisplays()                 gain 走 LUT，extraDim 走覆盖层
scheduleNextWake()
```

触发点：启动、定时器、`settings` 任何 `didSet`、菜单打开、学到日出日落、系统唤醒、
显示器热插拔、时钟/时区变化、自动亮度开关变化。

### 纯函数核心

`Schedule.evaluate` 与整个 `ColorScience` 不碰任何系统 API —— 这是自检能覆盖核心逻辑的原因。
新增逻辑尽量放进这两处，需要系统状态就作为参数传入（如 `backlightNits`）。

### 写入路径只有一条

`CGSetDisplayTransferByTable`（[GammaController.swift](Sources/Amber/Core/GammaController.swift)）。
在启动时抓到的**基线 LUT** 上做乘法，基线里含用户的 ColorSync 校准，绝不能覆盖。
还原时写回自己抓的基线，**刻意不用** `CGDisplayRestoreColorSyncSettings()` —— 实测它会把
内建 XDR 屏的校准曲线抹成线性斜坡且不会自己长回来。

覆盖层（`OverlayController`）只在两种情况下出现：需要压到硬件最低亮度以下（`extraDim`），
或某台显示器写不进 LUT 时自动回落。

## 三条硬红线

违反过一次就发了个补丁版（v1.1.1）。改动前先确认没有踩到：

1. **只写 gamma LUT，绝不写背光。** 写背光会和 macOS 自动亮度环打架。整个设计的前提是
   **分工**：绝对亮度归 macOS（按环境光），Amber 只做颜色和相对衰减。
2. **绝不显示编造的绝对物理量**（lux / nits / cd/m²）。`BacklightReader` 的输出是**模型值**，
   界面文案、README、代码注释都必须如实标注「估算 / modeled」，不得称为「实测 / measured」。
   v1.1.0 把出厂常量当实测显示，v1.1.1 就是为修它而发。
3. **决策路径绝不读 ALS。** `AmbientLightReader` 只服务 `--ambient` 诊断，字段刻意叫 `rawLevel`
   而不是 lux —— 那个值单位未经标定，不许进任何公式。

## 会静默失效的地方

- **改任何已发布的预设默认值**，必须 `Settings.currentPresetVersion` +1 并在
  `migrateSciencePresetIfNeeded()`（[Settings.swift:149](Sources/Amber/Core/Settings.swift:149)）
  加一档迁移。迁移用**等值守卫**（只改写仍等于上一版默认值的字段），用户手动调过的一律保留。
- **本地化缺 key 编译不报错**，只有切到那个语言才看得见 —— 靠 `check-localization.py` 兜。
  新增 `tr("...")` 必须同时改四个 `Localizable.strings`。
- **两份 README 只改一边**是最常见的文档回归。命令、表格数字、正文里的多位数、URL 都由
  `check-readme-parity.py` 逐条比对。
- **不要把 `build.sh` 改成 `swift build --arch arm64 --arch x86_64`。** 那条路走 xcbuild，
  接不到 `swiftLanguageMode` 直接构建失败；就算能过，产出的资源 bundle 是嵌套布局且保留
  规范大小写（`zh-Hans.lproj`），与原生构建的扁平 + 小写（`zh-hans.lproj`）不一致。
  `Localization.lproj(for:)` 因此做大小写不敏感查找，改它之前先读那段注释。
- **不要用 `Bundle.path(forResource:ofType:)` 精确匹配 lproj**，理由同上。

## 约定

- 代码注释、`build.sh`、`Scripts/`、CI step 名一律用**中文**；`README.md` 英文、
  `README.zh-Hans.md` 中文，两份并列维护。
- 注释解释**为什么**，尤其是「为什么不用那条看起来更自然的路」—— 现有注释大量记录了
  实测踩坑（私有符号、LUT 还原、bundle 布局、文献误引），保持这个密度。
- 引用文献要带作者、年份、期刊和实验条件；数值改动要能说出它服务哪个目标、来自哪个构念。
- 版本号无单一真值源，只存在于 git tag。打 `v*` tag 即触发 release workflow，
  `AMBER_VERSION` 由 tag 注入 `Info.plist`。
- 发布产物是 ad-hoc 签名、**未公证**，下载后需要
  `xattr -dr com.apple.quarantine /Applications/Amber.app`。

## 已知的开放问题

- **目标一基本没有实现**：`Schedule.comfortFloorNits = 20` 是常数、只有下沿没有上沿、
  按当前系数在有灯的房间里一次都不会触发。要做成随环境走，前提是先有可信的环境量。
- `README.md:102` 把「护眼」和「视觉舒适」当成一个构念，导致目标一在文档里缺席；
  `README.md:140` 搬「六倍 / 三倍」时丢了限定语（`Schedule.swift:184` 的注释是对的）。
- 热插拔顺序错：`GammaController.swift:174` 早于 `Engine.swift:211`，会先把旧目标写给新插的屏。
- `eveningBrightness = 0.55` 是唯一零推导的预设（夜间档有 40 行论证，傍晚档一行都没有）。
- `melanopicDER` 每次 `refresh()` 都算，全项目无消费者。
