use super::*;

pub(super) fn sessions() -> Result<Value> {
    crate::fleet::call(&json!({"kind":"browser","action":"list"}))
}
pub(super) fn request(bytes: &[u8]) -> Result<Value> {
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct BrowserRequest {
        host: String,
        path: String,
        method: String,
        #[serde(default)]
        body: Value,
        #[serde(default)]
        controller: String,
    }
    let request: BrowserRequest = serde_json::from_slice(bytes)?;
    crate::fleet::call(
        &json!({"kind":"browser","host":request.host,"path":request.path,"method":request.method,"body":request.body,"controller":request.controller}),
    )
}
