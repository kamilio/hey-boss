use clap::Parser;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, pem::PemObject};
use std::{net::SocketAddr, path::PathBuf, sync::Arc};

#[derive(Parser)]
#[command(
    about = "Forward browser WireGuard packets over WSS to a fixed router. Without TLS, only loopback listeners are allowed."
)]
struct Args {
    #[arg(long, default_value = "127.0.0.1:8787")]
    listen: SocketAddr,
    /// Fixed WireGuard endpoint. Browsers cannot choose a different UDP target.
    #[arg(long)]
    router_endpoint: String,
    /// Exact website origin allowed to connect, e.g. https://app.example.com.
    #[arg(long)]
    origin: String,
    /// PEM certificate chain for a standalone WSS listener.
    #[arg(long, requires = "tls_key")]
    tls_cert: Option<PathBuf>,
    /// PEM private key; paired with --tls-cert.
    #[arg(long, requires = "tls_cert")]
    tls_key: Option<PathBuf>,
    /// Use the reverse proxy's per-client limits. Requires a loopback listener.
    #[arg(long)]
    proxy_limits: bool,
    /// Collect bounded JSON connection logs here (also emitted to stderr).
    #[arg(long)]
    log_directory: Option<PathBuf>,
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let args = Args::parse();
    if let Some(directory) = &args.log_directory {
        hey_tunnel::logging::init(directory)?;
    }
    let origin: tokio_tungstenite::tungstenite::http::Uri = args.origin.parse()?;
    let local_origin = matches!(origin.host(), Some("localhost" | "127.0.0.1" | "[::1]"));
    if origin.authority().is_none()
        || origin.authority().is_some_and(|a| a.as_str().contains('@'))
        || origin.path_and_query().is_some_and(|p| p.as_str() != "/")
        || !(origin.scheme_str() == Some("https")
            || origin.scheme_str() == Some("http") && local_origin)
        || args.origin.ends_with('/')
    {
        return Err("Origin must be an exact HTTPS website origin without a path; HTTP is allowed only for localhost".into());
    }
    let tls = if let (Some(cert), Some(key)) = (args.tls_cert, args.tls_key) {
        let certificates = CertificateDer::pem_file_iter(cert)?.collect::<Result<Vec<_>, _>>()?;
        let key = PrivateKeyDer::from_pem_file(key)?;
        let config = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()?
        .with_no_client_auth()
        .with_single_cert(certificates, key)?;
        Some(Arc::new(config))
    } else {
        if !args.listen.ip().is_loopback() {
            return Err("Public listeners require --tls-cert and --tls-key".into());
        }
        None
    };
    let listener = tokio::net::TcpListener::bind(args.listen).await?;
    eprintln!("WireGuard bridge listening on {}", listener.local_addr()?);
    tokio::select! {
        result = hey_tunnel::bridge::serve(listener, args.router_endpoint, args.origin, tls, args.proxy_limits) => result,
        result = tokio::signal::ctrl_c() => Ok(result?),
    }
}
