use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::Path,
    process::Command,
};

#[test]
fn homebrew_symlinks_find_the_companion_and_preserve_arguments() {
    let dir = tempfile::tempdir_in(env!("CARGO_MANIFEST_DIR")).unwrap();
    let root = dir.path();
    for directory in ["libexec/bin", "bin", "path", "fallback"] {
        fs::create_dir_all(root.join(directory)).unwrap();
    }
    fs::copy(
        env!("CARGO_BIN_EXE_hey-boss"),
        root.join("libexec/bin/hey-boss"),
    )
    .unwrap();
    symlink("../libexec/bin/hey-boss", root.join("bin/hey-boss")).unwrap();
    symlink("../bin/hey-boss", root.join("path/hey-boss")).unwrap();
    let companion = root.join("libexec/bin/hey-airplay");
    fs::write(&companion, "#!/bin/sh\nprintf '%s\\n' \"$@\"\n").unwrap();
    fs::set_permissions(&companion, fs::Permissions::from_mode(0o700)).unwrap();
    assert_forwarded(&root.join("path/hey-boss"), "/usr/bin:/bin");

    // Standalone installations can still find the companion on PATH.
    fs::rename(companion, root.join("fallback/hey-airplay")).unwrap();
    assert_forwarded(
        &root.join("path/hey-boss"),
        root.join("fallback").to_str().unwrap(),
    );
}

fn assert_forwarded(binary: &Path, path: &str) {
    for prefix in [&["chat", "airplay"][..], &["airplay"][..]] {
        let output = Command::new(binary)
            .args(prefix)
            .args(["on", "Living Room TV", "--thread", "thread-id"])
            .env("PATH", path)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert_eq!(output.stdout, b"on\nLiving Room TV\n--thread\nthread-id\n");
        let help = Command::new(binary)
            .args(prefix)
            .arg("--help")
            .env("PATH", path)
            .output()
            .unwrap();
        assert!(help.status.success());
        assert_eq!(help.stdout, b"--help\n");
    }
}

#[test]
fn airplay_help_is_nested_under_chat() {
    for (args, visible) in [(&["--help"][..], false), (&["chat", "--help"][..], true)] {
        let output = Command::new(env!("CARGO_BIN_EXE_hey-boss"))
            .args(args)
            .output()
            .unwrap();
        assert!(output.status.success());
        assert_eq!(
            String::from_utf8(output.stdout)
                .unwrap()
                .contains("  airplay "),
            visible
        );
    }
}
