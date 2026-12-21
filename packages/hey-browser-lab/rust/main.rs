use clap::Parser;
#[derive(Parser)]
#[command(
    name = "browser-lab",
    version,
    about = "Standalone browser services and Playwright sessions"
)]
struct Cli {
    #[command(flatten)]
    options: browser_lab::Options,
}
fn main() {
    if let Err(error) = browser_lab::run(&Cli::parse().options) {
        eprintln!("browser-lab: {error}");
        std::process::exit(1);
    }
}
