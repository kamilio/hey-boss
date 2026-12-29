// Compiled inside the pinned tvpipe source by airplay_receiver_checks.sh, so its
// test-only receiver stays upstream. The sender is our unmodified CLI process.
use crate::airplay::fake_mirror::{Behaviour, FakeMirror};
use crate::media::h264::{AvcConfig, avcc_nals};
use std::{
    fs,
    path::PathBuf,
    process::{Child, Command, Output, Stdio},
    thread,
    time::{Duration, Instant},
};

struct Fixture {
    home: PathBuf,
    advertisement: Child,
    name: String,
}

impl Fixture {
    fn start(receiver: &FakeMirror) -> Self {
        let home = PathBuf::from(std::env::var_os("AIRPLAY_TEST_ROOT").unwrap());
        fs::create_dir_all(&home).unwrap();
        let name = format!("AirPlay Test {}", std::process::id());
        let advertisement = Command::new("dns-sd")
            .args([
                "-P",
                &name,
                "_airplay._tcp",
                "local",
                &receiver.addr.port().to_string(),
                &format!("airplay-test-{}.local", std::process::id()),
                "127.0.0.1",
                "deviceid=AA:BB:CC:00:00:0A",
                "features=0x80",
                "srcvers=220.68",
            ])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        Self {
            home,
            advertisement,
            name,
        }
    }

    fn output(&self, args: &[&str]) -> Output {
        Command::new(std::env::var_os("AIRPLAY_TEST_BIN").unwrap())
            .args(args)
            .env("HOME", &self.home)
            .env("HEY_BOSS_CHAT_ID", "this-thread")
            .output()
            .unwrap()
    }

    fn run(&self, args: &[&str]) -> String {
        let output = self.output(args);
        assert!(
            output.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8(output.stdout).unwrap()
    }

    fn show(&self, color: &str) {
        let path = self.home.join("image.svg");
        fs::write(&path, format!("<svg xmlns='http://www.w3.org/2000/svg' width='1920' height='1080'><rect width='1920' height='1080' fill='{color}'/></svg>")).unwrap();
        assert!(
            self.run(&["show", path.to_str().unwrap()])
                .contains("\"projecting\": true")
        );
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = self.output(&["shutdown"]);
        let _ = self.advertisement.kill();
        let _ = self.advertisement.wait();
    }
}

fn wait_for(label: &str, mut ready: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(20);
    while !ready() {
        assert!(Instant::now() < deadline, "Timed out waiting for {label}");
        thread::sleep(Duration::from_millis(50));
    }
}

fn frames(receiver: &FakeMirror) -> usize {
    receiver
        .rec()
        .video
        .iter()
        .filter(|packet| packet.kind == 0)
        .count()
}

fn decoded_color(receiver: &FakeMirror, fixture: &Fixture) -> [u8; 3] {
    let mut stream = Vec::new();
    let mut length_size = 4;
    for packet in &receiver.rec().video {
        let nals = if packet.kind == 1 {
            let config = AvcConfig::parse(&packet.payload).unwrap();
            length_size = usize::from(config.length_size);
            config.sps.into_iter().chain(config.pps).collect::<Vec<_>>()
        } else if packet.kind == 0 {
            avcc_nals(&packet.payload, length_size)
                .map(|nal| nal.unwrap().to_vec())
                .collect()
        } else {
            continue;
        };
        for nal in nals {
            stream.extend_from_slice(&[0, 0, 0, 1]);
            stream.extend(nal);
        }
    }
    let path = fixture.home.join("received.h264");
    fs::write(&path, stream).unwrap();
    let result = Command::new("ffmpeg")
        .args([
            "-nostdin",
            "-v",
            "error",
            "-i",
            path.to_str().unwrap(),
            "-vf",
            "scale=1:1",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgb24",
            "pipe:1",
        ])
        .output()
        .unwrap();
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    result.stdout[result.stdout.len() - 3..].try_into().unwrap()
}

#[test]
fn cli_discovers_streams_updates_hides_and_disconnects() {
    // This exercises legacy raw authentication and encrypted mirroring without
    // FairPlay. HAP authentication is covered separately by upstream's SRP tests.
    let receiver = FakeMirror::start(Behaviour {
        legacy: Some(([0; 16], [0; 16])),
        legacy_no_fairplay: true,
        raw_pairing: Some([7; 32]),
        nack_after: None,
        ..Behaviour::default()
    });
    let fixture = Fixture::start(&receiver);
    assert!(fixture.run(&["status"]).contains("\"enabled\": false"));
    wait_for("Bonjour registration", || {
        fixture.run(&["discover"]).contains(&fixture.name)
    });
    assert!(!fixture.output(&["pair", "AirPlay Test"]).status.success());
    assert!(
        receiver.rec().requests.is_empty(),
        "partial names must not trigger pairing"
    );
    fixture.run(&["on", &fixture.name]);
    assert!(
        receiver.rec().requests.is_empty(),
        "enabling must not start mirroring"
    );
    let native = Command::new(std::env::var_os("AIRPLAY_NATIVE_TEST_BIN").unwrap())
        .args(["--exact", "airplay_child", "--nocapture"])
        .env("AIRPLAY_TEST_ROOT", &fixture.home)
        .env("AIRPLAY_TEST_MODE", "on")
        .env("HEY_BOSS_CHAT_ID", "this-thread")
        .env(
            "HEY_BOSS_CLI_PATH",
            std::env::var_os("AIRPLAY_BOSS_CLI").unwrap(),
        )
        .output()
        .unwrap();
    assert!(
        native.status.success(),
        "show_media: {} {}",
        String::from_utf8_lossy(&native.stdout),
        String::from_utf8_lossy(&native.stderr)
    );
    wait_for("show_media frames", || frames(&receiver) >= 3);
    assert!(
        decoded_color(&receiver, &fixture)
            .iter()
            .all(|&channel| channel > 245)
    );
    fixture.show("red");
    let before = frames(&receiver);
    wait_for("red frames", || frames(&receiver) >= before + 4);
    let red = decoded_color(&receiver, &fixture);
    assert!(red[0] > 220 && red[1] < 30 && red[2] < 30, "{red:?}");
    let setups = receiver.rec().setup_bodies.len();
    fixture.show("blue");
    let before = frames(&receiver);
    wait_for("blue frames", || frames(&receiver) >= before + 4);
    let blue = decoded_color(&receiver, &fixture);
    assert!(blue[2] > 220 && blue[0] < 30 && blue[1] < 30, "{blue:?}");
    assert_eq!(
        receiver.rec().setup_bodies.len(),
        setups,
        "updates reuse the connection"
    );
    fixture.run(&[
        "show",
        fixture.home.join("image.svg").to_str().unwrap(),
        "--thread",
        "disabled",
    ]);
    assert_eq!(receiver.rec().setup_bodies.len(), setups);
    let before_hold = frames(&receiver);
    eprintln!("Holding the second image for 60 seconds");
    thread::sleep(Duration::from_secs(60));
    eprintln!(
        "Received {} frames during the hold",
        frames(&receiver) - before_hold
    );
    assert!(
        frames(&receiver) >= before_hold + 90,
        "still images must keep flowing: {} frames in 60s; {}",
        frames(&receiver) - before_hold,
        fixture.run(&["status"])
    );
    assert!(fixture.run(&["status"]).contains("\"projecting\": true"));
    receiver.vanish();
    receiver.set_refusing(true);
    wait_for("receiver loss", || {
        fixture.run(&["status"]).contains("\"projecting\": false")
    });
    assert!(
        !fixture
            .output(&["show", fixture.home.join("image.svg").to_str().unwrap()])
            .status
            .success(),
        "an unavailable receiver must not report a successful update"
    );
    receiver.set_refusing(false);
    fixture.show("blue");
    wait_for("reconnected video", || {
        receiver
            .rec()
            .video
            .iter()
            .any(|packet| packet.kind == 0 && packet.session > 0)
    });
    fixture.run(&["hide"]);
    wait_for("TEARDOWN", || receiver.rec().teardown);
    let stopped = frames(&receiver);
    thread::sleep(Duration::from_secs(1));
    assert_eq!(frames(&receiver), stopped, "hide stops video");
    fixture.show("green");
    wait_for("new session", || receiver.rec().setup_bodies.len() > setups);
    fixture.run(&["shutdown"]);
    let status = fixture.run(&["status"]);
    assert!(status.contains("\"enabled\": true") && status.contains("\"projecting\": false"));
    let stopped = frames(&receiver);
    thread::sleep(Duration::from_secs(1));
    assert_eq!(
        frames(&receiver),
        stopped,
        "service restart must not replay an image"
    );
    fixture.show("blue");
    let pending = fixture.home.join(".hey-boss/airplay/threads.json.new");
    fs::create_dir(&pending).unwrap();
    let failure = fixture.output(&["off"]);
    assert!(!failure.status.success());
    assert!(String::from_utf8_lossy(&failure.stderr).contains("Projection stopped"));
    assert!(fixture.run(&["status"]).contains("\"projecting\": false"));
    let stopped = frames(&receiver);
    thread::sleep(Duration::from_secs(1));
    assert_eq!(
        frames(&receiver),
        stopped,
        "failed config writes must not keep video running"
    );
    fs::remove_dir(pending).unwrap();
    fixture.run(&["off"]);
    assert!(fixture.run(&["status"]).contains("\"enabled\": false"));
}
