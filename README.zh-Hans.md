[![Build and Test](https://github.com/cfanmaoli/nimble-commander/actions/workflows/build.yml/badge.svg)](https://github.com/cfanmaoli/nimble-commander/actions/workflows/build.yml)

# NC Fork

[English](README.md) | **简体中文**

NC Fork 是 [Nimble Commander](https://github.com/mikekazakov/nimble-commander) 的社区维护分支。
Nimble Commander 是一款面向 macOS 的免费双栏文件管理器，主打速度、纯键盘操作和可定制性。

上游在 1.9.0 发布后停止维护，本分支从该版本继续。自 **2.1.0** 起，应用由 **Nimble Commander-Fork**
正式更名为 **NC Fork**，同步启用新 Bundle ID（`io.github.cfanmaoli.NCFork`）与全新原生 macOS 应用图标，
菜单栏更简洁且可与原版 Nimble Commander 并存。旧版配置目录
`~/Library/Application Support/Nimble Commander-Fork` 会在首次启动时自动迁移至 `NC Fork`。

项目网站（含下载与更新说明）：[cfanmaoli.github.io/nc-website](https://cfanmaoli.github.io/nc-website/)。

![](Docs/nc.png)

## 默认就是中文

本分支内置简体中文本地化，开箱即用：

- 菜单、偏好设置、各文件操作对话框、错误提示、权限申请等界面文案都已翻译，约 1,460 条字符串。
- 在中文系统上安装后直接显示中文界面，**不需要**另外下载语言包或重新编译。
- 应用只内置英文和简体中文；其它语言请到 [nc-language](https://github.com/cfanmaoli/nc-language) 仓库
  下载对应的 JSON 文件，再到 **偏好设置 → 语言** 导入并重启即可。
- 想参与翻译：语言文件集中放在 [nc-language](https://github.com/cfanmaoli/nc-language) 仓库，
  克隆后修改 `languages/en.json` 并提交 PR；也可以在本机导出 JSON、翻译后导入预览。不需要 Xcode。

用户手册已提供中文版：[Docs/Help.zh-Hans.md](Docs/Help.zh-Hans.md)；尚未翻译的还有 [WHATS_NEW.md](WHATS_NEW.md) 和部分开发文档，欢迎补充。

## 本分支的改动

- **同步文件夹** —— `命令 > 同步文件夹…` 提供类 Total Commander 风格的双栏目录同步面板，支持不对称模式、
  递归子目录、按内容比较、忽略日期、方向过滤、目录与过滤器历史记录以及后台队列执行。
- **系统集成** —— 可在 *设置 → 通用* 一键将 NC Fork 设为 macOS 默认文件夹处理器与默认文件查看器，并随时安全恢复。
- **统一命令面板与目录跳转** —— `⌘P` 模糊检索命令、`⌃⌘P` Spotlight 快速跳转目录、`Esc` 异步唤出“打开方式”选择器。
- **现代 `libghostty-vt` 内置终端** —— 对侧面板集成终端升级至 `libghostty-vt` 引擎，支持真彩色（`truecolor`）、
  中文/CJK 输入法（`NSTextInputClient`）与平滑滚轮交互。
- **事务式归档编辑与 OpenSSH SFTP** —— 可在面板内直接编辑本地 ZIP、TAR、未加密 7z 归档（ZIP 支持零重压快路径）；
  SFTP 改用系统 OpenSSH 客户端并支持自定义端口挂载网络共享。
- **现代化设置窗口与 18 套高可读主题** —— 侧边栏分组卡片式设置界面并支持实时搜索；全面校对 18 套内置主题
  （Light、Dark、Classic、Solarized、Nord、Dracula、Gruvbox、One Dark、Tokyo Night、Catppuccin、GitHub、
  Rosé Pine、Monokai），顶栏外观与主题同步，支持一键还原全部主题。
- **仅支持 Apple Silicon** —— 应用本身和所有随附的静态库都只构建 arm64，不再支持 Intel（需 macOS 13 Ventura 及以上）。
- **语言包** —— 应用只内置英文和简体中文；其它语言的翻译集中在
  [nc-language](https://github.com/cfanmaoli/nc-language) 仓库，下载 JSON 后在 *设置 → 语言* 导入即可，
  不需要 Xcode、重新编译或重新签名。详见 [Tools/language-packs.md](Tools/language-packs.md)。
- **平铺视图** —— `显示 > 平铺`（快捷键 `Option + Command + B`）把当前目录及其所有子目录里的文件和文件夹
  一次性列在同一个面板里，处理层级很深的目录时不用来回进出。
- **废纸篓浏览与放回原处** —— 可以浏览 `~/.Trash` 和各卷废纸篓（`/Volumes/*/.Trashes/<uid>`），
  并将条目放回原来的位置。
- **可选的 RAR 支持** —— RAR 归档默认通过 libarchive 读取。如果需要完整的 RAR 支持（solid 压缩包、加密头与
  加密数据、多卷），可安装独立的 [ncrar-helper.app](https://github.com/cfanmaoli/ncrar-helper/releases)
  组件：它自己的代码采用 MIT 许可证，内置的 UnRAR 源码仍遵循 UnRAR 许可证；应用本身仍不包含任何专有代码。
  安装后在 *设置 → 压缩* 中启用，同一面板会显示是否已安装及版本号。详见
  [Docs/RarSupport.md](Docs/RarSupport.md)。
- **压缩设置** —— 压缩对话框默认使用的归档格式（zip、7z、tar）、算法与级别都可以在
  *设置 → 压缩* 里设置。
- **文件夹快速预览与体验增强** —— 对文件夹按空格即可在对侧展示摘要信息并异步计算大小；按住 Shift 拖拽防止误入子目录；
  支持可取消的归档扫描、拼音首字母与正则快速过滤、鼠标侧键前进/后退，以及本地证书签名后依然可用的特权助手。


## 海量目录下的性能

本分支还包含一组针对几十万条目目录的优化（以 100 万条目的目录为基准）。工程推理见
[Docs/Performance.md](Docs/Performance.md)，当前测量见
[Scripts/perf/README.md](Scripts/perf/README.md)，简表如下：

| | 之前 | 现在 |
|---|---|---|
| 100 万条目目录的首屏 | ~2.2 s | **~0.47 s**（先显示 4,096 行，主线程 `ui` 约 3–4 ms，其余继续流式加载）|
| 100 万条目目录里的单次变化 | 2.4 s（默认视图设置下整目录重载）| **~18–36 ms**（后台路径级 FSEvents + 增量补丁，主线程 `view` 约 0.5 ms）|
| 完整打开 100 万条目目录 | ~5.7 s CPU | **~2.75 s 墙钟**，其中 1.98 s 是内核枚举 |
| 100 万条目目录快速过滤（ASCII / 模糊搜索）| 秒级 `NSString` 扫描 | **~33–42 ms**（零分配 UTF-8 Arena 快路径）|
| 物理内存（100 万条目）| ~650 MB | **~406 MB**（列表自身 75.3 MB）|

以上数字是在 2.0.2（build 4692）、Apple M5 Ultra / 96 GB / macOS 27.2.1、外置 APFS 卷、100 万文件、预热缓存的条件下重新测得的。批量 Finder 标签预取已与本地化显示名一致限制在 20,000 条目以内，因此 20 万个全部带扩展属性的文件目录现约 **0.84 s** 打开（无 xattr 时约 **0.75 s**）；其他数据集与细节见
[Scripts/perf/README.md](Scripts/perf/README.md)。

### 无缓存实测（`F_NOCACHE` 直读直写与冷目录树）

为避免 macOS 页缓存（DRAM）导致吞吐虚高，以下文件操作与查看器查找均在造数与读写双向开启 `F_NOCACHE`（绕过系统页缓存直测真实 NVMe 存储）下测得，并附未预热真实系统目录树的冷遍历数据：

| 场景（无缓存 / 冷盘） | 实测数据（2.0.2，build 4692） |
|---|---|
| 256 MiB 大文件双缓冲字节复制（双向 `F_NOCACHE`） | **189 ms**（**1,352 MiB/s**） |
| 256 MiB 安全原子覆盖（`.nc.tmp.*` + `rename`，`F_NOCACHE`） | **178 ms**（**1,442 MiB/s**） |
| 256 MiB 全校验复制（`F_FULLFSYNC` 落盘 + 完整回读哈希，`F_NOCACHE`） | **369 ms**（**693 MiB/s**） |
| 2,000 × 4 KiB 小文件（`F_NOCACHE`）—— 字节复制 / 原子 Clone 覆盖 | **348 ms**（`5,749 文件/秒`）/ **304 ms**（`6,580 文件/秒`） |
| 256 MiB F3 查看器查找（`F_NOCACHE`，2 MiB 窗口）—— ASCII 区分/忽略大小写 vs UTF-16 | **116 ms**（`2,211 MiB/s`）/ **167 ms**（`1,529 MiB/s`）vs 360 ms（`711 MiB/s`） |
| 2,000 个真实源码文件（32 MiB 冷盘）压缩 —— 多线程 `TAR.ZST` vs `ZIP` (L5) | **61 ms**（`526 MiB/s`，2.88 MiB）vs 472 ms（`68 MiB/s`，4.06 MiB） |
| 冷遍历 `CalculateDirectorySize`（未预热 macOS SDK Frameworks，13,291 项 / 2,278 目录） | 首次冷跑 **48.2 ms**（温缓存 28.8 ms vs 旧版串行 `lstat` 78.8 ms） |

平铺视图与“查找文件”面板也各有快路径（列式树枚举、并行的文件名/内容搜索），测量与实现在
[Docs/VFS-Peel-Evaluation.md](Docs/VFS-Peel-Evaluation.md)。
## 从源码编译

见 [Docs/Building.md](Docs/Building.md)。随附的第三方库已经为 arm64 预编译好，需要自己重建时运行
`3rd_Party/bootstrap.sh`。

## 文档

用户手册见 [Docs/Help.zh-Hans.md](Docs/Help.zh-Hans.md)（简体中文）与 [Docs/Help.md](Docs/Help.md)（英文）。

## 更新日志

每个版本的改动见 [WHATS_NEW.md](WHATS_NEW.md)。

## 参与贡献

欢迎提交代码、报告问题和贡献翻译 —— 见 [CONTRIBUTING.md](CONTRIBUTING.md)。
本项目由 DeepSeek 在人工全程监督与审查下编写。

## 许可证

NC Fork 以 GNU 通用公共许可证第 3 版发布。
版权所有 (C) 2013-2026 Michael Kazakov，以及 NC Fork 的各位贡献者对其改动的部分。

可选的 RAR 支持组件（`ncrar-helper.app`）是独立程序：它自己的代码采用 MIT 许可证，内置的 UnRAR 源码由
RARLAB 以 UnRAR 许可证分发；它不属于本应用，也不受 GPLv3 约束。
