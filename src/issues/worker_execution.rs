//! Project-wide Codex execution choices. Empty values inherit the local harness configuration.
use super::{Error, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::process::Command;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct ExecutionSettings {
    pub model: String,
    pub reasoning: String,
    /// Read old saved settings without restoring a configurable approval mode.
    #[serde(skip_serializing, deserialize_with = "automatic_permissions")]
    pub permissions: String,
}

fn automatic_permissions<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> std::result::Result<String, D::Error> {
    let _ = serde::de::IgnoredAny::deserialize(deserializer)?;
    Ok("auto".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn auto_policy_is_unconditional_for_launch_and_resume() {
        for legacy in ["", "auto", "yolo"] {
            let execution: ExecutionSettings =
                serde_json::from_value(json!({"permissions":legacy})).unwrap();
            assert_eq!(execution.permissions, "auto");
            assert!(
                serde_json::to_value(&execution)
                    .unwrap()
                    .get("permissions")
                    .is_none()
            );
            let mut command = Command::new("codex");
            execution.apply(&mut command, &json!({"labels":["YOLO"]}));
            assert!(
                command
                    .get_args()
                    .any(|v| v == "approvals_reviewer=\"auto_review\"")
            );
            let params = execution.thread(json!({}), &json!({"labels":["YOLO"]}));
            assert_eq!(params["approvalPolicy"], "on-request");
            assert_eq!(params["approvalsReviewer"], "auto_review");
            assert_eq!(params["sandbox"], "workspace-write");
        }
    }
}

impl Default for ExecutionSettings {
    fn default() -> Self {
        Self {
            model: String::new(),
            reasoning: String::new(),
            permissions: "auto".into(),
        }
    }
}

impl ExecutionSettings {
    pub fn validate(&self) -> Result<()> {
        if self.model.len() > 512
            || self.model.starts_with('-')
            || self
                .model
                .chars()
                .any(|c| c.is_whitespace() || c.is_control())
        {
            return Err(Error::invalid(
                "Use a model ID without spaces, or leave it empty to inherit",
            ));
        }
        if ![
            "", "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra",
        ]
        .contains(&self.reasoning.as_str())
        {
            return Err(Error::invalid(
                "Choose a supported reasoning level, or inherit",
            ));
        }
        Ok(())
    }

    pub(crate) fn apply(&self, command: &mut Command, _issue: &Value) {
        crate::codex_permissions::apply(command);
        for (key, value) in [
            ("model", &self.model),
            ("model_reasoning_effort", &self.reasoning),
        ] {
            if !value.is_empty() {
                command
                    .arg("-c")
                    .arg(format!("{key}={}", serde_json::to_string(value).unwrap()));
            }
        }
    }

    pub(crate) fn thread(&self, mut params: Value, _issue: &Value) -> Value {
        params = crate::codex_permissions::thread(params);
        if !self.model.is_empty() {
            params["model"] = self.model.clone().into();
        }
        params
    }

    pub(crate) fn turn(&self, mut params: Value) -> Value {
        if !self.model.is_empty() {
            params["model"] = self.model.clone().into();
        }
        if !self.reasoning.is_empty() {
            params["effort"] = self.reasoning.clone().into();
        }
        params
    }
}
