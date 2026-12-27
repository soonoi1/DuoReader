# 折卷 DuoReader

v1.0.8 · 公开源码快照。项目代码暂未授予开源许可，第三方依赖和模型适用各自的许可。

原生为 **iPhone Duo**（iOS 27 折叠屏）打造的中文阅读与 AI 有声书 App，配套零第三方依赖的 **Windows Breeze 异步批量中转服务端**。

---

## 核心特性

### 1. iPhone Duo 折叠屏深度原生适配
- **铰链姿态与中缝感知**（`onHingeChange` / `DeviceHinge` / `reservedRegions(kind: .division)`）：
  - **5.4 寸外屏**：全面屏无边排版，隐藏顶部/右侧状态栏（时间、Wi-Fi）充分利用外屏阅读空间；
  - **7.6 寸展开内屏**：自动左右双页书本摊开布局，自带中缝避让与书脊阴影；
  - **横折桌面听书台（Tabletop Audio Deck）**：半折立放时自动切换上屏正文 + 下屏触控听书控制台；
  - **内外屏独立字号与行距配置**，所有屏幕姿态与角度均支持稳定呼出阅读菜单。

### 2. 全功能阅读器与目录自动定位
- **5 种翻页模式**：`仿真（3D 纸页卷曲，内屏支持中缝双页仿真）` / `覆盖` / `平滑` / `无动画` / `滚屏`；
- **滚屏无缝自动连章**：上下滑动到达章节末尾时自动预加载并衔接下一章，无需手动点击切换；
- **目录自动定位**：阅读器目录、听书播放器目录及书籍管理页打开时均自动滚动居中到当前阅读/播放进度章节，支持一键「定位当前」与正序/倒序切换；
- **升级安全与完整管理**：App 升级保留全部已下载书籍、阅读进度、书签、缓存配音与语音包配置，支持书籍与语音包批量管理删除。

### 3. 内置搜书浏览器 + 高速并发抓书 + 深度视觉渲染防反序/补缺字
- **内置搜书浏览器**（`WebNovelBrowserView`）：直接输入书名即可在 App 内通过 **必应 / 百度 / 搜狗 / Google** 实时检索，内置完整网页浏览（前进/后退/刷新/自动识别「去目录」按钮），进入任意小说详情页或目录页后点击底部 **「抓取当前页全本」** 即可一键后台高速解析并精排入库；
- **本地与直链导入**：支持本地 TXT / EPUB 导入、直链下载及手动粘贴网页目录抓取；
- **10 路（可选 6/10/16 路）后台并发抓书 + 持久化断点续传**：每抓完一章实时存盘并持久化抓取记录、原链接与章节清单；切去后台自动保底防卡死并在返回前台时自动续传，App 关闭或被系统杀后台后重开可一键「继续抓取」或「先入书架」；
- **自动修复复杂排版网页**（`WebPageContentRenderer` + `WebNovelScraperService`）：
  - 自动检测并切换 6 路并发 `WKWebView` 视觉渲染池，忠实还原 `direction: rtl; unicode-bidi: bidi-override` 倒序文本；
  - 通过 `getComputedStyle` 提取 CSS `::before` / `::after` `content` 补全反爬缺失字，自动过滤 `display:none` / `font-size:0` 隐藏干扰字；
  - 自动识别并拼接章内「下一页」分页，自动剔除「最新章节」预览项与修正倒序目录；
  - 支持对已有网页书籍「一键重新解析修复全书排版」及单章魔棒即时修复。

### 4. 纯开源离线中文男声 + 3.0x 变速不变调听书播放器
- **彻底移除系统机械语音**：基于 GitHub 开源 [`k2-fsa/sherpa-onnx`](https://github.com/k2-fsa/sherpa-onnx)（v2.0.3）内置双中文纯男声神经网络模型：
  - **Kokoro v1.1-zh**（8 款精选中文男声 `zm_009` ~ `zm_091`）
  - **Piper 超文**（轻量 int8 极速中文男声）
- **全新听书播放器模式**：支持 **「边听边读」**（高亮实时滚动跟随，点击任意段落跳读；7.6 寸内屏左右分栏）与 **「纯听书播放器」**，实时切换音色/模型、定时关闭、后台自动连播下一章；
- **最高 3.0x 变速不变调**：基于 `AVAudioEngine + AVAudioUnitTimePitch` 实现 `0.65x ~ 3.0x` 实时变速不变调，听书正文、标题、字幕与 TTS 输入全程自动转为简体中文。

### 5. Windows Breeze TTS 2 异步批量中转（v3 固定声纹 + 智能多路动态公网寻址）
- **永久固定声纹锚点库**：在 Windows 中转端永久锁定 `ref_audio + ref_text` 声纹样本（内置沉稳说书 / 低沉磁性 / 清朗青年 3 套男声，并支持新建描述抽卡或上传参考音永久锁定），彻底解决前后段落/章节音色不统一；
- **全场景一键试听**：所有 Breeze 固定音色与直连预设均支持一键试听；
- **按本折叠中转队列 & 自动跳过补全**：支持从任意中间章节往后批量生成，自动跳过手机已缓存及 Windows 已完成/排队中的章节，智能补全缺失或失败的音频素材；同书批量任务按书目折叠展示，支持单本拉取、一键清空已完成与清除历史队列；
- **自动定期缓存清理守护进程**：Windows 端每 6 小时自动巡检清理，手机已拉取音频 24 小时后自动清理、未拉取超过 7 天自动清理、总音频缓存上限 2GB 按旧淘汰，并自动清理孤立临时文件与压缩 SQLite（永久保留固定声纹锚点与进行中任务）；
- 可配置局域网与自建 HTTPS 中转，支持网络切换后重新探测。公开版不含任何预设服务器或令牌。

---

## 项目结构

```text
.
├── project.yml                         # XcodeGen 工程配置
├── scripts/
│   └── download_tts_models.sh          # 一键下载 Kokoro v1.1-zh & Piper 超文开源男声模型
├── DuoReader/
│   ├── App/                            # 入口与 Info.plist
│   ├── DuoAdaptation/                  # iPhone Duo 铰链姿态监控与分页引擎
│   ├── Models/                         # 小说、阅读设置、语音与中转数据模型
│   ├── Services/                       # 音频引擎(3x)、离线神经TTS、并发爬虫、WKWebView渲染、Breeze中转客户端
│   ├── Views/                          # 书架、抓书导入、双屏阅读器、听书播放器、AI配音工作台
│   └── Resources/                      # 图标、内置公版起步书目、TTSModels 目录
└── WindowsBreezeRelay/
    ├── breeze_relay_server.py          # Windows 零依赖异步批量中转服务端 v3（固定声纹+双栈+动态IP信标）
    ├── start_relay.bat                 # Windows 启动脚本
    ├── beacon_config.example.json      # 动态公网 IP 信标配置示例
    └── README_WINDOWS.md               # Windows 部署说明
```

---

## 快速构建（macOS / Xcode）

需要安装 **Xcode 27.2+** 与 **XcodeGen**（`brew install xcodegen`）：

```bash
# 1. 下载开源中文男声 ONNX 模型到 DuoReader/Resources/TTSModels/
./scripts/download_tts_models.sh

# 2. 在 project.yml 修改 Bundle ID 为自己的唯一标识后生成工程
xcodegen generate

# 3. 打开或命令行编译
open DuoReader.xcodeproj
# 真机运行前在 Xcode 中选择自己的签名团队
```

> **提示**：由于开源 ONNX 权重文件超过 GitHub 单文件 100MB 限制，`DuoReader/Resources/TTSModels/` 默认不提交至 Git，克隆仓库后执行 `./scripts/download_tts_models.sh` 即可自动还原全部模型文件。

---

## Windows Breeze 中转服务端部署

参阅 [Windows 部署说明](WindowsBreezeRelay/README_WINDOWS.md)。仅导入、合成及使用已获授权的内容与声音。
