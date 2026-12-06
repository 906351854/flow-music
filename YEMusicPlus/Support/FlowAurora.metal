#include <SwiftUI/SwiftUI.h>

// SwiftUI 的命名空间会把 Metal 的数学函数遮住（sin / exp / dot 都报未声明），
// 两个命名空间都要引入。
using namespace SwiftUI;
using namespace metal;

// 首页背景的动态弥散流光。
//
// 全部程序化：没有纹理采样，没有 fbm 噪声，只有三团高斯光斑 + 两次正弦域扭曲
// + 一条沿对角线行进的宽光带。
// 这是一个铺满全屏、每帧（120Hz）都要跑一遍的片元着色器，所以运算量必须
// 压到最低 —— 5 次 exp、12 次 sin，够便宜；换成 fbm 会直接吃掉一整帧的预算。
//
// 颜色全部由 Swift 侧传入（从当前播放曲目的封面提取的主题色），
// 着色器自己不做任何色彩判断，保证「流光颜色 == 专辑盒颜色」同源。
//
// ## 为什么要「流动」而不是「漂移」
// 第一版的光斑位置是 `sin(time * 0.21)` 这种量级 —— 周期约 30 秒，
// 实测相隔 1 秒的两张截图只有 6~8 级色差，肉眼等于静止。
// 现在把角速度整体提到原来的 3 倍左右，并加一条持续行进的宽光带：
// 光带有明确的方向感，才读得出「流光」而不是「三团会呼吸的雾」。
[[ stitchable ]] half4 flowAurora(float2 position, half4 color,
                                  float2 size, float time,
                                  float level, float bass, float beat,
                                  float3 base, float3 c1, float3 c2, float3 c3)
{
    float2 p = position / size;
    float aspect = size.x / max(size.y, 1.0);
    // 统一到「高度 = 1」的坐标系，横向按宽高比展开，光斑才是正圆而不是椭圆。
    float2 q = float2(p.x * aspect, p.y);

    // 域扭曲：把坐标本身缓缓拧一下，光斑边界就不像三个规整的圆，
    // 而是像流体一样互相牵引。幅度要小，幅度大了会看到明显的波纹。
    float2 w = q
        + 0.16 * float2(sin(q.y * 2.3 + time * 0.66), cos(q.x * 1.9 - time * 0.58))
        + 0.08 * float2(sin(q.y * 4.9 - time * 0.98), cos(q.x * 4.3 + time * 0.85));

    // 光斑半径：鼓点来时涨一圈，低频足时再大一点 —— 这是「律动」的主要来源。
    // 半径不能太大：0.36 时三团光斑互相盖满整屏，糊成一片均匀渐变，
    // 反而看不出「流光」；0.27 才留得出明暗起伏。
    float radius = 0.27 + beat * 0.07 + bass * 0.04;
    float r2 = radius * radius;

    // 光斑轨道：每团沿各自的椭圆轨迹绕行，而不是原地左右摆。
    // 角速度取 0.36~0.50 rad/s（周期 13~17 秒）：一秒钟能看出位移，
    // 但不会快到像在闪 —— 实测再快一倍（0.62）时整团光斑一秒就移走，抢了封面的戏。
    float2 o1 = float2(aspect * (0.26 + 0.24 * sin(time * 0.48)),
                       0.24 + 0.16 * cos(time * 0.39));
    float2 o2 = float2(aspect * (0.76 + 0.20 * cos(time * 0.44 + 1.3)),
                       0.42 + 0.18 * sin(time * 0.50 + 0.6));
    float2 o3 = float2(aspect * (0.42 + 0.25 * sin(time * 0.36 + 2.1)),
                       0.78 + 0.13 * cos(time * 0.45 + 1.1));

    float2 d1 = w - o1;
    float2 d2 = w - o2;
    float2 d3 = w - o3;
    float a1 = exp(-dot(d1, d1) / r2);
    float a2 = exp(-dot(d2, d2) / (r2 * 0.80));
    float a3 = exp(-dot(d3, d3) / (r2 * 1.15));

    // 流动光带：一条沿「左上 → 右下」方向持续行进的宽光带。
    // 位置由时间线性推进（不是 sin 往复），所以它永远朝一个方向流，
    // 不会像摆锤一样来回 —— 这是「流动」与「呼吸」观感上的关键区别。
    // 周期约 9 秒走完一屏，band 宽度 0.34 屏幕高。
    float2 dir = float2(0.62, 0.78);
    float travel = dot(q, dir);
    float phase = travel - time * 0.21;
    float band = fract(phase);
    // 三角波 → 平滑成一个钟形，中间亮两端淡，且首尾相接不跳变。
    float tri = abs(band * 2.0 - 1.0);
    float bell = smoothstep(0.0, 1.0, 1.0 - tri);
    float a4 = bell * bell * 0.34;

    // 能量越大光斑越亮；静止时保留一个很低的底，不播放音乐时页面也不死板。
    float gain = 0.52 + level * 0.55;

    float3 col = base;
    col += c1 * (a1 * gain);
    col += c2 * (a2 * gain * 0.85);
    col += c3 * (a3 * gain * 0.75);
    // 光带取主色与次色的中间调，比光斑淡一档，只做「底下的涌动」。
    col += mix(c1, c3, 0.5) * (a4 * (0.55 + level * 0.35));
    // 鼓点：靠上的部分整体提一点亮度，像被拍了一下。
    col += c1 * (beat * 0.10 * (1.0 - p.y));

    // 底部压暗：标题、艺人名、计数都在下半屏，流光再亮也不能吃掉白字。
    col *= 1.0 - 0.62 * smoothstep(0.42, 1.0, p.y);

    return half4(half3(saturate(col)), 1.0h);
}
