# 原 APK 钢琴音源证据与提取记录

日期：2026-12-22

用途限制：仅用于当前 HarmonyOS 项目的本地开发、学习和真机验证，不作为公开分发或商业授权依据。

## 1. 目标 APK

- 文件：外层工作区 `2.2.0.apk`
- 包名：`hc.kaleido.pitchanalyzer`
- 版本：`2.2.0`（versionCode 10）
- SHA-256：`f06590c6b61dcf44231cf62c9c0f91f52659f1afe6d5172f584626ef3d7b1667`
- REA：`rea@6.8.0`
- JADX Provider：`0.7.1`

## 2. 静态实证

1. `inspect_android_package` 证据 `ev_08fcf3b156bd8df6ab17194361e52fc1063f2fc0d581962561fd006370550a62` 确认包身份和版本。该证据仅表示 APK 静态声明，不表示运行时行为。
2. `inspect_android_method` 证据 `ev_70c6d7009a9c80f58e277983ebbeb7d03764a07af863b6a88dce38863eb4b58b` 对 `hc.kaleido.pitchanalyzer.MainActivity.onCreate(Bundle)` 得到 Java 表示：
   - 构建 `SoundPool`，`maxStreams = 10`；
   - 将 `R.raw.p01`～`R.raw.p88` 逐个加载；
   - 键位从 `A0`、`#A0`、`B0` 起，按连续半音映射到 `C8`。
3. Android SDK `aapt2 dump resources` 确认 `raw/p01`～`raw/p88` 分别指向 APK 内 88 个 OGG 成员；另有 `raw/ps_click_music`，不属于钢琴键音源。
4. 提取后检查 88 个文件均以 `OggS` 魔数开头，没有缺失键。

## 3. HarmonyOS 资源结果

- 目录：`entry/src/main/resources/rawfile/piano/`
- 文件：`p01.ogg`～`p88.ogg`
- 键位：A0～C8，共 88 键
- 资源总大小：约 1.14 MB（包含映射清单）
- 映射及逐文件摘要：`entry/src/main/resources/rawfile/piano/piano-map.json`
- 可重复提取脚本：`tools/extract_piano_resources.ps1`

映射清单记录：MIDI 编号、标准科学音名、原应用键名、Android raw 资源名、APK 实际成员路径、HarmonyOS rawfile 路径、字节数和 SHA-256。

## 4. 实现决策与待真机验证

- 实现决策：HarmonyOS 钢琴以 A0～C8 的 88 个 OGG 资源作为离线音源，初始复音并发上限采用原包观察到的 10 路。
- 实现决策：代码内部统一使用 `A#0` 形式的标准科学音名；映射清单同时保留原包的 `#A0` 形式，避免证据丢失。
- 待验证：HarmonyOS 目标设备能否直接解码全部 OGG、首次加载延迟、10 路复音稳定性、松键/停止释放和音频焦点行为。静态 APK 分析不能替代这些运行时结论。
