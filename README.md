# Flutter TTS（文本转语音）

## 简介

为 Flutter 应用提供跨平台的文本转语音能力，支持语音播放、语速/音量/音调调节、语言和发音人切换、暂停/续读等功能。

基于 [flutter_tts](https://github.com/dlutton/flutter_tts) 的 HarmonyOS 适配分支。

## 平台支持

| Android | iOS | Web | Windows | macOS | HarmonyOS |
|:-------:|:---:|:---:|:-------:|:-----:|:---------:|
| ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |

## 安装

```yaml
dependencies:
  flutter_tts:
    path: packages/flutter_tts
```

```bash
flutter pub get
```

## 功能列表

- [x] Android, iOS, Web, Windows, macOS & HarmonyOS
  - [x] speak（播放语音）
  - [x] stop（停止播放）
  - [x] get languages（获取可用语言）
  - [x] set language（设置语言）
  - [x] set speech rate（设置语速）
  - [x] set speech volume（设置音量）
  - [x] set speech pitch（设置音调）
  - [x] get voices（获取发音人列表）
  - [x] set voice（设置发音人）
- [x] Android, iOS, Web, macOS & HarmonyOS
  - [x] is language available（检查语言是否可用）
- [x] Android, iOS, Web, Windows & HarmonyOS
  - [x] pause（暂停播放）+ resume（再次 speak 同原文 = 续读）
- [x] Android & HarmonyOS
  - [x] get max speech input length（获取最大输入长度）
- [x] Android, iOS, Web
  - [x] speech marks（语音进度标记，需 iOS 7+、Android 26+）
- [x] Android, iOS
  - [x] synthesize to file（合成到文件，需 iOS 13+）
- [x] Android
  - [x] set silence（设置静音时长）
  - [x] is language installed（检查语言是否已安装）
  - [x] are languages installed（批量检查语言安装状态）
  - [x] get engines / set engine / get default engine（引擎管理）
  - [x] get default voice（获取默认发音人）
  - [x] set queue mode（设置队列模式）
- [x] iOS
  - [x] set shared instance（设置共享实例）
  - [x] set audio session category（设置音频会话类别）

## 三端 pause / resume 行为约定

为了让客户端代码无需区分平台，三端统一约定：

- **暂停**：调 `flutterTts.pause()`
- **续读**：再次调 `flutterTts.speak(原文本)` —— 插件内部检测到正处于暂停状态且文本一致，自动从断点继续

实现机制和精度因平台能力不同：

| 平台 | 实现机制 | 精度 |
|---|---|---|
| iOS | 原生 `AVSpeechSynthesizer.pauseSpeaking` + `continueSpeaking` | 帧级 |
| Android | 引擎 `onRangeStart` 字符级进度回调 + `pauseText.substring(lastProgress)` | 字符级 |
| HarmonyOS | 句子级分段播报 + 段索引续读（鸿蒙未提供进度回调，句子级是平台能力上限） | 句子级（1-3 秒） |

> **Android 注意**：续读精度依赖 TTS 引擎是否实现 `onRangeStart`。Google TTS 标准实现，但部分 OEM 引擎（如 MIUI 自带 TTS）不实现，此时 `lastProgress` 始终为 0，续读会从头开始。建议测试时切到 Google TTS 引擎。

## HarmonyOS 适配说明

通过 `@kit.CoreSpeechKit` 的 `textToSpeech` 模块实现，支持中英文离线语音合成。

### 支持的功能

- 文本转语音播放（speak / stop / pause / resume）
- 句子级 pause / resume 断点续读（与 Android、iOS 行为对齐）
- 后台播报（息屏 / 切后台后语音继续，通过 `isBackStage: true` 启用）
- 语言设置（setLanguage） — 支持 zh-CN、en-US
- 语速 / 音量 / 音调（setSpeechRate / setVolume / setPitch）
- 发音人设置（setVoice / clearVoice）
- 语言查询（getLanguages / isLanguageAvailable / isLanguageInstalled / areLanguagesInstalled）
- 声音查询（getVoices / getDefaultVoice）
- 等待播放完成（awaitSpeakCompletion）
- 最大输入长度查询（getMaxSpeechInputLength，上限 10000 字符）
- 播放状态回调（onStart / onComplete / onPause / onCancel / onError）

### 参数映射规则

鸿蒙 `SpeakParams.extraParams` 真实范围（来源：[官方文档 hms-ai-texttospeech](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/hms-ai-texttospeech)）：

| 参数 | Flutter 范围 | 鸿蒙范围 | 映射规则 |
|---|---|---|---|
| `speechRate` | `[0.0, 1.0]`（0.5 = 正常） | `[0.5, 2.0]`（1.0 = 正常） | 分段线性映射，让两侧"中间值"对齐 |
| `volume` | `[0.0, 1.0]` | `[0, 2]` | `volume * 2` |
| `pitch` | `[0.5, 2.0]` | `[0.5, 2.0]` | 直接传值 |

语速分段映射详情：

- Flutter `[0.0, 0.5]` → 鸿蒙 `[0.5, 1.0]`（慢 → 正常）
- Flutter `[0.5, 1.0]` → 鸿蒙 `[1.0, 2.0]`（正常 → 快）

### 发音人列表

鸿蒙 Core Speech Kit 已知发音人（`person` id 来自官方文档）：

| name (person id) | locale | 角色 | 状态 |
|---|---|---|---|
| `13` / `0` | `zh-CN` | 聆小珊女声 | 内置（推荐使用 13） |
| `21` | `zh-CN` | 凌飞哲男声 | 需下载 |
| `8` | `en-US` | Laura 女声 | 需下载 |

需下载的音色，调用 `setVoice` 后若引擎拒绝会通过 `onError`（错误码 `1002300003`）反馈。

### onComplete 触发时机

鸿蒙 `CompleteResponse.type` 区分两种完成事件：

- `type = 0`：合成结束（音频可能还在 AudioRenderer 缓冲区里继续播放）
- `type = 1`：播报结束（真·播放完成）

插件只在收到 `type = 1` 时向 Flutter 端上报 `speak.onComplete`，避免 UI 在音频实际播完前就关闭。

### 与 Android / iOS 的差异

| 功能 | Android | iOS | HarmonyOS | 说明 |
|------|:-------:|:---:|:---------:|------|
| speak / stop | ✅ | ✅ | ✅ | |
| pause / resume | ✅ 字符级 | ✅ 帧级 | ✅ 句子级 | 三端 API 调用方式一致，精度因平台能力不同 |
| 后台播报 | ✅ | ✅ | ✅ | 鸿蒙通过 `isBackStage: true` 启用 |
| setLanguage | ✅ | ✅ | ✅ | 切换语言会重建 TTS 引擎 |
| setSpeechRate | ✅ | ✅ | ✅ | 鸿蒙范围 [0.5, 2.0]，分段映射对齐 Flutter |
| setVolume | ✅ | ✅ | ✅ | 鸿蒙范围 [0, 2] |
| setPitch | ✅ | ✅ | ✅ | 鸿蒙范围 [0.5, 2.0] |
| getLanguages | ✅ | ✅ | ✅ | 鸿蒙官方支持 zh-CN / en-US |
| getVoices / setVoice | ✅ | ✅ | ✅ | 鸿蒙通过 person id 选择 |
| synthesizeToFile | ✅ | ✅ | ❌ | 鸿蒙 TTS 不支持合成到文件 |
| speech marks | ✅ | ✅ | ❌ | 鸿蒙 SpeakListener 未提供进度回调 |
| setEngine / getEngines | ✅ | ❌ | ⚠️ | 鸿蒙返回固定值 `CoreSpeechKit`，不可切换 |
| setSilence | ✅ | ❌ | ⚠️ | 鸿蒙端调用不报错但无实际效果 |
| setQueueMode | ✅ | ❌ | ⚠️ | 鸿蒙端调用不报错但无实际效果 |
| setSharedInstance | ❌ | ✅ | ⚠️ | 鸿蒙端调用不报错但无实际效果 |
| setIosAudioCategory | ❌ | ✅ | ⚠️ | 鸿蒙端调用不报错但无实际效果 |

## 使用示例

### 基础用法

```dart
final flutterTts = FlutterTts();

// 设置语言
await flutterTts.setLanguage("zh-CN");

// 设置语速（0.0 - 1.0，0.5 为正常语速）
await flutterTts.setSpeechRate(0.5);

// 设置音量（0.0 - 1.0）
await flutterTts.setVolume(1.0);

// 设置音调（0.5 - 2.0）
await flutterTts.setPitch(1.0);

// 播放
await flutterTts.speak("你好，世界。这是一段测试文本。");

// 暂停
await flutterTts.pause();

// 续读（再次 speak 同样的原文 → 三端统一识别为 continue）
await flutterTts.speak("你好，世界。这是一段测试文本。");

// 停止（清空所有断点状态）
await flutterTts.stop();
```

### 监听播放状态

```dart
flutterTts.setStartHandler(() {
  // 开始播放（首次播放或 resume 时触发）
});

flutterTts.setCompletionHandler(() {
  // 全部文本播放完成
});

flutterTts.setPauseHandler(() {
  // 暂停成功
});

flutterTts.setCancelHandler(() {
  // 停止 / 取消
});

flutterTts.setErrorHandler((msg) {
  // 播放出错
});
```

### HarmonyOS 切换发音人

```dart
// 切换到凌飞哲男声（需先在系统下载）
await flutterTts.setVoice({"name": "21", "locale": "zh-CN"});

// 重置回默认聆小珊
await flutterTts.clearVoice();
```

## 许可证

[Apache License, version 2.0](https://www.apache.org/licenses/LICENSE-2.0)
