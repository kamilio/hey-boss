use clap::Parser;
use std::net::SocketAddr;

#[derive(Parser)]
#[command(
    about = "Forward browser WebSocket packets to a standard WireGuard router. Put TLS in front of this listener."
)]
struct Args {
    #[arg(long, default_value = "127.0.0.1:8787")]
    listen: SocketAddr,
    /// Fixed WireGuard endpoint. Browsers cannot choose a different UDP target.
    #[arg(long)]
    router_endpoint: SocketAddr,
    /// Exact website origin allowed to connect, e.g. https://app.example.com.
    #[arg(long)]
    origin: String,
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let args = Args::parse();
    let listener = tokio::net::TcpListener::bind(args.listen).await?;
    eprintln!("WireGuard bridge listening on {}", listener.local_addr()?);
    tokio::select! {
        result = hey_tunnel::bridge::serve(listener, args.router_endpoint, args.origin) => result,
        result = tokio::signal::ctrl_c() => Ok(result?),
    }
}
