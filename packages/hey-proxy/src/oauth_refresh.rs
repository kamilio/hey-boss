//! Avoid rotating single-use credentials during short macOS maintenance wakes.

pub(crate) async fn ready() -> bool {
    #[cfg(target_os = "macos")]
    {
        tokio::time::timeout(std::time::Duration::from_secs(2), async {
            let mut state = String::new();
            for kind in ["systemstate", "assertions", "batt"] {
                let output = tokio::process::Command::new("/usr/bin/pmset")
                    .args(["-g", kind])
                    .kill_on_drop(true)
                    .output()
                    .await;
                let Ok(output) = output else {
                    return false;
                };
                if !output.status.success() {
                    return false;
                }
                state.push_str(&String::from_utf8_lossy(&output.stdout));
                state.push('\n');
                if ready_to_refresh(&state) {
                    return true;
                }
            }
            false
        })
        .await
        .unwrap_or(false)
    }
    #[cfg(not(target_os = "macos"))]
    {
        true
    }
}

#[cfg(any(target_os = "macos", test))]
fn ready_to_refresh(state: &str) -> bool {
    // Headless hosts use caffeinate -s; that assertion only prevents sleep on AC power.
    let sleep_prevented = state
        .lines()
        .any(|line| line.trim() == "Now drawing from 'AC Power'")
        && state
            .lines()
            .any(|line| line.split_whitespace().eq(["PreventSystemSleep", "1"]));
    state.lines().any(|line| {
        let Some(capabilities) = line.trim().strip_prefix("Current System Capabilities are:")
        else {
            return false;
        };
        let mut words = capabilities.split_whitespace();
        (sleep_prevented || words.clone().any(|word| word == "Graphics"))
            && words.any(|word| word == "Network")
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn maintenance_wakes_and_unknown_power_states_defer_refresh() {
        for state in [
            "Current System Capabilities are: CPU Network\nCurrent Power State: 2\n",
            "Current System Capabilities are: CPU Graphics Audio\n",
            "Current System Capabilities are: CPU\nGraphics Network\n",
            "Graphics Network",
            "Current System Capabilities are: NoGraphics NoNetwork",
            "Current System Capabilities are: CPU Network\nPreventSystemSleep 0\nNow drawing from 'AC Power'\n",
            "Current System Capabilities are: CPU\nPreventSystemSleep 1\nNow drawing from 'AC Power'\n",
            "Current System Capabilities are: CPU Network\nPreventSystemSleep 1\nNow drawing from 'Battery Power'\n",
            "Current System Capabilities are: CPU Network\nPreventSystemSleep 1\n",
            "PreventSystemSleep 1\nNow drawing from 'AC Power'\n",
            "",
        ] {
            assert!(!ready_to_refresh(state), "{state}");
        }
        assert!(ready_to_refresh(
            "Current System Capabilities are: CPU Graphics Audio Network \nCurrent Power State: 4\n"
        ));
        assert!(ready_to_refresh(
            "Current System Capabilities are: CPU Network\nCurrent Power State: 4\nAssertion status system-wide:\n   PreventSystemSleep             1\nNow drawing from 'AC Power'\n"
        ));
    }
}
