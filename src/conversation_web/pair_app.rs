use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};

pub(super) fn now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}

pub(super) fn fingerprint(pem: &str) -> io::Result<String> {
    let leaf = pem
        .split_once("-----BEGIN CERTIFICATE-----")
        .and_then(|(_, rest)| rest.split_once("-----END CERTIFICATE-----"))
        .map(|(leaf, _)| leaf.split_whitespace().collect::<String>())
        .ok_or_else(|| io::Error::other("Missing HTTPS leaf certificate"))?;
    let der = STANDARD
        .decode(leaf)
        .map_err(|_| io::Error::other("Invalid HTTPS leaf certificate"))?;
    if der.is_empty() {
        return Err(io::Error::other("Empty HTTPS leaf certificate"));
    }
    Ok(format!("{:x}", Sha256::digest(der)))
}

pub(super) fn page(req: Request) -> io::Result<()> {
    let html = include_str!("pair_app.html").replace(
        "/* SHARED_THEME */",
        include_str!("../issues/web/components.css"),
    );
    let script = html
        .split_once("<script>")
        .unwrap()
        .1
        .split_once("</script>")
        .unwrap()
        .0;
    let script_hash = STANDARD.encode(Sha256::digest(script.as_bytes()));
    req.respond(Response::from_string(html)
        .with_header(header("Content-Type", "text/html; charset=utf-8"))
        .with_header(header("Cache-Control", "no-store"))
        .with_header(header("Referrer-Policy", "no-referrer"))
        .with_header(header("X-Content-Type-Options", "nosniff"))
        .with_header(header("Content-Security-Policy", &format!("default-src 'none'; script-src 'sha256-{script_hash}'; style-src 'unsafe-inline'; img-src data:; connect-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"))))
}

pub(super) fn exchange(
    mut req: Request,
    host: &str,
    enrollment: &enrollment::Enrollment,
    enroll: impl FnOnce(&str) -> io::Result<Value>,
) -> io::Result<()> {
    let field = |name: &'static str| {
        let mut values = req.headers().iter().filter(|h| h.field.equiv(name));
        let value = values.next().map(|h| h.value.as_str()).unwrap_or("");
        if values.next().is_some() { "" } else { value }
    };
    if field("Host") != host
        || field("Origin") != format!("https://{host}")
        || !req
            .remote_addr()
            .is_some_and(|peer| private_peer(peer.ip()))
    {
        return reply(req, 403, "text/plain", vec![], None, None);
    }
    if !enrollment.app_attempt(now())? {
        return reply(
            req,
            429,
            "text/plain",
            b"Wait one minute before trying again.".to_vec(),
            None,
            None,
        );
    }
    if !field("Content-Type")
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .eq_ignore_ascii_case("application/json")
    {
        return reply(req, 415, "text/plain", vec![], None, None);
    }
    if req.body_length().is_none_or(|n| n > 4096) {
        return reply(req, 413, "text/plain", vec![], None, None);
    }
    let mut body = Vec::new();
    req.as_reader().take(4097).read_to_end(&mut body)?;
    if body.len() > 4096 {
        return reply(req, 413, "text/plain", vec![], None, None);
    }
    #[derive(serde::Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Exchange {
        code: String,
        public_key: String,
    }
    let Ok(input) = serde_json::from_slice::<Exchange>(&body) else {
        return reply(req, 400, "text/plain", vec![], None, None);
    };
    if enrollment::valid_key(&input.public_key).is_err() {
        return reply(req, 400, "text/plain", vec![], None, None);
    }
    if !enrollment.consume_app_code(&input.code, now())? {
        return reply(req, 403, "text/plain", vec![], None, None);
    }
    // The code stays consumed even if the router fails or the response is lost.
    match enroll(&input.public_key)
        .and_then(|profile| serde_json::to_vec(&profile).map_err(io::Error::other))
    {
        Ok(profile) if profile.len() <= 65536 => {
            reply(req, 200, "application/json", profile, None, None)
        }
        _ => reply(
            req,
            503,
            "text/plain",
            b"Pairing failed. Run hey-boss chat web --pair-app for a fresh code and try again."
                .to_vec(),
            None,
            None,
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fingerprint_uses_first_leaf_der_not_chain_or_pem() {
        let pem = "-----BEGIN CERTIFICATE-----\nYWJj\n-----END CERTIFICATE-----\n-----BEGIN CERTIFICATE-----\nZGVm\n-----END CERTIFICATE-----";
        assert_eq!(
            fingerprint(pem).unwrap(),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        assert!(fingerprint("missing").is_err());
        assert!(fingerprint("-----BEGIN CERTIFICATE-----\n!\n-----END CERTIFICATE-----").is_err());
    }
}
