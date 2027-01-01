import SwiftUI

/// 模块面板与宿主总览共用的卡片外观：控制底色 + 轻描边圆角。
/// 此前宿主总览与各模块面板各自手写一份 padding / 圆角 / 描边常量，
/// 收敛到这里保证跨模块视觉一致，调整只需改一处。
public struct ModuleCardModifier: ViewModifier {
    /// 描边不透明度：默认静息态；悬停高亮时可传入更大值。
    public var borderOpacity: Double

    public init(borderOpacity: Double = 0.075) {
        self.borderOpacity = borderOpacity
    }

    public func body(content: Content) -> some View {
        content
            .padding(12)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.84))
            .clipShape(RoundedRectangle(cornerRadius: 11))
            .overlay(
                RoundedRectangle(cornerRadius: 11)
                    .strokeBorder(Color.primary.opacity(borderOpacity), lineWidth: 0.75)
            )
    }
}

extension View {
    /// 套用模块卡片外观（12pt 内边距、11pt 圆角、0.75pt 轻描边）。
    public func moduleCard(borderOpacity: Double = 0.075) -> some View {
        modifier(ModuleCardModifier(borderOpacity: borderOpacity))
    }
}
