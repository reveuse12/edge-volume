// Haptics are macOS-only for now; the Windows build keeps the state but never pulses.
#![cfg_attr(not(target_os = "macos"), allow(dead_code))]
// Decides when a drag should produce trackpad haptic feedback. Ticks line up
// with the 16 notches of the macOS volume/brightness popup, and reaching 0% or
// 100% gives one stronger bump per approach so a held finger does not buzz.
const NOTCHES: f32 = 16.0;
const EDGE: f32 = 0.0005;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Pulse {
    Tick,
    Limit,
}

/// Actuator waveform and pulse count for a strength setting.
pub fn pattern(strength: &str, pulse: Pulse) -> (i32, i32) {
    match (strength, pulse) {
        ("light", Pulse::Tick) => (3, 1),
        ("medium", Pulse::Tick) => (4, 1),
        (_, Pulse::Tick) => (6, 1),
        // At Strong a tick already uses the strongest waveform, so the limit doubles it.
        ("strong", Pulse::Limit) => (6, 2),
        (_, Pulse::Limit) => (6, 1),
    }
}

#[derive(Default)]
pub struct Detents {
    at_limit: bool,
}

fn notch(level: f32) -> i32 {
    // Small bias so a read-back value sitting exactly on a notch is stable.
    (level * NOTCHES + 1e-3).floor() as i32
}

impl Detents {
    pub fn reset(&mut self) {
        self.at_limit = false;
    }
    /// `before`/`after` are the levels around one adjustment, `delta` the requested change.
    pub fn step(&mut self, before: f32, after: f32, delta: f32) -> Option<Pulse> {
        if !before.is_finite() || !after.is_finite() || !delta.is_finite() {
            return None;
        }
        let pushing_limit = (after <= EDGE && delta < 0.0) || (after >= 1.0 - EDGE && delta > 0.0);
        if pushing_limit {
            if self.at_limit {
                return None;
            }
            self.at_limit = true;
            return Some(Pulse::Limit);
        }
        if after > EDGE && after < 1.0 - EDGE {
            self.at_limit = false;
        }
        (notch(before) != notch(after)).then_some(Pulse::Tick)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ticks_once_per_notch() {
        let mut d = Detents::default();
        let mut ticks = 0;
        let mut level = 0.30;
        while level < 0.55 {
            let next = level + 0.004;
            if d.step(level, next, 0.004) == Some(Pulse::Tick) {
                ticks += 1;
            }
            level = next;
        }
        // 0.30..0.55 crosses the notches at 0.3125, 0.375, 0.4375 and 0.5.
        assert_eq!(ticks, 4);
    }

    #[test]
    fn no_tick_within_a_notch_or_when_sitting_on_one() {
        let mut d = Detents::default();
        assert_eq!(d.step(0.40, 0.41, 0.01), None);
        assert_eq!(d.step(0.5, 0.5, 0.0), None);
        assert_eq!(d.step(0.49999, 0.5, 0.00001), None);
    }

    #[test]
    fn limit_bumps_once_until_moving_away() {
        let mut d = Detents::default();
        assert_eq!(d.step(0.99, 1.0, 0.01), Some(Pulse::Limit));
        assert_eq!(d.step(1.0, 1.0, 0.01), None);
        assert_eq!(d.step(1.0, 1.0, 0.01), None);
        // Moving back down re-arms the bump.
        assert_eq!(d.step(1.0, 0.98, -0.02), Some(Pulse::Tick));
        assert_eq!(d.step(0.98, 1.0, 0.02), Some(Pulse::Limit));
        let mut low = Detents::default();
        assert_eq!(low.step(0.01, 0.0, -0.01), Some(Pulse::Limit));
    }

    #[test]
    fn strengths_get_stronger_and_limits_stay_distinct() {
        let ticks: Vec<_> = ["light", "medium", "strong"]
            .iter()
            .map(|s| pattern(s, Pulse::Tick).0)
            .collect();
        assert_eq!(ticks, [3, 4, 6]);
        for strength in ["light", "medium", "strong"] {
            assert_ne!(pattern(strength, Pulse::Tick), pattern(strength, Pulse::Limit));
        }
    }

    #[test]
    fn invalid_levels_are_silent() {
        let mut d = Detents::default();
        assert_eq!(d.step(f32::NAN, 0.5, 0.1), None);
        assert_eq!(d.step(0.5, 0.6, f32::INFINITY), None);
    }
}
