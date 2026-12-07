import SwiftUI
import UIKit

/// 系统搜索框（`UISearchTextField`）。
///
/// SwiftUI 没有对应的控件：`.searchable` 必须挂在导航栈上、由系统接管位置和展开动画，
/// 而这里需要的是「把搜索框塞进 toolbar 的 principal 位」。所以直接包 UIKit 那个 ——
/// 放大镜、清除钮、圆角、背景色、光标颜色全部是系统自己的实现，不用手拼。
struct SystemSearchField: UIViewRepresentable {
    @Binding var text: String
    var placeholder: String = "搜索"
    /// 出现时自动聚焦。只在第一次更新时执行，之后用户手动收起键盘不会被强行弹起。
    var autoFocus: Bool = false

    func makeUIView(context: Context) -> UISearchTextField {
        let field = UISearchTextField()
        field.placeholder = placeholder
        field.delegate = context.coordinator
        field.returnKeyType = .search
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.clearButtonMode = .whileEditing
        field.font = .systemFont(ofSize: 15)
        field.textColor = .white
        field.tintColor = UIColor(Theme.accent)
        // 深色底上按系统搜索框的观感给一层白 11% 的底，圆角和高度跟导航栏对齐。
        field.backgroundColor = UIColor.white.withAlphaComponent(0.11)
        // 和两侧 33pt 的圆钮同高，圆角取高度一半就是胶囊。
        field.layer.cornerRadius = 16.5
        field.layer.cornerCurve = .continuous
        field.clipsToBounds = true
        return field
    }

    func updateUIView(_ field: UISearchTextField, context: Context) {
        if field.text != text { field.text = text }

        if autoFocus, !context.coordinator.didFocus {
            context.coordinator.didFocus = true
            DispatchQueue.main.async { field.becomeFirstResponder() }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: SystemSearchField
        var didFocus = false

        init(_ parent: SystemSearchField) {
            self.parent = parent
        }

        func textFieldDidChangeSelection(_ textField: UITextField) {
            let value = textField.text ?? ""
            if parent.text != value { parent.text = value }
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            textField.resignFirstResponder()
            return true
        }

        func textFieldShouldClear(_ textField: UITextField) -> Bool {
            parent.text = ""
            return true
        }
    }
}
