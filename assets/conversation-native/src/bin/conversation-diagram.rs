use conversation_diagrams::{graphviz, mermaid};
use std::io::{self, Read, Write};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut input = String::new();
    io::stdin().read_to_string(&mut input)?;
    let svg = match std::env::args().nth(1).as_deref() {
        Some("graphviz") => graphviz(&input)?,
        Some("mermaid") => mermaid(&input)?.into_bytes(),
        _ => return Err("Expected graphviz or mermaid".into()),
    };
    io::stdout().write_all(&svg)?;
    Ok(())
}
