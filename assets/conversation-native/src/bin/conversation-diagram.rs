use conversation_diagrams::{DrawingStyle, graphviz_with_style, mermaid_with_style, parse_style};
use std::io::{self, Read, Write};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args().skip(1);
    let kind = args.next();
    let style = match args.next().as_deref() {
        None | Some("classic") => DrawingStyle::default(),
        Some("sketch") => DrawingStyle::sketch(),
        Some(json) => parse_style(json)?,
    };
    let mut input = String::new();
    io::stdin().read_to_string(&mut input)?;
    let svg = match kind.as_deref() {
        Some("graphviz") => graphviz_with_style(&input, &style)?,
        Some("mermaid") => mermaid_with_style(&input, &style)?.into_bytes(),
        _ => return Err("Expected graphviz or mermaid".into()),
    };
    io::stdout().write_all(&svg)?;
    Ok(())
}
