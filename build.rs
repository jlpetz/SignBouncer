use std::{env, path::PathBuf};

fn main() {
    println!("cargo::rerun-if-changed=assets/signbouncer.ico");
    println!("cargo::rerun-if-changed=packaging/signbouncer.rc");
    let target = env::var("TARGET").unwrap();
    let mut rc = find_msvc_tools::find(&target, "rc.exe")
        .expect("Install the x64 Windows SDK resource compiler.");
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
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
        "cargo::rustc-link-arg-bin=signbouncer={}",
        resource.display()
    );
}
