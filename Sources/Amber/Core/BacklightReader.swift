import CoreGraphics
import Darwin
import Foundation
import IOKit

/// 估算内置屏当前的背光输出（nits）。**是模型值，不是实测值。**
///
/// 为什么需要它：Amber 写的是 gamma LUT，做的是**相对衰减**。同一个 0.75 系数，
/// 在 400 nits 背光下是 300 nits（偏亮），在 30 nits 背光下只有 22.5 nits ——
/// 后者已经接近文献公认的暗环境舒适下界。而 macOS 自动亮度**已经**按环境光降过
/// 一次背光，Amber 再降一次就是两个调光环串联，且此前完全不知道第一环已经生效。
///
/// ## 为什么不直接读 IORegistry 报的 nits
///
/// 因为 `IODisplayParameters.BrightnessMilliNits` 里**没有一个字段是读数**，四个
/// 全是出厂标定常量。同一节点的 `backlight-calibration-parameters` 直接给出了对照
/// （16.16 定点，除以 65536）：
///
/// | 标定键 | 解出 | 对应的 BrightnessMilliNits 字段 |
/// |---|---|---|
/// | `lMinPanel` | 0.9765 nits | `min` = 976 |
/// | `lMidPanel` | 381.79 nits | `value` = 381794 |
/// | `lMaxPanel` | 1599.99 nits | `max` = 1599999 |
/// | `lMidProduct` | 140.0 nits | `uncalMilliNits` = 140000 |
///
/// 所以 v1.1.0 观察到的「`value` 连续七小时逐字节不变」是对的，但归因错了：它不是
/// 陈旧的开机快照，它是 `lMidPanel` —— 一个本来就不会变的出厂常量。`CurrentNits`
/// 恒为 0、IOReport 的 backlight 通道给同一批数，都是同一个原因。
///
/// **读到一个看起来合理的假值比读不到更糟** —— 它会被当成实测数据显示给用户，
/// 并参与舒适下限判断。v1.1.0 就是这么发出去的。
///
/// ## 模型
///
/// 满量程直接取自出厂的 SDR 亮度阶梯 `backlight-marketing-table`（同样是 16.16 定点，
/// 17 项 = 0 加上键盘亮度键的 16 档）：
///
/// ```
/// 0, 1.0, 2.03, 4.11, 8.31, 16.83, 34.11, 69.12, 140.0,
/// 167.9, 201.4, 241.6, 289.8, 347.7, 417.0, 500.2, 600.0   （nits）
/// 满量程 = 顶档 = 600 nits
/// nits   = linear × 满量程
/// ```
///
/// 这条推导**不是循环论证**，因为两个来源互不相干却指向同一个数：
/// `DisplayServicesGetLinearBrightnessUsableRange` 报的下限实测精确等于 1/600，
/// 而阶梯的最低非零档是 1.0 nits、顶档是 600.0 nits —— `1.0 / 600.0 = 1/600`。
/// 也就是说 `linear` 就是「nits ÷ 阶梯顶档」。`fullScaleNits()` 每次都重新核对这
/// 一致性，对不上就返回 nil。
///
/// 600 nits 也正是 Apple 对 Liquid Retina XDR 公布的 **SDR 峰值**规格。容易搞混的是
/// 另外两个数：1000 nits 是 **HDR 持续全屏**、1600 nits 是 **HDR 峰值**（后者就是
/// 上表的 `lMaxPanel`）。拿 HDR 的数字去校验 SDR 的标度会得出错误的满量程。
///
/// 早先的写法是 `lMinPanel / usableRange.lower = 0.976 / (1/600) = 585.6`，
/// **分子取错了标度** —— 拿 Panel（这块面板的实测下限）去除 Product 的归一化下限。
/// 正确的配对是 Product 对 Product，结果就是 600。误差 2.4%，方向偏低。
///
/// ## 限制
///
/// - **这是模型值。** 从未与照度计／色度计比对过，界面与文档必须如实标注，不得
///   称之为实测。出厂阶梯本身是 Apple 的标定结果，但「linear 在整个行程上严格
///   正比于亮度」这一步仍然只有间接证据。
/// - **仅 Apple Silicon 内置屏。** `AppleARMBacklight` 在 Intel Mac 和外接屏上不存在。
///   外接屏没有 DDC 层面的绝对亮度通道（VESA MCCS 的 VCP 0x10 是无量纲的 0–100），
///   EDID 的 HDR 静态元数据块也只描述 HDR 能力、不描述当前 SDR 白场。所以外接屏
///   一律返回 nil，只做色温，不宣称任何绝对值。
/// - 读的是「macOS 自动亮度决定的背光」，**不是环境光照度**。决策路径上 Amber 不碰
///   ALS，也不会拿它去显示伪造的 lux（`AmbientLightReader` 只服务于 `--ambient` 诊断，
///   输出的是未标定的原始读数，不参与任何决策）。
enum BacklightReader {

    /// 当前背光的**模型估算值**，单位 nits（cd/m²）。任何一环不自洽就返回 nil。
    static func currentNits() -> Double? {
        guard let linear = linearBrightness(), let scale = fullScaleNits() else { return nil }
        let nits = linear * scale
        // 合理性闸门。真实面板的持续输出落在个位数到四位数 nits 之间；
        // 超出这个范围说明某个符号的含义变了，宁可当作读不到。
        guard nits > 0, nits < 10_000 else { return nil }
        return nits
    }

    /// 面板满量程（nits）= 出厂 SDR 亮度阶梯的顶档。见类型注释。
    ///
    /// 两个互不相干的出厂来源必须对上，否则返回 nil：阶梯自己的
    /// 「最低非零档 ÷ 顶档」应当等于 `linear` 声明的可用下限。
    static func fullScaleNits() -> Double? {
        guard let ladder = marketingLadder(),
              let top = ladder.last,
              let bottom = ladder.first(where: { $0 > 0 }),
              let lower = linearUsableRange()?.lower,
              lower > 0
        else { return nil }

        let implied = bottom / top
        guard abs(implied - lower) / lower < 0.01 else { return nil }
        // 笔记本与显示器的满量程落在几十到几千 nits；越界说明推导前提不成立。
        guard top > 50, top < 5_000 else { return nil }
        return top
    }

    /// 出厂 SDR 亮度阶梯（`backlight-marketing-table`），单位 nits，低到高。
    ///
    /// 存的是 16.16 定点的小端 `UInt32` 数组，17 项 = 0 加上 16 个亮度档。
    /// 单调性是解码正确性的闸门：解错字节序或定点位数会立刻破坏它。
    static func marketingLadder() -> [Double]? {
        guard let data = backlightProperty("backlight-marketing-table") as? Data,
              data.count >= 8, data.count % 4 == 0
        else { return nil }

        let bytes = [UInt8](data)
        var ladder: [Double] = []
        ladder.reserveCapacity(bytes.count / 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let raw = UInt32(bytes[i])
                    | UInt32(bytes[i + 1]) << 8
                    | UInt32(bytes[i + 2]) << 16
                    | UInt32(bytes[i + 3]) << 24
            ladder.append(Double(raw) / 65_536)
        }
        guard zip(ladder, ladder.dropFirst()).allSatisfy({ $0 <= $1 }) else { return nil }
        return ladder
    }

    /// `DisplayServicesGetLinearBrightness`。0–1，与亮度成正比（见类型注释）。
    static func linearBrightness() -> Double? {
        guard let getLinearFn, let display = builtinDisplay() else { return nil }
        var value: Float = -1
        guard getLinearFn(display, &value) == 0, value >= 0, value <= 1 else { return nil }
        return Double(value)
    }

    /// `linear` 的可用区间。下限 = 出厂阶梯最低非零档 ÷ 顶档，是满量程交叉验证的另一半。
    /// 注意它**不是** `linear` 的硬下界 —— 滑杆拉到底时 `linear` 会一路走到精确的 0。
    static func linearUsableRange() -> (lower: Double, upper: Double)? {
        guard let usableRangeFn, let display = builtinDisplay() else { return nil }
        var lower: Float = -1, upper: Float = -1
        guard usableRangeFn(display, &lower, &upper) == 0,
              lower > 0, upper > lower else { return nil }
        return (Double(lower), Double(upper))
    }

    // MARK: - DisplayServices 弱链接

    private typealias GetLinear =
        @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias GetUsableRange = @convention(c) (
        CGDirectDisplayID, UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>
    ) -> Int32

    private static let handle: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY
    )

    private static func lookup<T>(_ name: String, as type: T.Type) -> T? {
        guard let handle, let address = dlsym(handle, name) else { return nil }
        return unsafeBitCast(address, to: T.self)
    }

    private static let getLinearFn = lookup(
        "DisplayServicesGetLinearBrightness", as: GetLinear.self)
    private static let usableRangeFn = lookup(
        "DisplayServicesGetLinearBrightnessUsableRange", as: GetUsableRange.self)

    /// 背光只存在于内置屏，外接屏一律不碰。
    private static func builtinDisplay() -> CGDirectDisplayID? {
        GammaController.activeDisplays().first { CGDisplayIsBuiltin($0) != 0 }
    }

    // MARK: - IORegistry

    /// 读 `AppleARMBacklight` 节点上的任意一个属性。
    private static func backlightProperty(_ name: String) -> Any? {
        guard let matching = IOServiceMatching("AppleARMBacklight") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(
            service, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    /// 整张 `IODisplayParameters`。
    ///
    /// 这里面**没有一个字段是读数**，四个全是出厂标定常量（见类型注释的对照表）。
    /// 决策路径不使用它，只在 `--ambient` 与 `--compare-presets` 里作为对照打印。
    static func diagnosticParameters() -> [String: Any]? {
        backlightProperty("IODisplayParameters") as? [String: Any]
    }

    /// 从 `IODisplayParameters` 里取某个子标度的某个字段。
    static func parameterField(_ key: String, _ field: String,
                               in parameters: [String: Any]? = nil) -> Double? {
        let source = parameters ?? diagnosticParameters()
        guard let scale = source?[key] as? [String: Any],
              let value = scale[field] as? Int
        else { return nil }
        return Double(value)
    }

    /// IORegistry 直接报出的 nits，**仅供诊断对照**。它是出厂常量 `lMidPanel`，不是读数。
    static func registryNitsForDiagnostics() -> Double? {
        parameterField("BrightnessMilliNits", "value").map { $0 / 1_000 }
    }
}
