//! `[schedule]` of a project's `.factory-ci.toml` (011, contracts/factory-ci-toml.md). Pure, UTC.

/// Seconds; `every` is 900 to 2,678,400, `offset` is smaller than `every`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Schedule {
    pub every: i64,
    pub offset: i64,
}

/// `^[1-9][0-9]{0,4}[mhd]$` to seconds.
fn secs(text: &str) -> Option<i64> {
    let b = text.as_bytes();
    let (digits, unit) = b.split_at(b.len().checked_sub(1)?);
    let well = (1..=5).contains(&digits.len())
        && (b'1'..=b'9').contains(&digits[0])
        && digits.iter().all(u8::is_ascii_digit);
    if !well {
        return None;
    }
    let n: i64 = text[..digits.len()].parse().ok()?;
    match unit[0] {
        b'm' => Some(n * 60),
        b'h' => Some(n * 3600),
        b'd' => Some(n * 86_400),
        _ => None,
    }
}

/// `every` matches `^[1-9][0-9]{0,4}[mhd]$` (15m to 31d); `offset` is `None` (0) or
/// `^(0|[1-9][0-9]{0,4}[mhd])$`, strictly smaller than `every`. The error is fixed text.
pub fn parse(every: &str, offset: Option<&str>) -> Result<Schedule, String> {
    const REFUSED: &str = "schedule value refused";
    let every = secs(every)
        .filter(|s| (900..=2_678_400).contains(s))
        .ok_or(REFUSED)?;
    let offset = match offset {
        None | Some("0") => 0,
        Some(o) => secs(o).ok_or(REFUSED)?,
    };
    if offset >= every {
        return Err(REFUSED.to_string());
    }
    Ok(Schedule { every, offset })
}

impl Schedule {
    /// `now - ((now - offset) mod every)`: the latest slot at or before `now`.
    pub fn due(&self, now: i64) -> i64 {
        now - (now - self.offset).rem_euclid(self.every)
    }
}

/// The slot instant as `YYYYMMDDTHHMMSSZ` (UTC).
pub fn stamp(slot: i64) -> String {
    let days = slot.div_euclid(86_400);
    let rest = slot.rem_euclid(86_400);
    // civil from days (Hinnant)
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!(
        "{y:04}{m:02}{d:02}T{:02}{:02}{:02}Z",
        rest / 3600,
        rest % 3600 / 60,
        rest % 60
    )
}
