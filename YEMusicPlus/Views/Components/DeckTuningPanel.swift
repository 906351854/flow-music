import SwiftUI

/// 封面流调参面板。
///
/// 贴在首页底部，拖动滑块时后面的 3D 牌堆实时跟着变 —— 不用退出界面，
/// 也不用改代码重装。每行把当前值用等宽字体标出来，所以**截图就是数据**：
/// 面板和牌堆同框拍下来，看数值就知道该往哪调。
struct DeckTuningPanel: View {

    @ObservedObject var tuning: DeckTuning
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            header
            hairline
            ScrollView {
                VStack(spacing: 11) {
                    ForEach(DeckTuning.specs, id: \.key) { spec in
                        row(spec)
                    }
                }
                .padding(.horizontal, 15)
                .padding(.vertical, 13)
            }
            // 面板最多占屏幕一半：上面必须留出牌堆，不然边调边看就成了空话。
            .frame(maxHeight: 372)
            .scrollBounceBehavior(.basedOnSize)
            hairline
            footer
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.55), radius: 30, y: 14)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private var hairline: some View {
        Rectangle()
            .fill(.white.opacity(0.10))
            .frame(height: 0.5)
    }

    // MARK: - 头部

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("封面流调参")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                Text(tuning.snapshot.summaryLine1)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.accent.opacity(0.9))
            }
            Spacer(minLength: 6)
            // 收起面板后仍然把数值贴在屏幕上 —— 截图牌堆时能看到参数。
            Button {
                tuning.showBadge.toggle()
            } label: {
                Image(systemName: tuning.showBadge ? "eye" : "eye.slash")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(tuning.showBadge ? "隐藏数值贴片" : "显示数值贴片")

            Button {
                withAnimation(.snappy(duration: 0.26)) { tuning.isPanelVisible = false }
            } label: {
                Text("收起")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.white.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 15)
        .padding(.top, 13)
        .padding(.bottom, 11)
    }

    // MARK: - 单行

    private func row(_ spec: DeckTuning.Spec) -> some View {
        HStack(spacing: 10) {
            Text(spec.title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.82))
                .frame(width: 56, alignment: .leading)

            Slider(value: tuning.binding(for: spec.key), in: spec.range)
                .tint(Theme.accent)
                .controlSize(.mini)

            Text(spec.text(tuning.value(for: spec.key)))
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Theme.accent)
                .frame(width: 62, alignment: .trailing)
        }
    }

    // MARK: - 底部

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                tuning.reset()
            } label: {
                Text("全部归零")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(.white.opacity(0.10), in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                tuning.copyToPasteboard()
                withAnimation(.snappy(duration: 0.2)) { copied = true }
                Task {
                    try? await Task.sleep(for: .seconds(1.6))
                    withAnimation(.snappy(duration: 0.2)) { copied = false }
                }
            } label: {
                Text(copied ? "已复制" : "复制参数")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.85))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Theme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 15)
        .padding(.top, 11)
        .padding(.bottom, 14)
    }
}

/// 收起面板后的数值贴片：两行等宽数字，压在屏幕顶部。
/// 牌堆截图里带着它，就不用再靠记忆复述参数。
struct DeckTuningBadge: View {

    let values: DeckTuningValues

    var body: some View {
        VStack(spacing: 1) {
            Text(values.summaryLine1)
            Text(values.summaryLine2)
        }
        .font(.system(size: 10, weight: .medium, design: .monospaced))
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.black.opacity(0.42), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 0.5)
        )
        .allowsHitTesting(false)
    }
}
