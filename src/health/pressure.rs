//! Live host warnings, using T3's pressure thresholds and hysteresis.
// Threshold functions adapted from T3 Code, apps/server/src/resourceTelemetry/HostResources.ts.
/*
MIT License

Copyright (c) 2026 T3 Tools Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
*/
use serde_json::{Value, json};
use std::sync::{Mutex, OnceLock};

#[derive(Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord, Debug)]
enum Level {
    #[default]
    None,
    Elevated,
    Severe,
}
use Level::*;

fn grade(previous: Level, value: f64, elevated: f64, severe: f64) -> Level {
    let holds = |level, threshold| value >= threshold * if previous >= level { 0.4 } else { 1.0 };
    if holds(Severe, severe) {
        Severe
    } else if holds(Elevated, elevated) {
        Elevated
    } else {
        None
    }
}

fn cpu_level(previous: Level, load: f64, idle: f64) -> Level {
    let level = grade(previous, load, 1.5, 3.0);
    let busy = |at| idle < if previous >= at { 0.25 } else { 0.1 };
    if level == Severe && busy(Severe) {
        Severe
    } else if level != None && busy(Elevated) {
        Elevated
    } else {
        None
    }
}

fn disk_level(previous: Level, free: f64, total: f64) -> Level {
    let below = |level, limit| free < limit * if previous >= level { 1.25 } else { 1.0 };
    if below(Severe, (5.0 * 1024_f64.powi(3)).min(total * 0.05)) {
        Severe
    } else if below(Elevated, (20.0 * 1024_f64.powi(3)).min(total * 0.15)) {
        Elevated
    } else {
        None
    }
}

const KINDS: [&str; 4] = ["memory", "cpu", "io", "disk"];
#[derive(Default)]
struct Monitor {
    levels: [Level; 4],
    unread: [u8; 4],
    active: Vec<&'static str>,
    candidate: Vec<&'static str>,
    candidate_since: f64,
    since: f64,
    observed_at: f64,
    cpu: Option<(u64, u64)>,
}

impl Monitor {
    fn observe(&mut self, readings: [Option<Level>; 4], now: f64) {
        if now - self.observed_at > 30.0 || now < self.observed_at {
            self.candidate_since = now;
        }
        self.observed_at = now;
        for (i, reading) in readings.into_iter().enumerate() {
            if let Some(level) = reading {
                self.levels[i] = level;
                self.unread[i] = 0;
            } else {
                self.unread[i] = self.unread[i].saturating_add(1);
                if self.unread[i] >= 6 {
                    self.levels[i] = None;
                }
            }
        }
        let candidate: Vec<_> = KINDS
            .into_iter()
            .zip(self.levels)
            .filter_map(|(kind, level)| (level == Severe).then_some(kind))
            .collect();
        if candidate != self.candidate {
            self.candidate = candidate;
            self.candidate_since = now;
        }
        // Confirm both onset and recovery; a brief spike/dip never replaces the card.
        if self.active != self.candidate && now - self.candidate_since >= 15.0 {
            self.active = self.candidate.clone();
            self.since = now;
        }
    }
    fn snapshot(&self) -> Value {
        json!({"kinds":self.active,"since":self.since,"observed_at":self.observed_at})
    }
}

pub(crate) fn sample() -> Value {
    static MONITOR: OnceLock<Mutex<Monitor>> = OnceLock::new();
    let mut monitor = MONITOR.get_or_init(Default::default).lock().unwrap();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64();
    if (0.0..5.0).contains(&(now - monitor.observed_at)) {
        return monitor.snapshot();
    }
    let mut readings = [Option::None; 4];
    #[cfg(target_os = "linux")]
    {
        let psi = |kind, stall, window| {
            std::fs::read_to_string(format!("/proc/pressure/{kind}"))
                .ok()
                .and_then(|text| psi_average(&text, stall, window))
        };
        let some = psi("memory", "some", "avg10")
            .map(|v| grade(monitor.levels[0], v, 10.0, f64::INFINITY));
        let full = psi("memory", "full", "avg10").map(|v| grade(monitor.levels[0], v, 2.0, 10.0));
        readings[0] = some.into_iter().chain(full).max();
        readings[1] = psi("cpu", "some", "avg60").map(|v| grade(monitor.levels[1], v, 25.0, 60.0));
        readings[2] = psi("io", "full", "avg60").map(|v| grade(monitor.levels[2], v, 10.0, 30.0));
    }
    #[cfg(target_os = "macos")]
    {
        let mut level: libc::c_int = 0;
        let mut len = std::mem::size_of_val(&level);
        if unsafe {
            libc::sysctlbyname(
                c"kern.memorystatus_vm_pressure_level".as_ptr(),
                (&mut level as *mut libc::c_int).cast(),
                &mut len,
                std::ptr::null_mut(),
                0,
            )
        } == 0
        {
            readings[0] = Some(if level >= 4 {
                Severe
            } else if level >= 2 {
                Elevated
            } else {
                None
            });
        }
    }
    if readings[1].is_none() {
        let cpu = cpu_ticks();
        let idle = cpu
            .zip(monitor.cpu)
            .filter(|((total, idle), (old_total, old_idle))| {
                total > old_total && idle >= old_idle && now - monitor.observed_at <= 30.0
            })
            .map(|((total, idle), (old_total, old_idle))| {
                (idle - old_idle) as f64 / (total - old_total) as f64
            });
        monitor.cpu = cpu;
        let mut load = 0.0;
        if unsafe { libc::getloadavg(&mut load, 1) } == 1 {
            let cpus = unsafe { libc::sysconf(libc::_SC_NPROCESSORS_ONLN) }.max(1) as f64;
            readings[1] = idle.map(|idle| cpu_level(monitor.levels[1], load / cpus, idle));
        }
    }
    // Check the user's data volume and root, without walking files or invoking cleanup.
    for path in [
        std::env::var("HOME").unwrap_or_else(|_| "/".into()),
        "/".into(),
    ] {
        if let Ok(path) = std::ffi::CString::new(path) {
            let mut info = std::mem::MaybeUninit::<libc::statvfs>::uninit();
            if unsafe { libc::statvfs(path.as_ptr(), info.as_mut_ptr()) } == 0 {
                let info = unsafe { info.assume_init() };
                let level = disk_level(
                    monitor.levels[3],
                    info.f_bavail as f64 * info.f_frsize as f64,
                    info.f_blocks as f64 * info.f_frsize as f64,
                );
                readings[3] = Some(readings[3].unwrap_or(None).max(level));
            }
        }
    }
    monitor.observe(readings, now);
    monitor.snapshot()
}

#[cfg(any(target_os = "linux", test))]
fn psi_average(text: &str, stall: &str, window: &str) -> Option<f64> {
    let line = text
        .lines()
        .find(|line| line.split_whitespace().next() == Some(stall))?;
    line.split_whitespace().find_map(|field| {
        let (key, value) = field.split_once('=')?;
        (key == window)
            .then(|| value.parse::<f64>().ok())
            .flatten()
            .filter(|v| v.is_finite() && *v >= 0.0)
    })
}

#[cfg(target_os = "macos")]
#[allow(deprecated)]
fn cpu_ticks() -> Option<(u64, u64)> {
    unsafe extern "C" {
        fn mach_port_deallocate(
            task: libc::mach_port_t,
            name: libc::mach_port_t,
        ) -> libc::kern_return_t;
    }
    let mut info = std::mem::MaybeUninit::<libc::host_cpu_load_info>::uninit();
    let mut count = libc::HOST_CPU_LOAD_INFO_COUNT;
    unsafe {
        let host = libc::mach_host_self();
        let result = libc::host_statistics(
            host,
            libc::HOST_CPU_LOAD_INFO,
            info.as_mut_ptr().cast(),
            &mut count,
        );
        mach_port_deallocate(libc::mach_task_self(), host);
        if result != 0 {
            return Option::None;
        }
        let ticks = info.assume_init().cpu_ticks;
        Some((
            ticks.iter().map(|v| u64::from(*v)).sum(),
            u64::from(ticks[libc::CPU_STATE_IDLE as usize]),
        ))
    }
}

#[cfg(not(target_os = "macos"))]
fn cpu_ticks() -> Option<(u64, u64)> {
    let text = std::fs::read_to_string("/proc/stat").ok()?;
    let values = text
        .lines()
        .next()?
        .split_whitespace()
        .skip(1)
        .take(8)
        .map(str::parse::<u64>)
        .collect::<Result<Vec<_>, _>>()
        .ok()?;
    Some((values.iter().sum(), *values.get(3)? + *values.get(4)?))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn t3_thresholds_require_busy_cpus_and_use_hysteresis() {
        assert_eq!(cpu_level(None, 4.0, 0.5), None);
        assert_eq!(cpu_level(None, 3.0, 0.09), Severe);
        assert_eq!(cpu_level(Severe, 1.21, 0.24), Severe);
        assert_ne!(cpu_level(Severe, 1.19, 0.24), Severe);
        assert_ne!(cpu_level(Severe, 4.0, 0.25), Severe);
        assert_eq!(grade(None, 60.0, 25.0, 60.0), Severe);
        assert_eq!(grade(Severe, 24.0, 25.0, 60.0), Severe);
        assert_ne!(grade(Severe, 23.9, 25.0, 60.0), Severe);
        let gib = 1024_f64.powi(3);
        assert_eq!(disk_level(None, 4.9 * gib, 1000.0 * gib), Severe);
        assert_eq!(disk_level(Severe, 6.0 * gib, 1000.0 * gib), Severe);
        assert_ne!(disk_level(Severe, 6.3 * gib, 1000.0 * gib), Severe);
    }
    #[test]
    fn episodes_confirm_changes_recover_and_ignore_brief_dips() {
        let mut m = Monitor::default();
        let busy = [Some(None), Some(Severe), Some(None), Some(None)];
        let calm = [Some(None); 4];
        for at in [100.0, 105.0, 110.0] {
            m.observe(busy, at);
            assert!(m.active.is_empty());
        }
        m.observe(busy, 115.0);
        assert_eq!(m.active, ["cpu"]);
        m.observe(calm, 120.0);
        m.observe(busy, 125.0);
        assert_eq!(m.since, 115.0);
        for at in [130.0, 135.0, 140.0, 145.0] {
            m.observe(calm, at);
        }
        assert!(m.active.is_empty());
        for at in [150.0, 155.0, 160.0, 165.0] {
            m.observe(busy, at);
        }
        assert_eq!(m.active, ["cpu"]);
        assert_eq!(m.since, 165.0);
    }
    #[test]
    fn unread_samples_expire_and_sleep_does_not_confirm_a_spike() {
        let mut m = Monitor::default();
        let busy = [Some(Severe); 4];
        m.observe(busy, 100.0);
        m.observe(busy, 200.0);
        assert!(m.active.is_empty());
        for at in [205.0, 210.0, 215.0] {
            m.observe(busy, at);
        }
        for i in 1..6 {
            m.observe([Option::None; 4], 215.0 + 5.0 * i as f64);
        }
        assert_eq!(m.active.len(), 4);
        for i in 6..10 {
            m.observe([Option::None; 4], 215.0 + 5.0 * i as f64);
        }
        assert!(m.active.is_empty());
    }
    #[test]
    fn linux_psi_uses_the_requested_stall_and_window() {
        let text =
            "some avg10=12.50 avg60=60.00 total=100\nfull avg10=10.00 avg60=30.00 total=20\n";
        assert_eq!(psi_average(text, "some", "avg60"), Some(60.0));
        assert_eq!(psi_average(text, "full", "avg10"), Some(10.0));
        assert_eq!(psi_average("some avg60=NaN", "some", "avg60"), Option::None);
    }
}
