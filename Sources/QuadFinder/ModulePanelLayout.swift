import CoreGraphics

/// One sizing contract for every side module. Keeping this outside an
/// individual module prevents Image, Hex and Text from drifting apart again.
struct ModulePanelWidthPolicy: Equatable, Sendable {
    let minimumWidth: CGFloat
    let idealWidth: CGFloat
    let maximumWidth: CGFloat

    func clamp(_ width: CGFloat) -> CGFloat {
        guard width.isFinite else { return idealWidth }
        return min(maximumWidth, max(minimumWidth, width))
    }
}

enum ModulePanelLayout {
    static let policy = ModulePanelWidthPolicy(
        minimumWidth: 240,
        idealWidth: 320,
        maximumWidth: 560
    )

    // Named policies make the equality an explicit, testable contract.
    static let imagePolicy = policy
    static let hexPolicy = policy
    static let textPolicy = policy

    static let paneMinimumWidth: CGFloat = 180
    static let dividerWidth: CGFloat = 1

    // Compatibility names used by existing layout and tests.
    static var minimumWidth: CGFloat { policy.minimumWidth }
    static var idealWidth: CGFloat { policy.idealWidth }
    static var maximumWidth: CGFloat { policy.maximumWidth }

    /// Width of the module area beside the panes. `fraction` is the remembered share of `total`
    /// (0 for the modules' ideal width). The panes keep their minimum width, and each visible
    /// module keeps its minimum when there is room for it.
    static func moduleAreaWidth(total: CGFloat, fraction: Double, modules: Int,
                                handleWidth: CGFloat = DividerMetrics.pointerHitThickness) -> CGFloat {
        guard modules > 0, total.isFinite, total > 0 else { return 0 }
        let dividers = CGFloat(modules - 1) * dividerWidth
        let minimum = CGFloat(modules) * minimumWidth + dividers
        let ideal = CGFloat(modules) * idealWidth + dividers
        let maximum = max(0, total - paneMinimumWidth - handleWidth)
        let wanted = fraction > 0 && fraction.isFinite ? CGFloat(fraction) * total : ideal
        return min(maximum, max(minimum, wanted)).rounded(.down) // whole points keep the text sharp
    }
}
