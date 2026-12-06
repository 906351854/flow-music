#include <SwiftUI/SwiftUI.h>

// SwiftUI 的命名空间会把 Metal 的数学函数遮住（sin / exp / dot 都报未声明），
// 两个命名空间都要引入。
using namespace SwiftUI;
using namespace metal;

// 首页背景的动态弥散流光。
//
// 全部程序化：没有纹理采样，没有 fbm 噪声，只有三团高斯光斑 + 两次正弦域扭曲。
// 这是一个铺满全屏、每帧（120Hz）都要跑一遍的片元着色器，所以运算量必须
// 压到最低 —— 4 次 exp、8 次 sin，够便宜；换成 fbm 会直接吃掉一整帧的预算。
//
// 颜色全部由 Swift 侧传入（从当前播放曲目的封面提取的主题色），
// 着色器自己不做任何色彩判断，保证「流光颜色 == 专辑盒颜色」同源。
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
        + 0.14 * float2(sin(q.y * 2.3 + time * 0.31), cos(q.x * 1.9 - time * 0.27))
        + 0.07 * float2(sin(q.y * 4.9 - time * 0.43), cos(q.x * 4.3 + time * 0.38));

    // 光斑半径：鼓点来时涨一圈，低频足时再大一点 —— 这是「律动」的主要来源。
    // 半径不能太大：0.36 时三团光斑互相盖满整屏，糊成一片均匀渐变，
    // 反而看不出「流光」；0.27 才留得出明暗起伏。
    float radius = 0.27 + beat * 0.07 + bass * 0.04;
    float r2 = radius * radius;

    float2 o1 = float2(aspect * (0.26 + 0.24 * sin(time * 0.21)),
                       0.24 + 0.15 * cos(time * 0.17));
    float2 o2 = float2(aspect * (0.76 + 0.20 * cos(time * 0.19 + 1.3)),
                       0.42 + 0.17 * sin(time * 0.23 + 0.6));
    float2 o3 = float2(aspect * (0.42 + 0.25 * sin(time * 0.15 + 2.1)),
                       0.78 + 0.12 * cos(time * 0.20 + 1.1));

    float2 d1 = w - o1;
    float2 d2 = w - o2;
    float2 d3 = w - o3;
    float a1 = exp(-dot(d1, d1) / r2);
    float a2 = exp(-dot(d2, d2) / (r2 * 0.80));
    float a3 = exp(-dot(d3, d3) / (r2 * 1.15));

    // 能量越大光斑越亮；静止时保留一个很低的底，不播放音乐时页面也不死板。
    float gain = 0.52 + level * 0.55;

    float3 col = base;
    col += c1 * (a1 * gain);
    col += c2 * (a2 * gain * 0.85);
    col += c3 * (a3 * gain * 0.75);
    // 鼓点：靠上的部分整体提一点亮度，像被拍了一下。
    col += c1 * (beat * 0.10 * (1.0 - p.y));

    // 底部压暗：标题、艺人名、计数都在下半屏，流光再亮也不能吃掉白字。
    col *= 1.0 - 0.62 * smoothstep(0.42, 1.0, p.y);

    return half4(half3(saturate(col)), 1.0h);
}
