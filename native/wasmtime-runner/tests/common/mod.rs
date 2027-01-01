use std::process::Command;

pub fn runner() -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_mn-wasmtime-runner"));
    command.env_clear();
    // Keep instrumented child profiles in the suite's temporary directory.
    if let Some(profile) = std::env::var_os("LLVM_PROFILE_FILE") {
        command.env("LLVM_PROFILE_FILE", profile);
    }
    command
}
