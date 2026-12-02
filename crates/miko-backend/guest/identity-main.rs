//! Rooted guest entry point for the existing Android ID implementation.
#![allow(dead_code)]

mod rpc {
    pub struct AndroidIdSet {
        pub android_id: String,
    }
    pub struct AndroidIdSetResult {
        pub android_id: String,
        pub apps: u32,
    }
    pub struct Error {
        pub message: String,
    }
    impl Error {
        pub fn usage(message: impl Into<String>) -> Self {
            Self {
                message: message.into(),
            }
        }
        pub fn failed(message: impl Into<String>) -> Self {
            Self {
                message: message.into(),
            }
        }
        pub fn unsupported(message: impl Into<String>) -> Self {
            Self {
                message: message.into(),
            }
        }
    }
}
mod netem {
    use std::io::Write;
    use std::process::Command;
    pub struct Output {
        pub status: i32,
        pub stdout: String,
        pub stderr: String,
    }
    pub trait Run {
        fn run(&self, program: &str, args: &[&str]) -> std::io::Result<Output>;
        fn read_file(&self, path: &str) -> std::io::Result<Vec<u8>> {
            let data = std::fs::read(path)?;
            if path.ends_with("/settings_ssaid.xml")
                && !data.starts_with(b"ABX")
                && !data.starts_with(b"<?xml")
            {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "invalid Android ID table",
                ));
            }
            Ok(data)
        }
        fn write_file(&self, path: &str, contents: &[u8]) -> std::io::Result<()> {
            let mut file = std::fs::File::create(path)?;
            file.write_all(contents)?;
            file.sync_all()
        }
        fn remove_file(&self, path: &str) -> std::io::Result<()> {
            std::fs::remove_file(path)
        }
    }
    pub struct System;
    impl Run for System {
        fn run(&self, program: &str, args: &[&str]) -> std::io::Result<Output> {
            let out = Command::new(program).args(args).output()?;
            Ok(Output {
                status: out.status.code().unwrap_or(-1),
                stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
                stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
            })
        }
    }
}
#[path = "identity.rs"]
mod identity;

fn main() {
    let id = std::env::args().nth(1).unwrap_or_default();
    match identity::set(&netem::System, &rpc::AndroidIdSet { android_id: id }) {
        Ok(result) => println!("{} {}", result.android_id, result.apps),
        Err(error) => {
            eprintln!("{}", error.message);
            std::process::exit(1);
        }
    }
}
