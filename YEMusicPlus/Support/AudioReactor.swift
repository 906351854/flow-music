import AVFoundation
import Accelerate
import os

/// 文件作用域的 Logger：tap 的回调是 C 函数指针，不能捕获 `Self`，
/// 所以不能在闭包里写 `Self.log`。
private let auroraLog = Logger(subsystem: "com.zed.yemusicplus", category: "aurora")

/// 实时音频分析 —— 给流光背景提供「能量」与「节拍」两个量。
///
/// 挂在 `AVPlayerItem` 的 audio tap 上（`MTAudioProcessingTap`），不接管音频输出：
/// tap 拿到 PCM 之后原样放行，声音一个采样都不会改。分析只在回调里做
/// RMS 之类的纯算术，开销远低于一帧的预算。
///
/// **为什么不用 `@Published`**：音频回调在实时线程上，一帧可能来好几次；
/// 从那里发 `@Published` 会让主线程每帧被唤醒好几次重绘。
/// 这里只在锁里存原始数值，由界面按显示刷新率（60/120Hz）主动来读，
/// 平滑和衰减都在读取时做 —— 读得越快越顺，读不到也不卡。
///
/// 数值口径：
/// - `level`：整体 RMS，归一化到 0~1，慢起慢落，给流光的「呼吸幅度」用。
/// - `bass`：140Hz 以下的一阶低通后的 RMS，给低频的「厚度感」用。
/// - `beat`：检测到低频突增时置 1，之后按指数衰减；给流光的「鼓点脉冲」用。
final class AudioReactor: @unchecked Sendable {

    static let shared = AudioReactor()

    struct Snapshot {
        /// 整体能量 0~1。
        var level: Float = 0
        /// 低频能量 0~1。
        var bass: Float = 0
        /// 节拍脉冲 0~1（触发后衰减）。
        var beat: Float = 0
    }

    // MARK: 状态

    private var lock = os_unfair_lock_s()
    /// 音频线程写、界面线程读的原始量。
    private var rawLevel: Float = 0
    private var rawBass: Float = 0
    private var bassAverage: Float = 0
    private var beatStrength: Float = 0
    private var lastBeatTime: CFTimeInterval = 0
    private var lastPacketTime: CFTimeInterval = 0
    /// 读取侧维护的平滑值（只在 `snapshot()` 里改，同样在锁内）。
    private var smoothLevel: Float = 0
    private var smoothBass: Float = 0
    private var lastReadTime: CFTimeInterval = 0

    /// 低通滤波器状态（只在音频线程用，不需要锁）。
    private var lowpassState: Float = 0
    private var lowpassCoefficient: Float = 0
    /// 源格式不是 32 位浮点时不做分析（算出来的数没有意义）。
    private var isFloat32 = false

    private var tap: MTAudioProcessingTap?

    private init() {}

    // MARK: 挂载

    /// 给新的播放项挂上分析 tap。旧 tap 随旧 item 一起释放。
    ///
    /// 必须绑定 asset 里的**音频轨**：`AVMutableAudioMixInputParameters()` 不带 track
    /// 造出来的参数，AVPlayer 会直接忽略，tap 永远收不到包（实测踩过：
    /// `prepare` 回调一次都不来）。
    /// 所以这里要先 `loadTracks` —— 那是异步的，函数因此是 async。
    /// 在 item 成为 currentItem 之前调用，避免播放中途换 audioMix 造成爆音。
    @MainActor
    func attach(to item: AVPlayerItem) async {
        guard let track = try? await item.asset.loadTracks(withMediaType: .audio).first else {
            auroraLog.error("没有音频轨，音频分析不挂载")
            return
        }

        let info = Unmanaged.passUnretained(self).toOpaque()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: info,
            init: { _, clientInfo, storage in
                storage.pointee = clientInfo
            },
            finalize: { _ in },
            prepare: { tap, _, format in
                let me = Unmanaged<AudioReactor>
                    .fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue()
                let desc = format.pointee
                me.isFloat32 = (desc.mFormatFlags & kAudioFormatFlagIsFloat) != 0
                    && desc.mBitsPerChannel == 32
                // 一阶低通，截止 140Hz：a = 1 - e^(-2π·fc/fs)
                let ratio = Double(desc.mSampleRate) > 0 ? 140.0 / Double(desc.mSampleRate) : 0
                me.lowpassCoefficient = ratio > 0 ? Float(1 - exp(-2 * .pi * ratio)) : 0
                me.lowpassState = 0
                auroraLog.info("tap prepare: \(desc.mSampleRate, privacy: .public)Hz \(desc.mChannelsPerFrame, privacy: .public)ch float32=\(me.isFloat32, privacy: .public)")
            },
            unprepare: { _ in },
            process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
                // 先把源音频取出来（这一步同时把 buffer 填好，供后续输出）。
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut
                )
                guard status == noErr else { return }
                let me = Unmanaged<AudioReactor>
                    .fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue()
                me.consume(bufferListInOut, numberFrames: numberFrames)
            }
        )

        var created: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &created
        ) == noErr, let created else {
            auroraLog.error("MTAudioProcessingTapCreate 失败")
            return
        }

        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = created
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        item.audioMix = mix
        tap = created
    }

    /// 暂停 / 停止时不必调用：没有音频包进来，`snapshot()` 自己会衰减到 0。
    /// 这里只在换 item 时把旧 tap 摘掉，避免两条链路同时写状态。
    @MainActor
    func detach() {
        tap = nil
        os_unfair_lock_lock(&lock)
        rawLevel = 0
        rawBass = 0
        bassAverage = 0
        beatStrength = 0
        lastPacketTime = 0
        os_unfair_lock_unlock(&lock)
    }

    // MARK: 音频线程

    private func consume(_ list: UnsafeMutablePointer<AudioBufferList>, numberFrames: Int) {
        guard isFloat32 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard let first = buffers.first, let data = first.mData else { return }

        // 用回调给的帧数，不要用 `mDataByteSize` 反推：缓冲区是按最大帧数分配的，
        // 尾部可能留着上一包的数据，用字节数会把上一包算进这一包的 RMS。
        let capacity = Int(first.mDataByteSize) / MemoryLayout<Float>.size
        let count = min(capacity, numberFrames * max(Int(first.mNumberChannels), 1))
        guard count > 0 else { return }
        let samples = UnsafeBufferPointer(
            start: data.assumingMemoryBound(to: Float.self), count: count
        )

        // 整体 RMS。
        var rms: Float = 0
        vDSP_rmsqv(samples.baseAddress!, 1, &rms, vDSP_Length(count))

        // 低频 RMS：一阶低通后再算。只看第一声道的连续采样，
        // 声道数不为 1 时缓冲区里是交错的，但取前段连续采样对低频能量足够。
        var low: Float = 0
        let coefficient = lowpassCoefficient
        if coefficient > 0 {
            var state = lowpassState
            for i in 0..<count {
                state += coefficient * (samples[i] - state)
                low += state * state
            }
            lowpassState = state
            low = (low / Float(count)).squareRoot()
        }

        let now = CACurrentMediaTime()
        // 归一化系数按实测标定：正常响度的流行乐整段 RMS 落在 0.10~0.35，
        // 低频落在 0.035~0.16。除数取在上限之上，留出余量，
        // 否则响的段落会整段顶在 1.0 —— 一饱和，节拍检测就再也找不到相对峰值。
        let level = min(max(rms / 0.45, 0), 1)
        let bass = min(max(low / 0.26, 0), 1)

        os_unfair_lock_lock(&lock)
        rawLevel = level
        rawBass = bass
        lastPacketTime = now

        // 节拍：低频明显高于近期均值，且距离上次触发过了冷却时间。
        // 冷却 0.16s ≈ 375 BPM 上限，避免鼓的余震被算成第二个鼓点。
        let average = max(bassAverage, 0.02)
        if bass > average * 1.45, bass > 0.08, now - lastBeatTime > 0.16 {
            beatStrength = min(1, 0.45 + (bass / average - 1.45) * 0.6)
            lastBeatTime = now
        }
        bassAverage = bassAverage * 0.94 + bass * 0.06
        os_unfair_lock_unlock(&lock)
    }

    // MARK: 界面线程

    /// 按显示刷新率调用。平滑与衰减都在这里做，所以拿到的永远是「这一帧该用的值」。
    func snapshot() -> Snapshot {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(&lock)
        // 超过 0.25s 没有新的音频包 = 暂停/卡顿/播完：目标值归零，让流光慢慢静下来。
        let live = lastPacketTime > 0 && now - lastPacketTime < 0.25
        let targetLevel = live ? rawLevel : 0
        let targetBass = live ? rawBass : 0
        let beatAge = now - lastBeatTime
        let beat = live ? beatStrength * Float(exp(-max(beatAge, 0) / 0.22)) : 0

        let dt = Float(min(max(now - lastReadTime, 0), 0.1))
        lastReadTime = now
        // 起得快（0.35 的时间常数内追上）落得慢：鼓点要脆，静下来要柔。
        let rise = 1 - exp(-dt / 0.05)
        let fall = 1 - exp(-dt / 0.32)
        smoothLevel += (targetLevel - smoothLevel) * (targetLevel > smoothLevel ? rise : fall)
        smoothBass += (targetBass - smoothBass) * (targetBass > smoothBass ? rise : fall)

        let result = Snapshot(level: smoothLevel, bass: smoothBass, beat: min(max(beat, 0), 1))
        os_unfair_lock_unlock(&lock)
        return result
    }
}
