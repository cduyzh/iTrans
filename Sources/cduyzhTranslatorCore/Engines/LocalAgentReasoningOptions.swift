import Foundation

/// Presents only capabilities confirmed for the selected model. None stays visible so the
/// user can discover it without mistaking an unsupported override for disabled reasoning.
struct LocalAgentReasoningOptions {
    let model: LocalCodexCLIModelChoice?
    let transport: LocalAgentTransport
    let currentEffort: String

    var options: [(String, String)] {
        var values = ["default", "none"]
        let order = ["minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
        let advertised = Set(model?.reasoningEfforts ?? [])
            .subtracting(["default", "none"])
            .sorted {
                let lhs = order.firstIndex(of: $0) ?? order.count
                let rhs = order.firstIndex(of: $1) ?? order.count
                return lhs == rhs ? $0 < $1 : lhs < rhs
            }
        values += advertised
        // An unavailable catalog must not hide or overwrite a saved explicit choice.
        if !currentEffort.isEmpty && !values.contains(currentEffort) {
            values.append(currentEffort)
        }
        return values.map { value in
            var label = value == "default"
                ? (transport == .magpie ? "模型默认" : "跟随 CLI 默认")
                : Self.displayName(value)
            if model == nil && value != "default" { label += " · 未确认支持" }
            return (value, label)
        }
    }

    var disabledValues: Set<String> {
        let supported = Set(model?.reasoningEfforts ?? [])
        return Set(options.map(\.0).filter { $0 != "default" && !supported.contains($0) })
    }

    var explanation: String {
        guard let model else {
            return "请先扫描并选择一个具体模型，确认其支持的思考程度。CLI 默认或自定义模型的能力尚未确认；已保存的强度会保留，但不代表已成功关闭思考。"
        }
        guard model.supportsNoReasoning else {
            return "当前模型未提供“不思考（None）”。可在模型下拉选择标注“支持不思考”的模型；Low 仍包含思考，不能视为关闭。"
        }
        return transport == .magpie
            ? "不思考（None）会显式请求关闭推理；其余强度由你选择。“模型默认”不传思考参数，由模型决定。选择后自动保存。"
            : "不思考（None）会显式覆盖 CLI 的思考设置；其余强度由你选择。“跟随 CLI 默认”可能继承 Ultra 等高强度。选择后自动保存。"
    }

    /// A catalog change can invalidate an explicit choice. Explain any reset instead of
    /// silently letting Magpie fit an unsupported None request back to Low.
    var resetNotice: String? {
        guard let model, currentEffort != "default",
              !model.reasoningEfforts.contains(currentEffort) else { return nil }
        let fallback = transport == .magpie ? "模型默认" : "跟随 CLI 默认"
        return "当前模型不支持原先选择的“\(Self.displayName(currentEffort))”，已切换为“\(fallback)”；请重新选择思考程度。默认不等于不思考。"
    }

    static func displayName(_ value: String) -> String {
        switch value {
        case "none": return "不思考（None）"
        case "minimal": return "极少思考（Minimal）"
        case "low": return "轻度思考（Low）"
        case "medium": return "中等思考（Medium）"
        case "high": return "深入思考（High）"
        case "xhigh": return "更深入思考（XHigh）"
        case "max": return "最大强度（Max）"
        case "ultra": return "超高强度（Ultra）"
        default: return value
        }
    }
}
