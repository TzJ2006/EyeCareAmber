import CoreGraphics
import Foundation

/// 通过显示器的 Gamma 查找表（LUT）施加色温 / 亮度。
///
/// 为什么用 LUT 而不是盖一层半透明窗口：
///   1. **零持续开销**。LUT 写进显示管线之后由扫描输出硬件应用，
///      不参与窗口合成，CPU / GPU 占用真正是 0，不影响电池。
///      半透明覆盖窗口则要求合成器每帧多混合一层全屏图层。
///   2. **真正覆盖一切**。所有屏幕、所有窗口、全屏应用、游戏、视频、
///      甚至菜单栏和 Dock，都在 LUT 之后 —— 没有任何东西能「漏出来」。
///   3. **不破坏对比度**。覆盖层是往画面上「加光」，黑色会变成灰色；
///      LUT 是缩放输出，黑还是黑。
///
/// 代价：截图 / 录屏拍不到效果（这通常反而是优点），以及少数
/// 采集卡 / 虚拟显示器不支持写 LUT —— 那种情况回落到覆盖层。
final class GammaController {

    /// 显示器电光转换函数的近似指数。LUT 存的是编码值，
    /// 想得到线性光域的增益 g，要写入 g^(1/γ)。
    private static let displayGamma: Double = 2.2

    struct Baseline: Equatable {
        var red: [CGGammaValue]
        var green: [CGGammaValue]
        var blue: [CGGammaValue]
    }

    /// 供自检注入的内存替身，默认直接走 CoreGraphics。
    struct Backend {
        var activeDisplays: () -> [CGDirectDisplayID] = GammaController.activeDisplays
        var onlineDisplays: () -> [CGDirectDisplayID] = GammaController.onlineDisplays
        var readTable: (CGDirectDisplayID) -> Baseline? = GammaController.cgReadTable
        var writeTable: (CGDirectDisplayID, Baseline) -> Bool = GammaController.cgWriteTable
    }

    private let backend: Backend

    /// 各显示器「我们动手之前」的原始 LUT —— 里面含用户的 ColorSync 校准，
    /// 必须在它基础上叠加，不能覆盖掉。
    ///
    /// 只有在该屏确认 `restore()` 写回成功或物理离线时才移除；休眠中的屏
    /// 硬件仍留着我们的暖色 LUT，删掉基线会导致唤醒时把暖色误当成原始校准。
    private var baselines: [CGDirectDisplayID: Baseline] = [:]

    /// 按显示器维度记录当前实际写入的线性增益。
    ///
    /// 不能只存一个全局 `appliedGain`：部分或全部显示器休眠期间如果目标变化，
    /// 单值会被覆盖，等休眠屏唤醒（硬件仍留着旧 LUT）时 `updateStompedBaselines()`
    /// 会误判为外部覆写，把旧暖色 LUT 当成新基线存下来，白天再也恢复不回白色。
    private var appliedGains: [CGDirectDisplayID: RGBGain] = [:]

    /// 上一次写入是否有显示器失败（用于自动回落到覆盖层）。
    private var lastApplyFailed = false
    private var isActive: Bool { !appliedGains.isEmpty }

    init(backend: Backend = Backend()) {
        self.backend = backend
    }

    // MARK: - 显示器枚举

    static func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// 含休眠中但仍物理连接的显示器，用于区分「休眠」和「拔线」。
    /// `CGGetActiveDisplayList` 会剔除休眠中的屏幕，拿它清理基线或状态会把休眠屏误当离线。
    static func onlineDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    private static func cgReadTable(for id: CGDirectDisplayID) -> Baseline? {
        let capacity = CGDisplayGammaTableCapacity(id)
        guard capacity > 1 else { return nil }
        var red = [CGGammaValue](repeating: 0, count: Int(capacity))
        var green = red
        var blue = red
        var sampleCount: UInt32 = 0
        let err = CGGetDisplayTransferByTable(id, capacity, &red, &green, &blue, &sampleCount)
        guard err == .success, sampleCount > 1 else { return nil }
        let n = Int(sampleCount)
        return Baseline(red: Array(red.prefix(n)),
                        green: Array(green.prefix(n)),
                        blue: Array(blue.prefix(n)))
    }

    private static func cgWriteTable(for id: CGDirectDisplayID, table: Baseline) -> Bool {
        CGSetDisplayTransferByTable(id, UInt32(table.red.count),
                                    table.red, table.green, table.blue) == .success
    }

    // MARK: - 基线

    /// 只读取单台显示器的基线，不影响其它已记录的基线。
    /// 用于热插拔：新接上的显示器 LUT 还没被我们动过，单独读是安全的。
    private func captureBaseline(for id: CGDirectDisplayID) {
        if let table = backend.readTable(id) {
            baselines[id] = table
        }
        // 没读出校准表时不写入，避免用猜测的线性斜坡覆盖用户校准。
    }

    // MARK: - 施加

    /// 把线性光增益写进所有活动显示器。
    ///
    /// - Parameter force: 忽略「增益没变就跳过」的短路，用于显示器热插拔 / 唤醒后强制重写。
    /// - Returns: 是否全部成功。
    @discardableResult
    func apply(_ gain: RGBGain, force: Bool = false) -> Bool {
        if lastApplyFailed && !force { return false }

        let displays = backend.activeDisplays()
        // 所有显示器都在休眠时不动 `appliedGains` 也不标记失败，等唤醒后按原状态续上。
        guard !displays.isEmpty else { return !lastApplyFailed }

        if !force, displays.allSatisfy({ appliedGains[$0] == gain }) {
            return true
        }

        // 补齐还没有基线的显示器（首次运行或热插拔）。必须在写入循环之前做完，
        // 否则中途读基线会把已经写进去的效果当成「原始校准」。
        for id in displays where baselines[id] == nil {
            captureBaseline(for: id)
        }

        // 线性增益 → 编码域增益
        let er = CGGammaValue(pow(max(gain.r, 0), 1 / Self.displayGamma))
        let eg = CGGammaValue(pow(max(gain.g, 0), 1 / Self.displayGamma))
        let eb = CGGammaValue(pow(max(gain.b, 0), 1 / Self.displayGamma))

        var allOK = true
        for id in displays {
            guard let base = baselines[id] else { allOK = false; continue }

            let n = base.red.count
            var red = [CGGammaValue](repeating: 0, count: n)
            var green = red
            var blue = red
            for i in 0..<n {
                red[i]   = base.red[i]   * er
                green[i] = base.green[i] * eg
                blue[i]  = base.blue[i]  * eb
            }
            if !backend.writeTable(id, Baseline(red: red, green: green, blue: blue)) {
                allOK = false
            } else {
                appliedGains[id] = gain
            }
        }

        guard allOK else {
            // 全屏覆盖层启用前撤销已成功的写入。等唤醒或配置变化再尝试 LUT。
            restore()
            lastApplyFailed = true
            return false
        }
        lastApplyFailed = false
        return true
    }

    /// 交还控制权：把开机时抓到的原始 LUT 一字不差地写回去。
    ///
    /// 这里**刻意不用** `CGDisplayRestoreColorSyncSettings()`。那个 API 名义上是
    /// 「从 ColorSync 描述文件恢复」，但实测在内建 XDR 屏上会把系统为当前显示预设
    /// 加载的校准曲线直接抹成线性斜坡，并且不会自己长回来 —— 等于永久破坏了
    /// 用户的显示器校准，直到重新登录。
    ///
    /// 写回自己抓的基线是无损的：我们抓的就是动手之前那一份。
    func restore() {
        lastApplyFailed = false
        guard isActive else { return }

        // 先清掉已经物理断开的屏；休眠中的屏仍在 online 列表里，保留基线等唤醒再还原。
        let online = Set(backend.onlineDisplays())
        if !online.isEmpty {
            baselines = baselines.filter { online.contains($0.key) }
            appliedGains = appliedGains.filter { online.contains($0.key) }
        }

        let active = Set(backend.activeDisplays())
        for id in Array(appliedGains.keys) where active.contains(id) {
            guard let base = baselines[id], backend.writeTable(id, base) else {
                NSLog("Amber: 无法恢复显示器 %u 的 LUT", id)
                continue
            }
            appliedGains.removeValue(forKey: id)
            // 确认已经无损写回后再释放基线，这样下次重新启用时能捕获到用户可能换过的新 ColorSync 描述文件。
            baselines.removeValue(forKey: id)
        }
    }

    var unrestoredDisplays: Set<CGDirectDisplayID> { Set(appliedGains.keys) }

    /// 显示器配置变化（插拔、改分辨率、切主屏）后调用。
    ///
    /// 只按 `onlineDisplays()` 清理真正断开的屏，绝不用 `activeDisplays()` ——
    /// 否则显示器休眠触发重配置时会丢掉基线，唤醒后把暖色 LUT 误当成原始校准。
    func handleDisplayReconfiguration() {
        let online = Set(backend.onlineDisplays())
        guard !online.isEmpty else { return }
        baselines = baselines.filter { online.contains($0.key) }
        appliedGains = appliedGains.filter { online.contains($0.key) }
    }

    /// 检查 LUT 是否被外部程序覆写（系统「夜览」、其它显示工具、显卡驱动…），
    /// 是的话把对方的表当作新基线重新接管。
    ///
    /// 只读几个采样点，微秒级，可以在每次定时唤醒时顺手做掉。
    /// - Returns: 是否发生了重新接管。
    @discardableResult
    func updateStompedBaselines() -> Bool {
        guard isActive else { return false }

        var stompedDisplays: [CGDirectDisplayID] = []
        for id in backend.activeDisplays() {
            guard let base = baselines[id],
                  let gain = appliedGains[id],
                  let current = backend.readTable(id),
                  current.red.count > 1 else { continue }

            // 线性增益 → 编码域增益（按该显示器自己实际写入的 gain 比对，避免休眠错配）。
            let er = CGGammaValue(pow(max(gain.r, 0), 1 / Self.displayGamma))
            let eg = CGGammaValue(pow(max(gain.g, 0), 1 / Self.displayGamma))
            let eb = CGGammaValue(pow(max(gain.b, 0), 1 / Self.displayGamma))

            // 取四分之三高度处采样：顶端容易被各种钳位掩盖差异。
            let readIdx = current.red.count * 3 / 4
            let baseIdx = base.red.count * 3 / 4
            let expected = (base.red[baseIdx] * er, base.green[baseIdx] * eg, base.blue[baseIdx] * eb)
            let drift = max(abs(current.red[readIdx] - expected.0),
                            max(abs(current.green[readIdx] - expected.1),
                                abs(current.blue[readIdx] - expected.2)))
            if drift > 0.004 { stompedDisplays.append(id) }
        }

        guard !stompedDisplays.isEmpty else { return false }

        // 对方写的表就是新的真相：当作新基线，把我们的增益重新叠上去。
        for id in stompedDisplays {
            baselines.removeValue(forKey: id)
            captureBaseline(for: id)
        }
        return true
    }
}
