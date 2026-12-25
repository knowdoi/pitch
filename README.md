# pitch — 演唱音高练习工具（HarmonyOS / ArkTS）

一款完全离线的演唱练习与分析应用：实时检测音高、按曲谱跟练、编辑简谱，并把每次演唱保存为带时间轴的录音存档。全部计算与数据存放都在本机完成，不含账号、订阅、支付、广告与云服务。

核心设计是**单一时间基准**：音高轨迹、波形、目标线与回放游标共用同一套样本计数与毫秒坐标，因此任意时刻的画面、曲线与声音可以精确对齐。

## 功能

| 模块 | 能力 |
|---|---|
| 实时测音 | 麦克风 PCM16 单声道 22050 Hz 采集，分帧检测基频，输出音名、频率、置信度与录音时长；检测在采集线程之外执行，不阻塞音频 |
| 工作台 | Canvas 叠加绘制波形、音高轨迹、目标线与时间刻度；跟随开关、横向/纵向浏览、0.5–120 秒缩放、双指缩放、纵向自动适配与锁定 |
| 本地存档 | 保存、列表、搜索、排序、重命名、可恢复删除；关系型数据库维护元数据索引，启动时重建派生索引 |
| 存档回放 | 播放、暂停、继续、停止与毫秒进度；由声音文件与音高侧车恢复完整时间轴，游标按整数样本进度推进 |
| 异常中断恢复 | 录音开始即写恢复标记；异常退出后从实际 PCM 长度生成修复副本、重写文件头并清洗有效音高点，原始文件保持不变 |
| 导出与备份 | 单条录音导出 WAV 到系统下载目录；整包 ZIP 备份与恢复，导入前校验压缩包结构、路径穿越、符号链接、展开上限与成员 SHA-256，校验通过才提交 |
| 跟练 | 内置曲谱可选，支持组数、上行/下行/不模进、速度、基调、目标八度与目标音标注；启动前编译全部事件并校验音域，按单调时钟的绝对截止时间调度，支持跟练中并行录音 |
| 钢琴 | A0–C8 共 88 键，多路发声上限 10 路，按下/松键/停止/移调边界与离页清理 |
| 简谱编辑器 | 0–7 与休止、八度、时值、拍号、调号、变音、附点、三连音、同音连线、单倚音；选区、复制粘贴、100 步撤销、试听，可另存副本并直接转入跟练 |
| 设置与隐私 | 偏好设置含 schema 版本、非法值回退与迁移；首启说明离线范围与麦克风用途，状态持久化，可再次查看 |

## 技术路线

**分层与状态流**

```text
UI（ArkUI 页面 / 组件 / Canvas）
      ↓ 单向状态与命令
Application（SessionController / ArchiveController / AppState）
      ↓ 接口
Domain（Pitch / Timeline / Score / Session / Settings / Archive / Backup）
      ↓ 平台适配
Infrastructure（AudioCapturer / AudioRenderer / SoundPool / RDB / File / Picker / Preferences）
```

页面只发命令并读取状态，状态变更集中在 store；业务规则放在 domain 的纯逻辑类型中，平台 API 全部收敛在 `services/`，便于单测替换。

**时间基准**　采集侧以样本数为唯一真相，向上折算毫秒；波形按桶聚合，音高按帧落点，目标线与游标换算成同一坐标后再绘制。缩放与滚动只改变视窗映射，不改动原始数据，因此回放、跟练与编辑三条链路的时间语义一致。

**音高检测**　分帧加窗后做 Fast-YIN 风格的基频估计，输出频率与置信度，再经跳变过滤与音量门限抑制噪声；计算与采集解耦，帧不齐时按实际样本数收尾，不补静音。

**存储与一致性**　一次录音由声音文件、音高 JSONL 与波形侧车三件套组成，先写临时区，校验长度与哈希后原子替换并提交元数据；失败只报告问题，不删除源数据。备份包在隔离目录解压复核后再入库，导入生成的实体重建唯一 ID，不覆盖既有内容。

**调度与生命周期**　跟练与回放使用绝对截止时间而非相对延时，避免累积漂移；切后台、页面隐藏、能力销毁、音频焦点竞争与输入设备切换时，统一安全停止录音、回放、跟练、试听与钢琴活动流，录音启停串行化以阻断重复点击竞态。

**资源与容量**　曲谱与钢琴音源以 rawfile 随包分发，不依赖网络；录音启动与过程中检查可用空间（启动保底 64 MiB、录音中保底 32 MiB、存档提交预留 16 MiB），空间不足统一映射为存储失败并保留工作录音。

**测试**　Hypium 严格单测覆盖检测、时间轴、存档提交、设置迁移、命名清洗等纯逻辑；另有文档规格、曲谱结构、音频夹具三类校验脚本，用固定输入回归阈值。

## 目录结构

```text
AppScope/                     应用级配置与资源
entry/
  src/main/ets/
    pages/Index.ets           主页面与导航
    components/               时间轴、音高图等绘制组件
    controllers/              会话与存档控制器
    store/                    应用状态与生命周期事件
    domain/                   pitch / timeline / score / session / settings / archive / backup / audio
    services/                 audio、archive、backup、database、export、files、piano、playback、score、settings、training
    entryability/             应用入口
  src/main/resources/         base / dark / rawfile（曲谱、音源、图标）
  src/test/                   Hypium 单元测试
  src/ohosTest/, src/mock/    设备侧测试与桩
docs/                         需求确认、开发计划、任务拆分、资源证据、进度记录
```

## 构建与运行

环境：DevEco Studio，HarmonyOS SDK `26.0.0`（`compatibleSdkVersion` / `targetSdkVersion` 均为 26.0.0），单模块 `entry`，依赖 `@ohos/hypium`、`@ohos/hamock`。

1. 用 DevEco Studio 打开本目录，等待依赖同步完成。
2. 配置自动签名（或导入签名材料）后连接真机。
3. 构建 HAP：DevEco Studio 的 Build 面板，或使用已安装的 hvigor 执行 `assembleHap`；产物位于 `entry/build/default/outputs/default/`。
4. 安装后首次启动阅读离线范围说明；首次测音前会再次说明麦克风用途，拒绝授权不影响存档浏览等其他本地功能。

工程未附带 `hvigorw` 包装脚本，命令行构建需使用本机已安装的 hvigor。

## 工程约定

- 时间单位只在边界换算，内部统一用整数样本与毫秒，禁止在绘制层直接做秒/毫秒混算。
- 写盘一律先临时后替换，任何校验失败都保留源文件并向上报错。
- 平台 API 不得进入 `domain/`；新增能力先定接口，再在 `services/` 实现。
- 页面不持有跨页可变数据，状态经 store 单向流动。

## 文档

- [需求确认](docs/10-requirements-confirmation-harmonyos.md)
- [开发计划](docs/11-development-plan-harmonyos.md)
- [任务拆分](docs/12-agent-work-breakdown.md)
- [资源证据](docs/13-piano-resource-evidence.md)
- [开发进度与验证结果](docs/14-development-progress.md)

## License

MIT，见 [LICENSE](LICENSE)。
