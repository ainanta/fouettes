//! Pure naming and resource-limit rules for executor sandboxing.
//! executor 沙箱的纯命名与资源限额规则。

use std::fmt;

/// Summary: validated resource limits applied to one executor cgroup.
/// 应用于单个 executor cgroup 且经校验的资源限额。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ResourceLimits {
    cpu_quota_percent: u32,
    memory_max_bytes: u64,
    pids_max: u32,
}

impl ResourceLimits {
    /// Summary: constructs positive limits without reading configuration or performing IO.
    /// 构造正数限额，不读取配置或执行 IO。
    /// Errors: rejects zero limits and CPU quotas that overflow cgroup representation.
    /// 拒绝零限额及会使 cgroup 表示溢出的 CPU 配额。
    pub fn new(
        cpu_quota_percent: u32,
        memory_max_bytes: u64,
        pids_max: u32,
    ) -> Result<Self, SandboxPolicyError> {
        if cpu_quota_percent == 0 || memory_max_bytes == 0 || pids_max == 0 {
            return Err(SandboxPolicyError::NonPositiveLimit);
        }
        cpu_quota_percent
            .checked_mul(1_000)
            .ok_or(SandboxPolicyError::CpuQuotaOverflow)?;
        Ok(Self {
            cpu_quota_percent,
            memory_max_bytes,
            pids_max,
        })
    }

    /// Summary: renders the cgroup v2 `cpu.max` value using a 100 ms period.
    /// 使用 100 毫秒周期渲染 cgroup v2 的 `cpu.max` 值。
    pub fn cpu_max(self) -> String {
        format!("{} 100000", self.cpu_quota_percent * 1_000)
    }

    /// Summary: returns the hard memory ceiling in bytes.
    /// 返回以字节为单位的内存硬上限。
    pub const fn memory_max_bytes(self) -> u64 {
        self.memory_max_bytes
    }

    /// Summary: returns the maximum number of tasks in the cgroup.
    /// 返回 cgroup 内允许的最大任务数。
    pub const fn pids_max(self) -> u32 {
        self.pids_max
    }
}

/// Summary: encodes an arbitrary executor name as a traversal-safe lowercase hex component.
/// 将任意 executor 名称编码为不可路径穿越的小写十六进制分量。
pub fn executor_path_component(name: &str) -> String {
    let mut encoded = String::with_capacity(name.len() * 2);
    for byte in name.bytes() {
        use std::fmt::Write as _;
        let _ = write!(encoded, "{byte:02x}");
    }
    encoded
}

/// Summary: reports whether an executor's cumulative OOM-kill counter advanced.
/// 报告 executor 的累计 OOM kill 计数是否增长。
pub const fn has_new_oom_kill(baseline: u64, current: u64) -> bool {
    current > baseline
}

/// Summary: sandbox policy validation failures without configuration values.
/// 不包含配置值的沙箱策略校验失败。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum SandboxPolicyError {
    /// At least one resource limit is zero. 至少一项资源限额为零。
    NonPositiveLimit,
    /// CPU quota cannot be represented in cgroup units. CPU 配额无法用 cgroup 单位表示。
    CpuQuotaOverflow,
}

impl fmt::Display for SandboxPolicyError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NonPositiveLimit => {
                formatter.write_str("sandbox resource limits must be positive")
            }
            Self::CpuQuotaOverflow => formatter.write_str("sandbox CPU quota is too large"),
        }
    }
}

impl std::error::Error for SandboxPolicyError {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resource_limits_when_valid_render_cgroup_values() {
        let limits = ResourceLimits::new(150, 268_435_456, 64).expect("valid limits");
        assert_eq!(limits.cpu_max(), "150000 100000");
        assert_eq!(limits.memory_max_bytes(), 268_435_456);
        assert_eq!(limits.pids_max(), 64);
    }

    #[test]
    fn resource_limits_when_zero_or_overflowing_reject() {
        for limits in [
            ResourceLimits::new(0, 1, 1),
            ResourceLimits::new(1, 0, 1),
            ResourceLimits::new(1, 1, 0),
            ResourceLimits::new(u32::MAX, 1, 1),
        ] {
            assert!(limits.is_err());
        }
    }

    #[test]
    fn executor_path_component_when_name_has_traversal_encodes_every_byte() {
        assert_eq!(executor_path_component("../甲"), "2e2e2fe794b2");
        assert_eq!(executor_path_component("fake"), "66616b65");
    }

    #[test]
    fn oom_kill_when_counter_changes_detects_only_growth() {
        assert!(has_new_oom_kill(2, 3));
        assert!(!has_new_oom_kill(2, 2));
        assert!(!has_new_oom_kill(2, 1));
    }
}
