/// 五级风险门禁等级（R0–R4），强制执行只升不降与不可删红线隔离。
public enum RiskLevel: String, Sendable, Hashable, Codable, CaseIterable, Comparable {
    /// R0：只读事实展示（严禁进入删除队列）
    case r0 = "R0"
    /// R1：高置信可再生缓存（允许规则声明默认勾选）
    case r1 = "R1"
    /// R2：需用户确认的可清理数据（默认不勾选）
    case r2 = "R2"
    /// R3：高影响数据，需强警告且默认不勾选
    case r3 = "R3"
    /// R4：系统保护 / 核心数据 / 共享冲突（底层接口直接拒收删除）
    case r4 = "R4"

    /// 用于比较风险高低的内部数值序
    private var rank: Int {
        switch self {
        case .r0: return 0
        case .r1: return 1
        case .r2: return 2
        case .r3: return 3
        case .r4: return 4
        }
    }

    /// 比较两个风险等级的高低。
    public static func < (lhs: RiskLevel, rhs: RiskLevel) -> Bool {
        lhs.rank < rhs.rank
    }

    /// 是否允许进入删除事务门禁（仅 R1、R2、R3 允许，R0 与 R4 严格返回 `false`）。
    public var isDeletable: Bool {
        switch self {
        case .r1, .r2, .r3:
            return true
        case .r0, .r4:
            return false
        }
    }

    /// 是否允许规则声明默认勾选（仅 R1 允许，其余等级严格返回 `false`）。
    public var allowsDefaultSelection: Bool {
        self == .r1
    }

    /// 强制执行“风险只升不降”原则，将当前风险提升至不低于指定下限。
    /// - Parameter minimum: 最低风险等级要求。
    /// - Returns: 当前等级与 `minimum` 中的较高者。
    public func elevated(to minimum: RiskLevel) -> RiskLevel {
        max(self, minimum)
    }
}
