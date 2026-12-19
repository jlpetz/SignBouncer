use std::sync::atomic::{AtomicU64, Ordering};
use std::{env, fs, io, path::PathBuf};

// Project administration handles the dispatch private key. Stage the helpers and coordinator template compiled
// into the executable, including files copied into a newly created private repository.
const FILES: &[(&str, &[u8])] = include!(concat!(env!("OUT_DIR"), "/project_setup.rs"));
static NEXT_BUNDLE: AtomicU64 = AtomicU64::new(0);

pub struct SetupBundle {
    directory: PathBuf,
    pub script: PathBuf,
}

impl Drop for SetupBundle {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.directory);
    }
}

pub fn prepare() -> io::Result<SetupBundle> {
    let temp = env::temp_dir();
    let directory = loop {
        let id = NEXT_BUNDLE.fetch_add(1, Ordering::Relaxed);
        let folder = temp.join(format!("signbouncer-setup-{}-{id}", std::process::id()));
        match fs::create_dir(&folder) {
            Ok(()) => break folder,
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(error),
        }
    };
    let bundle = SetupBundle {
        script: directory.join("tools/ProjectSetup.ps1"),
        directory,
    };
    for (name, bytes) in FILES {
        let path = bundle.directory.join(name);
        fs::create_dir_all(path.parent().expect("Manifest paths have directories"))?;
        fs::write(path, bytes)?;
    }
    Ok(bundle)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bundles_only_the_explicit_signer_files_and_verifiable_admin_entry_points() {
        let bundle = prepare().unwrap();
        assert!(bundle.script.is_file());
        for required in [
            "tools/SetupGitHub.ps1",
            "tools/QueueCertificate.ps1",
            "tools/Configure-Source.ps1",
            "tools/Initialize-Signer.ps1",
            "tools/WorkerTemplate.ps1",
            "tools/WorkerSettings.ps1",
            "tools/worker-template-history.json",
            "tools/WorkerCompatibility.ps1",
            "template/signer/signbouncer-worker.json",
            "template/signer/.github/workflows/sign.yml",
            "template/signer/LiveSourceRun.ps1",
            "template/signer/SigningConfirmation.ps1",
            "template/signer/SigningAdmission.ps1",
            "template/signer/SigningRounds.ps1",
            "template/signer/Test-SigningCard.ps1",
            "template/signer/signing-policy.json",
        ] {
            assert!(bundle.directory.join(required).is_file(), "{required}");
        }
        for (name, _) in FILES {
            let permitted = name.ends_with(".ps1")
                || matches!(
                    *name,
                    "tools/worker-template-history.json"
                        | "template/signer/signbouncer-worker.json"
                        | "template/signer/.github/workflows/sign.yml"
                        | "template/signer/README.md"
                        | "template/signer/signing-projects.json"
                        | "template/signer/signing-policy.json"
                        | "template/signer/signing-host.json"
                );
            assert!(permitted, "unexpected embedded data file {name}");
        }
        let directory = bundle.directory.clone();
        drop(bundle);
        assert!(!directory.exists());
    }
}
