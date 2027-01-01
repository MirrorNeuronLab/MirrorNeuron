//! Exercise the host binary before any guest has access to the run service.
use std::{
    fs,
    io::ErrorKind,
    os::unix::net::UnixListener,
    path::PathBuf,
    process::{self, Command},
};

struct Fixture(PathBuf);

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[test]
fn invalid_components_never_open_the_broker_or_modify_job_files() {
    let root = std::env::temp_dir().join(format!("mn-wasm-{}", process::id()));
    fs::create_dir(&root).unwrap();
    let fixture = Fixture(root);
    let job = fixture.0.join("private job");
    fs::create_dir(&job).unwrap();
    let input = job.join("input");
    fs::write(&input, b"keep").unwrap();
    let socket = fixture.0.join("broker");
    let broker = UnixListener::bind(&socket).unwrap();
    broker.set_nonblocking(true).unwrap();

    for (kind, bytes) in [
        ("empty", &b""[..]),
        ("core module", &b"\0asm\x01\0\0\0"[..]),
        ("truncated component", &b"\0asm\x0d\0\x01\0\x01\x05\x00"[..]),
    ] {
        let component = fixture.0.join("worker.wasm");
        fs::write(&component, bytes).unwrap();
        let output = Command::new(env!("CARGO_BIN_EXE_mn-wasmtime-runner"))
            .env_clear()
            .args([&component, &job, &socket])
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(1), "{kind}");
        assert!(output.stdout.is_empty(), "{kind}");
        assert!(!output.stderr.is_empty(), "{kind}");
        assert_eq!(
            broker.accept().unwrap_err().kind(),
            ErrorKind::WouldBlock,
            "{kind}"
        );
        assert_eq!(fs::read_dir(&job).unwrap().count(), 1, "{kind}");
        assert_eq!(fs::read(&input).unwrap(), b"keep", "{kind}");
    }
}
