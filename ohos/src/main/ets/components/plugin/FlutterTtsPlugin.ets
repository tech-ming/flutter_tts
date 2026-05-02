import {
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos';
import { textToSpeech } from '@kit.CoreSpeechKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'FlutterTtsPlugin';

/**
 * Flutter TTS 鸿蒙端插件实现
 *
 * 使用 HarmonyOS Core Speech Kit (@kit.CoreSpeechKit) 的 textToSpeech API
 * 实现文本转语音功能，对接 Dart 端 MethodChannel: "flutter_tts"。
 *
 * 三端 pause/resume 行为统一约定（与 Android / iOS 对齐）：
 * - 客户端通过 `pause()` 暂停，再次调用 `speak(原文)` 表示 resume（继续播放剩余部分）。
 * - iOS：原生 pauseSpeaking / continueSpeaking，帧级精度。
 * - Android：引擎 onRangeStart 字符级回调 + pauseText.substring(lastProgress)，字符级精度。
 * - HarmonyOS：本插件采用句子级分段播报实现，pause 记录"暂停在第几段"，resume 时
 *   从该段开始播。鸿蒙文档未提供进度回调，句子级是平台能力上限。
 */
export default class FlutterTtsPlugin implements FlutterPlugin, MethodCallHandler {
  private channel: MethodChannel | null = null;

  // TTS 引擎实例
  private ttsEngine: textToSpeech.TextToSpeechEngine | null = null;

  // ===== 播放参数 =====
  private language: string = 'zh-CN';
  // Flutter 端语速范围 [0.0, 1.0]，0.5 为正常语速。speak 时映射到鸿蒙 [0.5, 2.0]
  private speechRate: number = 0.5;
  // Flutter 端音量范围 [0.0, 1.0]，speak 时映射到鸿蒙 [0, 2]
  private volume: number = 1;
  // Flutter 端音调范围 [0.5, 2.0]，与鸿蒙范围一致，无需映射
  private pitch: number = 1;
  // 鸿蒙 TTS 发音人 id：13=聆小珊（推荐，0 是别名）；21=凌飞哲（需下载）；8=Laura（需下载）
  private person: number = 13;

  // ===== 状态标志 =====
  private isSpeaking: boolean = false;
  private isPaused: boolean = false;

  // ===== 等待播放完成的回调 =====
  private awaitSpeakCompletionFlag: boolean = false;
  private pendingSpeakResult: MethodResult | null = null;

  // ===== 句子级分段播报（实现 pause/resume 续读，对齐 Android 行为）=====
  // 鸿蒙 SpeakListener 没有字符级进度回调，无法做到 Android 的 onRangeStart 那种精度。
  // 解决方案：把整段文本切分成多个句子段，逐段调 ttsEngine.speak，每段 onComplete(type=1)
  // 触发后再播下一段。pause 记录当前段索引，resume（再次 speak 同原文）从该段继续。
  private speakSegments: string[] = [];        // 切分后的所有句子段
  private currentSegmentIndex: number = 0;      // 当前正在播的段索引
  private currentText: string = '';             // 原始整段文本，用于识别 "speak 同原文 = resume"

  constructor() {
  }

  getUniqueClassName(): string {
    return "FlutterTtsPlugin"
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.channel = new MethodChannel(binding.getBinaryMessenger(), "flutter_tts");
    this.channel.setMethodCallHandler(this);
    // 初始化 TTS 引擎
    this.initTtsEngine();
  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    if (this.channel != null) {
      this.channel.setMethodCallHandler(null);
    }
    this.shutdownTtsEngine();
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    switch (call.method) {
      case 'speak':
        this.handleSpeak(call, result);
        break;
      case 'stop':
        this.handleStop(result);
        break;
      case 'pause':
        this.handlePause(result);
        break;
      case 'synthesizeToFile':
        // HarmonyOS TTS 暂不支持合成到文件
        result.success(0);
        break;
      case 'setLanguage':
        this.handleSetLanguage(call, result);
        break;
      case 'setSpeechRate':
        this.handleSetSpeechRate(call, result);
        break;
      case 'setVolume':
        this.handleSetVolume(call, result);
        break;
      case 'setPitch':
        this.handleSetPitch(call, result);
        break;
      case 'setVoice':
        this.handleSetVoice(call, result);
        break;
      case 'clearVoice':
        this.person = 13;
        result.success(1);
        break;
      case 'getLanguages':
        this.handleGetLanguages(result);
        break;
      case 'getVoices':
        this.handleGetVoices(result);
        break;
      case 'isLanguageAvailable':
        this.handleIsLanguageAvailable(call, result);
        break;
      case 'getSpeechRateValidRange':
        this.handleGetSpeechRateValidRange(result);
        break;
      case 'awaitSpeakCompletion':
        this.awaitSpeakCompletionFlag = call.args as boolean;
        result.success(1);
        break;
      case 'awaitSynthCompletion':
        // 合成到文件不支持，直接返回
        result.success(1);
        break;
      case 'getMaxSpeechInputLength':
        // HarmonyOS TTS 单次 speak 最大支持 10000 字符
        result.success(10000);
        break;
      case 'setEngine':
        // HarmonyOS 不支持切换引擎，返回成功
        result.success(1);
        break;
      case 'getEngines':
        result.success(['CoreSpeechKit']);
        break;
      case 'getDefaultEngine':
        result.success('CoreSpeechKit');
        break;
      case 'getDefaultVoice':
        result.success({ 'name': `${this.person}`, 'locale': this.language });
        break;
      case 'isLanguageInstalled':
        this.handleIsLanguageAvailable(call, result);
        break;
      case 'areLanguagesInstalled':
        this.handleAreLanguagesInstalled(call, result);
        break;
      case 'setSharedInstance':
        result.success(1);
        break;
      case 'autoStopSharedSession':
        result.success(1);
        break;
      case 'setQueueMode':
        result.success(1);
        break;
      case 'setSilence':
        result.success(1);
        break;
      case 'setIosAudioCategory':
        result.success(1);
        break;
      case 'setAudioAttributesForNavigation':
        result.success(1);
        break;
      default:
        result.notImplemented();
        break;
    }
  }

  /**
   * 初始化 TTS 引擎
   *
   * 启用 isBackStage 后台播报：用户息屏后语音继续播放，避免日记/有声内容场景下断流。
   */
  private initTtsEngine(): void {
    let extraParam: Record<string, Object> = {
      'style': 'interaction-broadcast',
      'locate': 'CN',
      'name': 'EngineName',
      // 后台播报：息屏 / 切换到后台后引擎仍可继续播放
      'isBackStage': true
    };
    let initParamsInfo: textToSpeech.CreateEngineParams = {
      language: this.language,
      person: this.person,
      online: 1, // 1 = 离线模式（鸿蒙当前仅支持离线）
      extraParams: extraParam
    };

    textToSpeech.createEngine(initParamsInfo).then((engine: textToSpeech.TextToSpeechEngine) => {
      this.ttsEngine = engine;
      hilog.info(DOMAIN, TAG, 'TTS 引擎初始化成功');
    }).catch((err: BusinessError) => {
      hilog.error(DOMAIN, TAG, `TTS 引擎初始化失败, code: ${err.code}, message: ${err.message}`);
    });
  }

  /** 释放 TTS 引擎资源 */
  private shutdownTtsEngine(): void {
    this.resetSegmentState();
    if (this.ttsEngine) {
      this.ttsEngine.shutdown();
      this.ttsEngine = null;
    }
  }

  /**
   * 构建 SpeakListener
   *
   * 关键事件处理：
   * - onComplete(type=1): 当前段播报完成 → 推进段索引；若有下一段则继续 speak，
   *   否则向 Flutter 上报真·完成事件（speak.onComplete）。
   *   onComplete(type=0) 表示合成完成（非播报完成），忽略不上报。
   *   时序竞态保护：若 isSpeaking=false 或 isPaused=true，跳过推进，避免用户暂停/停止
   *   后还误启动下一段。
   * - onStop: 用户主动 pause/stop 的状态上报由 handlePause/handleStop 直接驱动，不依赖
   *   此回调（引擎 idle 时 stop 是 no-op，不触发 onStop，依赖回调会卡死 UI）。
   * - onStart: 续段（currentSegmentIndex > 0）不重复上报 speak.onStart，resume 场景由
   *   handleSpeak 主动驱动。
   */
  private createSpeakListener(): textToSpeech.SpeakListener {
    return {
      onStart: (requestId: string, response: textToSpeech.StartResponse) => {
        // 续段不重复上报 onStart：上层（Flutter BLoC）已经收到过第一段的 onStart；
        // resume 场景的 onStart 由 handleSpeak 直接驱动（不依赖此回调）。
        if (this.currentSegmentIndex > 0) {
          return;
        }
        this.isSpeaking = true;
        this.isPaused = false;
        this.channel?.invokeMethod('speak.onStart', true);
      },
      onComplete: (requestId: string, response: textToSpeech.CompleteResponse) => {
        // 鸿蒙文档：CompleteResponse.type 0=合成结束，1=播报结束。
        // 只有 type=1 是真·播放完成；type=0 是合成完成（音频可能还在播），忽略。
        if (response.type !== 1) {
          return;
        }
        // 时序竞态保护：onComplete 是异步事件，可能在 handlePause/handleStop 设置标志位
        // 之后才被主线程消费。如果用户已经请求暂停或停止，绝对不能继续推进段播下一段，
        // 否则会出现"暂停/停止跳到下一段"的 bug。handlePause/handleStop 已经同步把
        // isSpeaking 置为 false（stop 调用之前），这里据此判断。
        if (!this.isSpeaking || this.isPaused) {
          return;
        }

        // 推进段索引
        this.currentSegmentIndex++;
        if (this.currentSegmentIndex < this.speakSegments.length) {
          // 还有未播段，继续播下一段
          this.speakNextSegment();
        } else {
          // 全部段播完 → 真·上报完成
          this.isSpeaking = false;
          this.isPaused = false;
          this.resetSegmentState();
          this.channel?.invokeMethod('speak.onComplete', true);
          if (this.pendingSpeakResult) {
            this.pendingSpeakResult.success(1);
            this.pendingSpeakResult = null;
          }
        }
      },
      onStop: (requestId: string, response: textToSpeech.StopResponse) => {
        // 用户主动 pause/stop 的状态上报由 handlePause/handleStop 直接驱动，
        // 不依赖此回调 —— 因为引擎 idle 时 ttsEngine.stop() 可能是 no-op、不触发 onStop，
        // 那种场景下若依赖此回调上报状态，BLoC 会收不到 onPause/onCancel 卡死 UI。
      },
      onData: (requestId: string, audio: ArrayBuffer, response: textToSpeech.SynthesisResponse) => {
        // playType 默认为 1（合成+播放），onData 不会被回调；保留接口实现以兼容 SDK 类型。
      },
      onError: (requestId: string, errorCode: number, errorMessage: string) => {
        hilog.error(DOMAIN, TAG, `[onError] code=${errorCode}, msg=${errorMessage}`);
        this.isSpeaking = false;
        this.isPaused = false;
        this.resetSegmentState();
        this.channel?.invokeMethod('speak.onError', errorMessage);
        if (this.pendingSpeakResult) {
          this.pendingSpeakResult.success(0);
          this.pendingSpeakResult = null;
        }
      }
    };
  }

  /**
   * 处理 speak 方法调用
   *
   * 鸿蒙 Core Speech Kit speakParams.extraParams 真实范围（来自官方文档 hms-ai-texttospeech）：
   * - speed:  [0.5, 2.0]，默认 1.0
   * - volume: [0, 2]，默认 1.0
   * - pitch:  [0.5, 2.0]，默认 1.0
   *
   * Flutter 端语义：speechRate 0.5 = 正常语速；鸿蒙 speed 1.0 = 正常语速。
   * 必须做分段线性映射让两侧"中间点对齐"。
   *
   * Resume 模式（与 Android / iOS 对齐）：
   * 如果当前处于暂停状态且传入文本与暂停前一致，则视为 resume，从断点段开始继续播。
   */
  private handleSpeak(call: MethodCall, result: MethodResult): void {
    if (!this.ttsEngine) {
      hilog.error(DOMAIN, TAG, 'TTS 引擎未初始化');
      result.success(0);
      return;
    }

    // 获取文本内容（Android 端会传 Map，其他端传字符串）
    let text: string;
    if (typeof call.args === 'string') {
      text = call.args as string;
    } else {
      let args = call.args as Map<string, Object>;
      text = (args.get('text') ?? '') as string;
    }

    if (text.length === 0) {
      result.success(0);
      return;
    }

    // 设置 SpeakListener
    this.ttsEngine.setListener(this.createSpeakListener());

    // ===== Resume 检测 =====
    // 与 Android / iOS 行为一致：暂停后再次 speak 同样的原文 = continue（断点续读）
    const isResume = this.isPaused && this.currentText === text && this.speakSegments.length > 0;
    if (isResume) {
      // 关键：必须把状态恢复到"播放中"，否则 onComplete 时序保护会把后续 onComplete
      // 全部跳过，导致段不推进、音频结束后状态卡死。
      this.isPaused = false;
      this.isSpeaking = true;
      // 直接上报 speak.onStart：引擎触发的 onStart 回调因为 segmentIndex>0 会被跳过
      // （为了避免段间切换重复上报），所以 resume 必须主动驱动状态。
      this.channel?.invokeMethod('speak.onStart', true);
      // 等待完成的回调要更新到本次 speak
      if (this.awaitSpeakCompletionFlag) {
        this.pendingSpeakResult = result;
      }
      this.speakNextSegment();
      if (!this.awaitSpeakCompletionFlag) {
        result.success(1);
      }
      return;
    }

    // ===== 全新 speak：切分文本 + 重置段状态 =====
    this.resetSegmentState();
    this.isPaused = false;  // 清掉残留的暂停态（用户暂停后改文本再 speak 的场景）
    this.currentText = text;
    this.speakSegments = this.splitTextIntoSegments(text);
    this.currentSegmentIndex = 0;

    // 释放可能残留的 awaitSpeak result（前一次 speak 没正常完成就被新 speak 顶替了）
    if (this.pendingSpeakResult) {
      this.pendingSpeakResult.success(0);
      this.pendingSpeakResult = null;
    }
    if (this.awaitSpeakCompletionFlag) {
      this.pendingSpeakResult = result;
    }

    this.speakNextSegment();

    if (!this.awaitSpeakCompletionFlag) {
      result.success(1);
    }
  }

  /**
   * 播报当前 currentSegmentIndex 指向的段
   *
   * 每段独立调 ttsEngine.speak。注意鸿蒙 requestId 不能重复，每段都生成新 id。
   */
  private speakNextSegment(): void {
    if (!this.ttsEngine) {
      return;
    }
    if (this.currentSegmentIndex < 0 || this.currentSegmentIndex >= this.speakSegments.length) {
      return;
    }
    const segment = this.speakSegments[this.currentSegmentIndex];

    // ===== 参数映射（每段都重新算，避免 setSpeechRate 中途变化丢失）=====
    // 语速分段映射：Flutter [0, 0.5] → 鸿蒙 [0.5, 1.0]，Flutter [0.5, 1.0] → 鸿蒙 [1.0, 2.0]
    let mappedSpeed: number;
    if (this.speechRate <= 0.5) {
      mappedSpeed = 0.5 + this.speechRate;
    } else {
      mappedSpeed = 1.0 + (this.speechRate - 0.5) * 2;
    }
    mappedSpeed = Math.max(0.5, Math.min(2.0, mappedSpeed));
    const mappedVolume = Math.max(0, Math.min(2.0, this.volume * 2));
    const mappedPitch = Math.max(0.5, Math.min(2.0, this.pitch));

    const extraParam: Record<string, Object> = {
      'speed': mappedSpeed,
      'volume': mappedVolume,
      'pitch': mappedPitch
    };
    const speakParams: textToSpeech.SpeakParams = {
      requestId: this.generateRequestId(),
      extraParams: extraParam
    };

    this.ttsEngine.speak(segment, speakParams);
  }

  /**
   * 把整段文本切成句子段
   *
   * 切分策略：
   * 1. 优先按强标点（中英文句号/问号/感叹号/分号/换行）切，保证语义完整；
   * 2. 切完后合并相邻短段（< MIN_SEGMENT_CHARS），避免过碎导致段间停顿明显；
   * 3. 短文本（≤ MAX_SHORT_TEXT）整段不切，简化处理；
   * 4. 单个超长段（> MAX_SEGMENT_CHARS）按字符数硬切，避免单段过长影响 pause 精度。
   */
  private splitTextIntoSegments(text: string): string[] {
    const MAX_SHORT_TEXT = 80;        // ≤ 此字数整段不切
    const MIN_SEGMENT_CHARS = 30;     // 段最小长度（短于此尝试合并到下一段）
    const MAX_SEGMENT_CHARS = 200;    // 段最大长度（超过此硬切）

    if (text.length <= MAX_SHORT_TEXT) {
      return [text];
    }

    // 步骤 1：按强标点切（保留标点在段尾，朗读时仍有自然停顿）
    const rawSegments: string[] = [];
    let buffer = '';
    for (let i = 0; i < text.length; i++) {
      const ch = text[i];
      buffer += ch;
      if (this.isStrongPunctuation(ch)) {
        // 把后续连续的标点/空白也吸入当前段
        while (i + 1 < text.length && this.isPunctuationOrSpace(text[i + 1])) {
          i++;
          buffer += text[i];
        }
        const trimmed = buffer.trim();
        if (trimmed.length > 0) {
          rawSegments.push(trimmed);
        }
        buffer = '';
      }
    }
    const tail = buffer.trim();
    if (tail.length > 0) {
      rawSegments.push(tail);
    }

    // 步骤 2：合并相邻短段
    const merged: string[] = [];
    for (const seg of rawSegments) {
      if (merged.length > 0 && merged[merged.length - 1].length < MIN_SEGMENT_CHARS) {
        merged[merged.length - 1] = merged[merged.length - 1] + seg;
      } else {
        merged.push(seg);
      }
    }

    // 步骤 3：硬切超长段
    const final: string[] = [];
    for (const seg of merged) {
      if (seg.length <= MAX_SEGMENT_CHARS) {
        final.push(seg);
      } else {
        for (let i = 0; i < seg.length; i += MAX_SEGMENT_CHARS) {
          final.push(seg.substring(i, Math.min(i + MAX_SEGMENT_CHARS, seg.length)));
        }
      }
    }

    return final.length > 0 ? final : [text];
  }

  /** 是否是强切分标点（句号/问号/感叹号/分号/换行；中英文均覆盖） */
  private isStrongPunctuation(ch: string): boolean {
    return ch === '。' || ch === '！' || ch === '？' || ch === '；' || ch === '\n'
        || ch === '.'  || ch === '!'  || ch === '?'  || ch === ';';
  }

  /** 是否是标点或空白（用于把段尾的连续标点合到当前段） */
  private isPunctuationOrSpace(ch: string): boolean {
    return this.isStrongPunctuation(ch)
        || ch === '，' || ch === '、' || ch === ',' || ch === ' ' || ch === '\t' || ch === '\r';
  }

  /** 重置所有分段相关状态 */
  private resetSegmentState(): void {
    this.speakSegments = [];
    this.currentSegmentIndex = 0;
    this.currentText = '';
  }

  /** 处理 stop 方法调用 */
  private handleStop(result: MethodResult): void {
    this.isPaused = false;
    this.isSpeaking = false;
    if (this.ttsEngine) {
      this.ttsEngine.stop();
    }
    // 直接上报 speak.onCancel：不依赖 onStop 回调，因为引擎 idle 时 stop 可能是 no-op
    // 不触发 onStop，会导致 UI 状态卡死。
    this.resetSegmentState();
    this.channel?.invokeMethod('speak.onCancel', true);
    // 释放等待中的 awaitSpeak result（与 Android 行为对齐：success(0) 表示未播完就被中断）
    if (this.pendingSpeakResult) {
      this.pendingSpeakResult.success(0);
      this.pendingSpeakResult = null;
    }
    result.success(1);
  }

  /**
   * 处理 pause 方法调用
   *
   * 鸿蒙 TTS 没有原生 pause，通过 stop 模拟暂停：保留段索引和原文文本，
   * 等用户再次 speak 同原文 → 检测为 resume → 从该段续读。
   */
  private handlePause(result: MethodResult): void {
    this.isPaused = true;
    this.isSpeaking = false;
    if (this.ttsEngine) {
      this.ttsEngine.stop();
    }
    // 直接上报 speak.onPause：不依赖 onStop 回调，原因同 handleStop。
    // 段索引和原文保留不动，等下次 speak 同原文时走 resume 路径续读。
    this.channel?.invokeMethod('speak.onPause', true);
    if (this.pendingSpeakResult) {
      this.pendingSpeakResult.success(0);
      this.pendingSpeakResult = null;
    }
    result.success(1);
  }

  /** 处理 setLanguage 方法调用 */
  private handleSetLanguage(call: MethodCall, result: MethodResult): void {
    const language = call.args as string;
    this.language = language;
    // 切换语言需要重新创建引擎
    this.recreateEngine();
    result.success(1);
  }

  /**
   * 处理 setSpeechRate 方法调用
   *
   * Flutter 端范围 0.0-1.0，存储原始值，在 speak 时映射到 HarmonyOS 范围。
   */
  private handleSetSpeechRate(call: MethodCall, result: MethodResult): void {
    this.speechRate = call.args as number;
    result.success(1);
  }

  /**
   * 处理 setVolume 方法调用
   *
   * Flutter 端范围 0.0-1.0，存储原始值，在 speak 时映射到 HarmonyOS 范围。
   */
  private handleSetVolume(call: MethodCall, result: MethodResult): void {
    this.volume = call.args as number;
    result.success(1);
  }

  /**
   * 处理 setPitch 方法调用
   *
   * Flutter 端范围 0.5-2.0，默认 1.0。
   * HarmonyOS TTS extraParams 中可通过 pitch 参数设置。
   */
  private handleSetPitch(call: MethodCall, result: MethodResult): void {
    this.pitch = call.args as number;
    result.success(1);
  }

  /**
   * 处理 setVoice 方法调用
   *
   * 接收 Map 参数（包含 name 和 locale），鸿蒙通过 person 数字 id 选择发音人：
   * - 中文：13=聆小珊女声（推荐）、0（聆小珊别名）、21=凌飞哲男声（需下载）
   * - 英文：8=Laura 女声（需下载）
   */
  private handleSetVoice(call: MethodCall, result: MethodResult): void {
    const voiceMap = call.args as Map<string, string>;
    const name = voiceMap.get('name') ?? '13';
    const locale = voiceMap.get('locale') ?? this.language;

    if (name === 'default') {
      this.person = 13;
    } else {
      const personId = parseInt(name);
      this.person = isNaN(personId) ? 13 : personId;
    }

    this.language = locale;
    this.recreateEngine();
    result.success(1);
  }

  /**
   * 获取可用语言列表
   *
   * 鸿蒙 Core Speech Kit 当前官方公开支持的语言：中文、英文。
   */
  private handleGetLanguages(result: MethodResult): void {
    let languages: string[] = ['zh-CN', 'en-US'];
    result.success(languages);
  }

  /**
   * 获取可用声音列表
   *
   * 返回鸿蒙 TTS 已知的发音人。需要下载的音色（21、8）也列出，
   * 调用方设置后若引擎拒绝（未下载）会通过 onError 1002300003 反馈。
   */
  private handleGetVoices(result: MethodResult): void {
    let voices: Record<string, string>[] = [
      { 'name': '13', 'locale': 'zh-CN' }, // 聆小珊女声（默认）
      { 'name': '21', 'locale': 'zh-CN' }, // 凌飞哲男声（需下载）
      { 'name': '8',  'locale': 'en-US' }, // Laura 女声（需下载）
    ];
    result.success(voices);
  }

  /** 检查语言是否可用 */
  private handleIsLanguageAvailable(call: MethodCall, result: MethodResult): void {
    let language = call.args as string;
    let isAvailable = language.startsWith('zh') || language.startsWith('en');
    result.success(isAvailable ? 1 : 0);
  }

  /** 批量检查语言是否已安装 */
  private handleAreLanguagesInstalled(call: MethodCall, result: MethodResult): void {
    let languages = call.args as string[];
    let resultMap: Record<string, boolean> = {};
    for (let lang of languages) {
      resultMap[lang] = lang.startsWith('zh') || lang.startsWith('en');
    }
    result.success(resultMap);
  }

  /**
   * 获取语速有效范围
   *
   * 返回 Flutter 侧统一使用的 [0.0, 1.0] 范围，0.5 为正常语速。
   */
  private handleGetSpeechRateValidRange(result: MethodResult): void {
    let range: Record<string, string> = {
      'min': '0',
      'normal': '0.5',
      'max': '1.0',
      'platform': 'ohos'
    };
    result.success(range);
  }

  /**
   * 重新创建 TTS 引擎
   *
   * 当语言或发音人变更时，需要销毁旧引擎并创建新引擎。
   */
  private recreateEngine(): void {
    this.shutdownTtsEngine();
    this.initTtsEngine();
  }

  /** 生成唯一请求 ID */
  private generateRequestId(): string {
    return `tts_${Date.now()}_${Math.floor(Math.random() * 10000)}`;
  }
}
