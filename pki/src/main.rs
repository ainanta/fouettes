use std::path::PathBuf;
use std::process::ExitCode;
use std::str::FromStr;

use clap::{Parser, Subcommand};
use fouettes_pki::{initialize_ca, issue_certificate, revoke_certificate, KeyClass};

#[derive(Parser)]
#[command(name = "fouettes-ca", about = "Manage the Fouettes enrollment CA")]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Create a CA and an empty static revocation list.
    InitCa {
        #[arg(long)]
        out_dir: PathBuf,
    },
    /// Issue an M0 operations or development certificate.
    Issue {
        #[arg(long)]
        ca_cert: PathBuf,
        #[arg(long)]
        ca_key: PathBuf,
        #[arg(long)]
        identity: String,
        #[arg(long)]
        key_class: String,
        #[arg(long)]
        node_class: String,
        #[arg(long)]
        out_dir: PathBuf,
    },
    /// Add a certificate serial to the static revocation list.
    Revoke {
        #[arg(long)]
        certificate: PathBuf,
        #[arg(long)]
        revocations: PathBuf,
    },
}

fn run(cli: Cli) -> Result<(), fouettes_pki::PkiError> {
    match cli.command {
        Command::InitCa { out_dir } => initialize_ca(&out_dir),
        Command::Issue {
            ca_cert,
            ca_key,
            identity,
            key_class,
            node_class,
            out_dir,
        } => issue_certificate(
            &ca_cert,
            &ca_key,
            &identity,
            KeyClass::from_str(&key_class)?,
            &node_class,
            &out_dir,
        ),
        Command::Revoke {
            certificate,
            revocations,
        } => {
            let serial = revoke_certificate(&certificate, &revocations)?;
            println!("revoked serial: {serial}");
            Ok(())
        }
    }
}

fn main() -> ExitCode {
    match run(Cli::parse()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("error: {error}");
            ExitCode::FAILURE
        }
    }
}
