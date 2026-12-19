use chrono::{DateTime, Local, Utc};
use windows_sys::Win32::Globalization::{GetLocaleInfoEx, LOCALE_ITIME};

#[derive(Clone, Copy)]
pub(crate) enum Clock {
    TwelveHour,
    TwentyFourHour,
}

impl Clock {
    pub fn user_preference() -> Self {
        let mut value = [0u16; 2];
        // A null locale name selects the current user, including their regional overrides.
        let length = unsafe {
            GetLocaleInfoEx(
                std::ptr::null(),
                LOCALE_ITIME,
                value.as_mut_ptr(),
                value.len() as i32,
            )
        };
        if length == 2 && value[0] == u16::from(b'0') {
            Self::TwelveHour
        } else {
            Self::TwentyFourHour
        }
    }

    fn pattern(self) -> &'static str {
        match self {
            Self::TwelveHour => "%Y-%m-%d %-I:%M:%S %p",
            Self::TwentyFourHour => "%Y-%m-%d %H:%M:%S",
        }
    }

    pub fn format(self, at: DateTime<Utc>) -> String {
        at.with_timezone(&Local).format(self.pattern()).to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gui_times_show_seconds_in_the_users_clock_convention() {
        for (source, twelve, twenty_four) in [
            (
                "2026-12-19T16:42:16.750+11:00",
                "2026-12-19 4:42:16 PM",
                "2026-12-19 16:42:16",
            ),
            (
                "2026-12-19T00:00:00.000-08:00",
                "2026-12-19 12:00:00 AM",
                "2026-12-19 00:00:00",
            ),
        ] {
            let at = DateTime::parse_from_rfc3339(source).unwrap();
            assert_eq!(at.format(Clock::TwelveHour.pattern()).to_string(), twelve);
            assert_eq!(
                at.format(Clock::TwentyFourHour.pattern()).to_string(),
                twenty_four
            );
        }
    }
}
