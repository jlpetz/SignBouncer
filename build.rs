use std::{
    env, fs,
    path::{Path, PathBuf},
};

fn embed_project_setup(out: &Path) {
    // Only these reviewed resources are distributed; local credentials and untracked files never enter the GUI.
    let files = [
        "tools/ProjectSetup.ps1",
        "tools/QueueCertificate.ps1",
        "tools/WorkerTemplate.ps1",
        "tools/WorkerSettings.ps1",
        "tools/WorkerCompatibility.ps1",
        "tools/worker-template-history.json",
        "tools/Configure-Source.ps1",
        "template/source/SigningEnvironment.ps1",
        "tools/SetupGitHub.ps1",
        "tools/Initialize-Signer.ps1",
        "template/signer/.github/workflows/sign.yml",
        "template/signer/AuthenticodeRequest.ps1",
        "template/signer/Invoke-SigningBatch.ps1",
        "template/signer/LiveSourceRun.ps1",
        "template/signer/README.md",
        "template/signer/Receive-SigningInput.ps1",
        "template/signer/Sign-Files.ps1",
        "template/signer/SigningAdmission.ps1",
        "template/signer/SigningConfirmation.ps1",
        "template/signer/SigningDigests.ps1",
        "template/signer/SigningHost.ps1",
        "template/signer/SigningProgress.ps1",
        "template/signer/SigningProjects.ps1",
        "template/signer/SigningQueue.ps1",
        "template/signer/SigningRounds.ps1",
        "template/signer/SigningTools.ps1",
        "template/signer/SigningWorker.ps1",
        "template/signer/Source-Request.ps1",
        "template/signer/SourceTokenExpiry.ps1",
        "template/signer/Test-SigningCard.ps1",
        "template/signer/WaitingConsole.ps1",
        "template/signer/signbouncer-worker.json",
        "template/signer/signing-host.json",
        "template/signer/signing-policy.json",
        "template/signer/signing-projects.json",
    ];
    let mut entries = String::from("&[\n");
    for name in files {
        println!("cargo::rerun-if-changed={name}");
        entries.push_str(&format!(
            "    ({name:?}, include_bytes!(concat!(env!(\"CARGO_MANIFEST_DIR\"), \"/\", {name:?})).as_slice()),\n"
        ));
    }
    entries.push_str("]\n");
    fs::write(out.join("project_setup.rs"), entries)
        .expect("Write embedded project setup manifest");
}

fn main() {
    println!("cargo::rerun-if-changed=assets/SignBouncer.ico");
    println!("cargo::rerun-if-changed=packaging/signbouncer.rc");
    let target = env::var("TARGET").unwrap();
    let mut rc = find_msvc_tools::find(&target, "rc.exe")
        .expect("Install the x64 Windows SDK resource compiler.");
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    embed_project_setup(&out);
    let resource = out.join("signbouncer.res");
    let major = env!("CARGO_PKG_VERSION_MAJOR");
    let minor = env!("CARGO_PKG_VERSION_MINOR");
    let patch = env!("CARGO_PKG_VERSION_PATCH");
    let version = env!("CARGO_PKG_VERSION");
    let status = rc
        .args(["/nologo", "/d"])
        .arg(format!("PRODUCT_VERSION={major},{minor},{patch},0"))
        .arg("/d")
        .arg(format!("PRODUCT_VERSION_STRING=\"{version}\""))
        .arg("/fo")
        .arg(&resource)
        .arg("packaging/signbouncer.rc")
        .status()
        .expect("Run the Windows SDK resource compiler");
    assert!(status.success(), "Windows resource compilation failed");
    println!(
        "cargo::rustc-link-arg-bin=SignBouncer={}",
        resource.display()
    );
}
