import ApplicationServices

enum PromptPasteStatus: Equatable {
    case inactive(String)
    case unauthorized, restricted, ready, noField, moved

    static let unconfigured = Self.inactive("设置快捷键后启用")

    static var access: Self {
        guard AXIsProcessTrusted() else { return .unauthorized }
        return CGPreflightPostEventAccess() ? .ready : .restricted
    }

    var title: String {
        switch self {
        case .inactive(let title): title
        case .unauthorized: "未获得授权"
        case .restricted: "暂时不可用"
        case .ready: "已就绪"
        case .noField: "未检测到输入框"
        case .moved: "输入位置已变化"
        }
    }

    var detail: String {
        switch self {
        case .inactive: "可在原输入框粘贴，按 ⇧↩ 只复制。"
        case .unauthorized: "请在「辅助功能」中允许「状态栏扩展」核对输入位置并粘贴。"
        case .restricted: "系统暂不允许发送粘贴快捷键，请检查「辅助功能」权限。"
        case .ready: "粘贴后内容会保留在剪贴板。按 ⇧↩ 只复制。"
        case .noField: "无法确认可粘贴的输入框，按回车复制后可自行粘贴。"
        case .moved: "为避免粘贴到其他位置，本次只复制。"
        }
    }

    var panelHelp: String? {
        switch self {
        case .ready, .inactive: nil
        case .unauthorized, .restricted: detail + "\n提示词助手 → 设置 → 快捷面板"
        case .noField, .moved: detail
        }
    }
}
