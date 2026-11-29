//! `[schedule]` of a project's `.factory-ci.toml` (011, contracts/factory-ci-toml.md). Pure, UTC.

/// Seconds; `every` is 900 to 2,678,400, `offset` is smaller than `every`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Schedule {
    pub every: i64,
    pub offset: i64,
}

/// `every` matches `^[1-9][0-9]{0,4}[mhd]$` (15m to 31d); `offset` is `None` (0) or
/// `^(0|[1-9][0-9]{0,4}[mhd])$`, strictly smaller than `every`. The error is fixed text.
pub fn parse(_every: &str, _offset: Option<&str>) -> Result<Schedule, String> {
    todo!("011 T010")
}

impl Schedule {
    /// `now - ((now - offset) mod every)`: the latest slot at or before `now`.
    pub fn due(&self, _now: i64) -> i64 {
        todo!("011 T010")
    }
}

/// The slot instant as `YYYYMMDDTHHMMSSZ` (UTC).
pub fn stamp(_slot: i64) -> String {
    todo!("011 T010")
}
