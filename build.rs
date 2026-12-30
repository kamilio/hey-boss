use std::{fs, path::Path};

fn collect(root: &Path, path: &Path, files: &mut Vec<String>) {
    if path.is_dir() {
        for entry in fs::read_dir(path).expect("read build sources") {
            collect(root, &entry.expect("source entry").path(), files);
        }
    } else if path.is_file() {
        files.push(path.strip_prefix(root).unwrap().to_string_lossy().into());
    }
}

fn main() {
    let root = std::env::var("CARGO_MANIFEST_DIR").unwrap();
    let root = Path::new(&root);
    let mut files = Vec::new();
    for name in [
        "Cargo.toml",
        "Cargo.lock",
        "build.rs",
        "src",
        "skills/hey-boss",
        "packages/hey-gh",
        "packages/hey-boss-http",
        "packages/hey-boss-sync",
        "packages/hey-boss-secrets",
        "packages/hey-proxy",
        "packages/hey-airplay",
        "packages/hey-code/rust",
        "packages/hey-model",
        "packages/hey-browser-lab/src",
        "packages/hey-browser-lab/rust",
        "packages/hey-browser-lab/skills",
        "packages/hey-browser-lab/Cargo.toml",
        "packages/hey-browser-lab/package.json",
        "packages/hey-browser-lab/bun.lock",
        "tools/upgrade_hey_boss.py",
        "tools/drain_github_issues.py",
        "hey_boss_daemon.swift",
        "packages/hey-talk/Sources/TalkCore",
        "package_hey_boss.swift",
        "setup_hey_boss.swift",
        "assets",
    ] {
        println!("cargo:rerun-if-changed={name}");
        collect(root, &root.join(name), &mut files);
    }
    files.sort();
    let mut hash = 0xcbf29ce484222325u64;
    for name in files {
        for byte in name
            .bytes()
            .chain([0])
            .chain(fs::read(root.join(&name)).unwrap())
            .chain([0])
        {
            hash = (hash ^ u64::from(byte)).wrapping_mul(0x100000001b3);
        }
    }
    println!("cargo:rustc-env=HEY_BOSS_BUILD_ID={hash:016x}");
}
