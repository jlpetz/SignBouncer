//! Read the public certificates on cards present in this Windows session. No private-key calls.
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::ffi::CStr;
use std::io::{Read, Write};
use std::os::windows::io::AsRawHandle;
use std::os::windows::process::CommandExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::ptr::{null, null_mut};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};
use windows_sys::Win32::Foundation::{
    CRYPT_E_NOT_FOUND, CloseHandle, ERROR_FILE_NOT_FOUND, ERROR_NO_MORE_FILES, FILETIME,
    GetLastError, SCARD_E_NO_READERS_AVAILABLE, SCARD_E_NO_SERVICE, SCARD_E_SERVICE_STOPPED,
    WAIT_ABANDONED, WAIT_OBJECT_0, WAIT_TIMEOUT,
};
use windows_sys::Win32::Security::{Credentials::*, Cryptography::*};
use windows_sys::Win32::System::JobObjects::{
    JOBOBJECT_BASIC_ACCOUNTING_INFORMATION, JobObjectBasicAccountingInformation, OpenJobObjectW,
    QueryInformationJobObject,
};
use windows_sys::Win32::System::Threading::{
    CREATE_NO_WINDOW, CreateMutexW, ReleaseMutex, WaitForSingleObject,
};

const MAX_CERT_BYTES: usize = 64 * 1024;
const MAX_FILE_BYTES: usize = 128 * 1024;
// Microsoft's smart-card certificate enumeration opens the named reader's default container silently,
// then reads PP_USER_CERTSTORE. See "Certificate Requirements and Enumeration" in the Windows docs.
const CARD_STORE_FLAGS: u32 = CRYPT_SILENT;

#[derive(Clone, Debug, Deserialize, Serialize)]
pub(crate) struct CardCert {
    pub sha256: String,
    pub holder: String,
    pub not_before: DateTime<Utc>,
    pub not_after: DateTime<Utc>,
    pub der_base64: String,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub(crate) struct Snapshot {
    pub cards_present: bool,
    /// The first reader or provider error. Other readable certificates remain available.
    pub issue: Option<String>,
    pub certs: Vec<CardCert>,
}

// A disconnected RDP provider can block inside a synchronous CSP call, including cleanup.
// Run the poll in a disposable copy of this executable so the caller can release the reader.
const PROBE_TIMEOUT: Duration = Duration::from_secs(8);
const MAX_REPLY_BYTES: usize = 4 * 1024 * 1024;

pub(crate) fn child_main() -> i32 {
    // Wait for the parent to assign this process to its kill-on-close job.
    let mut marker = [0];
    if std::io::stdin().lock().read_exact(&mut marker).is_err() || marker != [1] {
        return 1;
    }
    let reply = scan_if_idle();
    i32::from(serde_json::to_writer(std::io::stdout().lock(), &reply).is_err())
}

fn scan_if_idle() -> Result<Snapshot, String> {
    // The same machine-wide mutex encloses the named confirmation and SignTool in Sign-Files.ps1.
    // A second GUI must not contend with a hardware operation, including one under another RDP session.
    let name: Vec<u16> = "Global\\SignBouncer-HardwareSigning\0"
        .encode_utf16()
        .collect();
    let mutex = unsafe { CreateMutexW(null(), 0, name.as_ptr()) };
    if mutex.is_null() {
        return Err(format!(
            "Windows could not open the signing key lock: {}",
            std::io::Error::last_os_error()
        ));
    }
    let observed = match unsafe { WaitForSingleObject(mutex, 0) } {
        WAIT_OBJECT_0 | WAIT_ABANDONED => {
            let result = signing_process_idle().and_then(|()| scan());
            unsafe { ReleaseMutex(mutex) };
            result
        }
        WAIT_TIMEOUT => Err(
            "Another SignBouncer operation is using the signing key. Reader check deferred.".into(),
        ),
        _ => Err(format!(
            "Windows could not check the signing key lock: {}",
            std::io::Error::last_os_error()
        )),
    };
    unsafe { CloseHandle(mutex) };
    observed
}

fn signing_process_idle() -> Result<(), String> {
    const JOB_OBJECT_QUERY: u32 = 0x4;
    let name: Vec<u16> = "Global\\SignBouncer-NativeSigning\0"
        .encode_utf16()
        .collect();
    let job = unsafe { OpenJobObjectW(JOB_OBJECT_QUERY, 0, name.as_ptr()) };
    if job.is_null() {
        return if unsafe { GetLastError() } == ERROR_FILE_NOT_FOUND {
            Ok(())
        } else {
            Err("Could not confirm that the previous signing process exited.".into())
        };
    }
    let mut info = JOBOBJECT_BASIC_ACCOUNTING_INFORMATION::default();
    let ok = unsafe {
        QueryInformationJobObject(
            job,
            JobObjectBasicAccountingInformation,
            (&raw mut info).cast(),
            size_of_val(&info) as u32,
            null_mut(),
        )
    };
    unsafe { CloseHandle(job) };
    if ok == 0 || info.ActiveProcesses != 0 {
        return Err("Windows is still releasing the previous signing process. Reconnect the key before retrying.".into());
    }
    Ok(())
}

pub(crate) fn bounded_scan() -> Result<Snapshot, String> {
    let exe = std::env::current_exe()
        .map_err(|e| format!("Could not locate the card reader helper: {e}"))?;
    let mut cmd = Command::new(exe);
    cmd.arg("--read-signing-card");
    let bytes = run_probe(&mut cmd, PROBE_TIMEOUT)?;
    serde_json::from_slice(&bytes)
        .map_err(|_| "The card reader helper returned an invalid observation.".to_owned())?
}

fn run_probe(cmd: &mut Command, limit: Duration) -> Result<Vec<u8>, String> {
    let job = crate::backend::Job::new()?;
    let mut child = cmd
        .creation_flags(CREATE_NO_WINDOW)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("Could not start the card reader helper: {e}"))?;
    if let Err(error) = job.attach(child.as_raw_handle()) {
        let _ = child.kill();
        return Err(error);
    }
    if let Err(error) = child
        .stdin
        .take()
        .expect("piped helper input")
        .write_all(&[1])
    {
        job.stop();
        return Err(format!("Could not start the reader observation: {error}"));
    }
    let stdout = child.stdout.take().expect("piped reader helper output");
    // Drain concurrently: a certificate chain can exceed the anonymous pipe buffer.
    let (tx, rx) = mpsc::sync_channel(1);
    thread::spawn(move || {
        let mut bytes = Vec::new();
        let result = stdout
            .take(MAX_REPLY_BYTES as u64 + 1)
            .read_to_end(&mut bytes)
            .map(|_| bytes);
        let _ = tx.send(result);
    });
    let start = Instant::now();
    let result = loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => break Ok(()),
            Ok(Some(_)) => break Err("The Windows card reader helper exited before returning an observation.".to_owned()),
            Err(e) => break Err(format!("Could not wait for the card reader helper: {e}")),
            Ok(None) if start.elapsed() >= limit => break Err(
                "The Windows smart-card reader did not respond in time. Check the key on the PC where it is plugged in. For Remote Desktop, reconnect with smart-card redirection enabled.".to_owned()
            ),
            Ok(None) => thread::sleep(Duration::from_millis(50)),
        }
    };
    if result.is_err() {
        job.stop();
    }
    // Windows reclaims a terminated process after any outstanding kernel I/O unwinds.
    // Drop our handles and bound even pipe EOF, so a wedged driver never holds the GUI poll.
    drop(job);
    result?;
    let data = rx
        .recv_timeout(limit.saturating_sub(start.elapsed()))
        .map_err(|_| "The card reader helper did not finish its response.")?
        .map_err(|_| "Could not read the card observation.")?;
    if data.len() > MAX_REPLY_BYTES {
        return Err("The card reader helper returned too much certificate data.".into());
    }
    Ok(data)
}

struct Context(usize);
impl Drop for Context {
    fn drop(&mut self) {
        unsafe { SCardReleaseContext(self.0) };
    }
}

struct Provider(usize);
impl Drop for Provider {
    fn drop(&mut self) {
        unsafe { CryptReleaseContext(self.0, 0) };
    }
}

struct Store(HCERTSTORE);
impl Drop for Store {
    fn drop(&mut self) {
        unsafe { CertCloseStore(self.0, 0) };
    }
}

fn card_error(code: i32) -> String {
    match code {
        SCARD_E_NO_SERVICE | SCARD_E_SERVICE_STOPPED => {
            "Windows smart-card service is unavailable.".into()
        }
        _ => format!("Windows could not read the smart-card readers (0x{code:08X})."),
    }
}

fn readers(context: &Context) -> Result<Vec<u16>, String> {
    let mut size = 0;
    let status = unsafe { SCardListReadersW(context.0, null(), null_mut(), &mut size) };
    if status == SCARD_E_NO_READERS_AVAILABLE {
        return Ok(Vec::new());
    }
    if status != 0 {
        return Err(card_error(status));
    }
    let mut names = vec![0u16; size as usize];
    let status = unsafe { SCardListReadersW(context.0, null(), names.as_mut_ptr(), &mut size) };
    if status == SCARD_E_NO_READERS_AVAILABLE {
        return Ok(Vec::new());
    }
    if status != 0 {
        return Err(card_error(status));
    }
    names.truncate(size as usize);
    Ok(names)
}

/// One noninteractive scan. Call off the UI thread and pause polling during an approved signing.
fn scan() -> Result<Snapshot, String> {
    let mut handle = 0;
    let status = unsafe { SCardEstablishContext(SCARD_SCOPE_USER, null(), null(), &mut handle) };
    if status != 0 {
        return Err(card_error(status));
    }
    let context = Context(handle);
    let names = readers(&context)?;
    let mut result = Snapshot {
        cards_present: false,
        issue: None,
        certs: Vec::new(),
    };
    // Each slice includes its terminating NUL. Keep the multi-string alive while Windows uses the reader pointers.
    for reader in names
        .split_inclusive(|c| *c == 0)
        .take_while(|r| r.len() > 1)
    {
        let mut state = SCARD_READERSTATEW {
            szReader: reader.as_ptr(),
            ..Default::default()
        };
        let status = unsafe { SCardGetStatusChangeW(context.0, 0, &mut state, 1) };
        let observed = if status == 0 {
            inspect_reader(&mut result, state.dwEventState, |certs| {
                reader_certificates(reader, certs)
            })
        } else {
            Err(card_error(status))
        };
        if let Err(message) = observed {
            result.issue.get_or_insert_with(|| {
                format!(
                    "{} · {message}",
                    String::from_utf16_lossy(&reader[..reader.len() - 1])
                )
            });
        }
    }
    result.certs.sort_by(|a, b| a.sha256.cmp(&b.sha256));
    result.certs.dedup_by(|a, b| a.sha256 == b.sha256);
    Ok(result)
}

fn inspect_reader(
    result: &mut Snapshot,
    flags: u32,
    read: impl FnOnce(&mut Vec<CardCert>) -> Result<(), String>,
) -> Result<(), String> {
    if flags & (SCARD_STATE_UNKNOWN | SCARD_STATE_UNAVAILABLE) != 0 {
        return Err(format!(
            "Windows reported the reader unavailable (state 0x{flags:08X})."
        ));
    }
    if flags & SCARD_STATE_PRESENT != 0 {
        result.cards_present = true;
        if flags & SCARD_STATE_EXCLUSIVE != 0 {
            return Err("Another application has exclusive access to the card.".into());
        }
        if flags & SCARD_STATE_MUTE != 0 {
            return Err("The card is present but did not respond to the reader.".into());
        }
        // Windows may power down an idle card. Allow the reader-qualified CSP to reconnect silently.
        return read(&mut result.certs);
    }
    if flags & SCARD_STATE_EMPTY != 0 {
        Ok(())
    } else {
        Err(format!(
            "Windows returned an indeterminate reader state (0x{flags:08X})."
        ))
    }
}

fn reader_certificates(reader: &[u16], certs: &mut Vec<CardCert>) -> Result<(), String> {
    // Type II container: \\.\Reader name\ . Never fall back to the default reader or CurrentUser\My.
    let container: Vec<u16> = r"\\.\"
        .encode_utf16()
        .chain(reader[..reader.len() - 1].iter().copied())
        .chain([b'\\' as u16, 0])
        .collect();
    let mut handle = 0;
    if unsafe {
        CryptAcquireContextW(
            &mut handle,
            container.as_ptr(),
            MS_SCARD_PROV_W,
            PROV_RSA_FULL,
            CARD_STORE_FLAGS,
        )
    } == 0
    {
        let code = unsafe { GetLastError() };
        if code == windows_sys::Win32::Foundation::NTE_BAD_FLAGS as u32 {
            return Err("Windows rejected the flags for opening this card’s provider (NTE_BAD_FLAGS, 0x80090009).".into());
        }
        return Err(format!(
            "Windows could not silently open this card’s provider (0x{code:08X})."
        ));
    }
    let provider = Provider(handle);
    let mut store: HCERTSTORE = null_mut();
    let mut size = size_of::<HCERTSTORE>() as u32;
    if unsafe {
        CryptGetProvParam(
            provider.0,
            PP_USER_CERTSTORE,
            (&raw mut store).cast(),
            &mut size,
            0,
        )
    } == 0
    {
        let code = unsafe { GetLastError() };
        return Err(format!(
            "Windows could not open this card’s public certificate store (0x{code:08X})."
        ));
    }
    if store.is_null() {
        return Err("The card provider returned no public certificate store.".into());
    }
    let store = Store(store);
    certificates_in_store(&store, certs)
}

fn certificates_in_store(store: &Store, certs: &mut Vec<CardCert>) -> Result<(), String> {
    let mut issue = None;
    let mut current = null_mut();
    loop {
        // CertEnumCertificatesInStore releases its previous result, also at the end of the enumeration.
        current = unsafe { CertEnumCertificatesInStore(store.0, current) };
        if current.is_null() {
            let code = unsafe { GetLastError() };
            if code == CRYPT_E_NOT_FOUND as u32 || code == ERROR_NO_MORE_FILES {
                return issue.map_or(Ok(()), Err);
            }
            return Err(format!(
                "Windows could not finish reading the card’s certificate store (0x{code:08X})."
            ));
        }
        match public_leaf(unsafe { &*current }) {
            Ok(Some(cert)) => certs.push(cert),
            Ok(None) => {}
            Err(err) => {
                // Windows owns the enumeration context until the next iteration.
                // Continue so an unreadable entry cannot hide other signing certificates on this card.
                issue.get_or_insert(err);
            }
        }
    }
}

fn file_time(value: FILETIME) -> Result<DateTime<Utc>, String> {
    const UNIX_EPOCH_SECONDS: i64 = 11_644_473_600;
    let ticks = ((value.dwHighDateTime as u64) << 32) | value.dwLowDateTime as u64;
    DateTime::from_timestamp(
        (ticks / 10_000_000) as i64 - UNIX_EPOCH_SECONDS,
        (ticks % 10_000_000) as u32 * 100,
    )
    .ok_or_else(|| "The certificate contains an unsupported validity date.".into())
}

fn signing_eku(context: &CERT_CONTEXT) -> Result<bool, String> {
    let flags = CERT_FIND_EXT_ONLY_ENHKEY_USAGE_FLAG;
    let mut bytes = 0;
    if unsafe { CertGetEnhancedKeyUsage(context, flags, null_mut(), &mut bytes) } == 0 {
        return if unsafe { GetLastError() } == CRYPT_E_NOT_FOUND as u32 {
            Ok(false)
        } else {
            Err("Windows could not read the certificate’s signing usage.".into())
        };
    }
    // Wincrypt writes both CTL_USAGE and its pointer array into a single, pointer-aligned buffer.
    let mut storage = vec![0usize; (bytes as usize).div_ceil(size_of::<usize>())];
    let usage = storage.as_mut_ptr().cast::<CTL_USAGE>();
    if (bytes as usize) < size_of::<CTL_USAGE>()
        || unsafe { CertGetEnhancedKeyUsage(context, flags, usage, &mut bytes) } == 0
    {
        return Err("Windows could not read the certificate’s signing usage.".into());
    }
    let usage = unsafe { &*usage };
    for i in 0..usage.cUsageIdentifier as usize {
        let oid = unsafe { CStr::from_ptr((*usage.rgpszUsageIdentifier.add(i)).cast()) };
        if oid == c"1.3.6.1.5.5.7.3.3" {
            return Ok(true);
        }
    }
    Ok(false)
}

fn public_leaf(context: &CERT_CONTEXT) -> Result<Option<CardCert>, String> {
    if context.pCertInfo.is_null()
        || context.pbCertEncoded.is_null()
        || context.cbCertEncoded as usize > MAX_CERT_BYTES
    {
        return Err("Invalid or oversized public certificate.".into());
    }
    let info = unsafe { &*context.pCertInfo };
    let algorithm = info.SubjectPublicKeyInfo.Algorithm.pszObjId;
    if algorithm.is_null()
        || unsafe { CStr::from_ptr(algorithm.cast()) } != c"1.2.840.113549.1.1.1"
        || unsafe { CertGetPublicKeyLength(context.dwCertEncodingType, &info.SubjectPublicKeyInfo) }
            < 2048
        || !signing_eku(context)?
    {
        return Ok(None);
    }
    let extension = unsafe {
        CertFindExtension(szOID_BASIC_CONSTRAINTS2, info.cExtension, info.rgExtension).as_ref()
    };
    if let Some(extension) = extension {
        let mut constraints = CERT_BASIC_CONSTRAINTS2_INFO::default();
        let mut size = size_of_val(&constraints) as u32;
        if unsafe {
            CryptDecodeObjectEx(
                context.dwCertEncodingType,
                X509_BASIC_CONSTRAINTS2,
                extension.Value.pbData,
                extension.Value.cbData,
                0,
                null(),
                (&raw mut constraints).cast(),
                &mut size,
            )
        } == 0
        {
            return Err("Windows could not read the certificate’s basic constraints.".into());
        }
        if constraints.fCA != 0 {
            return Ok(None);
        }
    }
    let mut digest = [0u8; 32];
    let mut size = digest.len() as u32;
    if unsafe {
        CryptHashCertificate2(
            BCRYPT_SHA256_ALGORITHM,
            0,
            null(),
            context.pbCertEncoded,
            context.cbCertEncoded,
            digest.as_mut_ptr(),
            &mut size,
        )
    } == 0
        || size != 32
    {
        return Err("Windows could not calculate the certificate fingerprint.".into());
    }
    let sha256 = digest.iter().map(|b| format!("{b:02X}")).collect();
    let chars = unsafe {
        CertGetNameStringW(
            context,
            CERT_NAME_SIMPLE_DISPLAY_TYPE,
            0,
            null(),
            null_mut(),
            0,
        )
    };
    let mut name = vec![0u16; chars as usize];
    let copied = unsafe {
        CertGetNameStringW(
            context,
            CERT_NAME_SIMPLE_DISPLAY_TYPE,
            0,
            null(),
            name.as_mut_ptr(),
            chars,
        )
    };
    if copied <= 1 || copied > chars {
        return Err("Windows could not read the certificate holder.".into());
    }
    let flags = CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF;
    let mut encoded = vec![0; (context.cbCertEncoded as usize).div_ceil(3) * 4 + 1];
    let mut count = encoded.len() as u32;
    if unsafe {
        CryptBinaryToStringA(
            context.pbCertEncoded,
            context.cbCertEncoded,
            flags,
            encoded.as_mut_ptr(),
            &mut count,
        )
    } == 0
    {
        return Err("Windows could not encode the public certificate.".into());
    }
    encoded.truncate(count as usize);
    Ok(Some(CardCert {
        sha256,
        holder: String::from_utf16_lossy(&name[..(copied - 1) as usize]),
        not_before: file_time(info.NotBefore)?,
        not_after: file_time(info.NotAfter)?,
        der_base64: String::from_utf8(encoded)
            .map_err(|_| "Invalid Base64 certificate from Windows.")?,
    }))
}

pub(crate) fn read_public_file(path: &Path) -> Result<CardCert, String> {
    let mut bytes = Vec::new();
    std::fs::File::open(path)
        .and_then(|file| file.take(MAX_FILE_BYTES as u64 + 1).read_to_end(&mut bytes))
        .map_err(|_| "Could not read the selected public certificate.")?;
    if bytes.len() > MAX_FILE_BYTES {
        return Err("Choose a single public certificate file under 128 KiB.".into());
    }
    if bytes.first() != Some(&0x30) {
        let body = std::str::from_utf8(&bytes)
            .ok()
            .map(str::trim)
            .and_then(|pem| pem.strip_prefix("-----BEGIN CERTIFICATE-----"))
            .and_then(|pem| pem.strip_suffix("-----END CERTIFICATE-----"))
            .ok_or("Choose a public DER certificate or a single CERTIFICATE PEM block.")?;
        if body.trim().is_empty()
            || !body
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"+/=\r\n\t ".contains(&b))
        {
            return Err("Choose a PEM file containing only one public certificate.".into());
        }
        let mut decoded = vec![0u8; body.len()];
        let mut size = decoded.len() as u32;
        if unsafe {
            CryptStringToBinaryA(
                body.as_ptr(),
                body.len() as u32,
                CRYPT_STRING_BASE64 | CRYPT_STRING_STRICT,
                decoded.as_mut_ptr(),
                &mut size,
                null_mut(),
                null_mut(),
            )
        } == 0
        {
            return Err("Windows could not decode the certificate PEM.".into());
        }
        decoded.truncate(size as usize);
        bytes = decoded;
    }
    // Crypt32 can accept a DER certificate followed by more bytes. Require exactly one DER
    // SEQUENCE so a bundle or appended private key cannot be copied into a publication.
    if bytes.len() > MAX_CERT_BYTES || !single_der_sequence(&bytes) {
        return Err("Choose a single public DER certificate without trailing data.".into());
    }
    let raw = unsafe {
        CertCreateCertificateContext(X509_ASN_ENCODING, bytes.as_ptr(), bytes.len() as u32)
    };
    let context = unsafe { raw.as_ref() }
        .ok_or("Choose a public X.509 certificate exported without a private key.")?;
    let result = public_leaf(context);
    unsafe { CertFreeCertificateContext(raw) };
    result?.ok_or_else(|| {
        "Choose an RSA code-signing leaf certificate with a key of at least 2048 bits.".into()
    })
}

fn single_der_sequence(bytes: &[u8]) -> bool {
    let [0x30, length, rest @ ..] = bytes else {
        return false;
    };
    if *length < 128 {
        return rest.len() == *length as usize;
    }
    let count = (*length & 0x7f) as usize;
    if !(1..=size_of::<usize>()).contains(&count) || rest.len() < count || rest[0] == 0 {
        return false;
    }
    let size = rest[..count]
        .iter()
        .fold(0usize, |total, b| (total << 8) | *b as usize);
    size >= 128 && size == rest.len() - count
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gui_and_worker_open_the_named_default_container_with_the_documented_store_flags() {
        assert_eq!(CARD_STORE_FLAGS, 0x40);
        let worker = include_str!("../template/signer/Test-SigningCard.ps1");
        assert!(worker.contains("const uint CardStoreFlags = 0x40;"));
        assert!(worker.contains("RsaFull, CardStoreFlags))"));
    }

    #[test]
    fn reader_helper_timeout_reaps_a_blocked_child_and_allows_a_fresh_check() {
        let mut slow = Command::new("pwsh");
        slow.args([
            "-NoLogo",
            "-NoProfile",
            "-Command",
            "Start-Sleep -Seconds 60",
        ]);
        let before = Instant::now();
        let result = run_probe(&mut slow, Duration::from_millis(150));
        assert!(result.unwrap_err().contains("did not respond in time"));
        assert!(before.elapsed() < Duration::from_secs(12));
        let mut good = Command::new("pwsh");
        good.args([
            "-NoLogo",
            "-NoProfile",
            "-Command",
            "[Console]::Write('new observation')",
        ]);
        assert_eq!(
            run_probe(&mut good, Duration::from_secs(12)).unwrap(),
            b"new observation"
        );
    }

    #[test]
    #[ignore = "Read the smart-card reader in this interactive Windows session"]
    fn local_reader_snapshot() {
        match scan() {
            Ok(snapshot) => println!(
                "cards present = {}, diagnostic = {:?}, eligible certificates = {}",
                snapshot.cards_present,
                snapshot.issue,
                snapshot.certs.len()
            ),
            Err(report) => println!("{report}"),
        }
    }

    #[test]
    fn present_idle_readers_can_reconnect_and_busy_or_absent_readers_are_left_alone() {
        let mut snapshot = Snapshot {
            cards_present: false,
            issue: None,
            certs: vec![],
        };
        let mut reads = 0;
        inspect_reader(
            &mut snapshot,
            SCARD_STATE_PRESENT | SCARD_STATE_UNPOWERED,
            |_| {
                reads += 1;
                Ok(())
            },
        )
        .unwrap();
        assert!(snapshot.cards_present);
        assert_eq!(reads, 1);
        for (flags, reason) in [
            (SCARD_STATE_PRESENT | SCARD_STATE_EXCLUSIVE, "exclusive"),
            (SCARD_STATE_PRESENT | SCARD_STATE_MUTE, "did not respond"),
            (SCARD_STATE_UNAVAILABLE, "unavailable"),
        ] {
            assert!(
                inspect_reader(&mut snapshot, flags, |_| panic!("reader unavailable"))
                    .unwrap_err()
                    .contains(reason)
            );
        }
        inspect_reader(&mut snapshot, SCARD_STATE_EMPTY, |_| panic!("reader empty")).unwrap();
    }

    #[test]
    fn only_one_complete_canonical_der_sequence_is_accepted() {
        assert!(single_der_sequence(&[0x30, 1, 7]));
        assert!(!single_der_sequence(&[0x30, 1, 7, 9]));
        assert!(!single_der_sequence(&[0x30, 0x81, 1, 7]));
        assert!(!single_der_sequence(&[0x30, 0x80, 0, 0]));
        let mut long = vec![0x30, 0x81, 0x80];
        long.resize(131, 0);
        assert!(single_der_sequence(&long));
        long.pop();
        assert!(!single_der_sequence(&long));
    }

    #[test]
    fn windows_public_leaf_round_trip_filters_usage_and_rejects_mixed_pem() {
        // A disposable software RSA key, in this PowerShell process only. No certificate stores or cards.
        let dir =
            std::env::temp_dir().join(format!("signbouncer-probe-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let script = r#"
$ErrorActionPreference = 'Stop'
$rsa = [Security.Cryptography.RSA]::Create(2048)
try {
    foreach ($usage in 'sign','client','ca','invalid-constraints') {
        $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=Probe fixture',$rsa,'SHA256',[Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $oids = [Security.Cryptography.OidCollection]::new()
        $null = $oids.Add([Security.Cryptography.Oid]::new($(if ($usage -eq 'client') { '1.3.6.1.5.5.7.3.2' } else { '1.3.6.1.5.5.7.3.3' })))
        $request.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($oids,$false))
        if ($usage -eq 'invalid-constraints') {
            $request.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509Extension]::new('2.5.29.19',[byte[]](255,255),$true))
        } else {
            $request.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new(($usage -eq 'ca'),$false,0,$true))
        }
        $leaf = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1),[DateTimeOffset]::UtcNow.AddDays(1))
        try {
            [IO.File]::WriteAllBytes("$usage.cer",$leaf.RawData)
            if ($usage -eq 'sign') {
                [IO.File]::WriteAllText('sign.pem',$leaf.ExportCertificatePem())
                [Console]::WriteLine($leaf.GetCertHashString('SHA256'))
                [Console]::WriteLine([Convert]::ToBase64String($leaf.RawData))
            }
        } finally { $leaf.Dispose() }
    }
} finally { $rsa.Dispose() }"#;
        let generated = std::process::Command::new("pwsh")
            .args(["-NoProfile", "-NonInteractive", "-Command", script])
            .current_dir(&dir)
            .output()
            .unwrap();
        assert!(
            generated.status.success(),
            "{}",
            String::from_utf8_lossy(&generated.stderr)
        );
        let text = String::from_utf8(generated.stdout).unwrap();
        let mut lines = text.lines();
        let expected_sha = lines.next().unwrap();
        let expected_base64 = lines.next().unwrap();
        for file in ["sign.cer", "sign.pem"] {
            let cert = read_public_file(&dir.join(file)).unwrap();
            assert_eq!(cert.holder, "Probe fixture");
            assert_eq!(cert.sha256, expected_sha);
            assert_eq!(cert.der_base64, expected_base64);
            assert!(cert.not_before < Utc::now() && Utc::now() < cert.not_after);
        }
        for file in ["client.cer", "ca.cer"] {
            assert!(read_public_file(&dir.join(file)).is_err());
        }
        let raw_store = unsafe { CertOpenStore(CERT_STORE_PROV_MEMORY, 0, 0, 0, null()) };
        assert!(!raw_store.is_null());
        let store = Store(raw_store);
        // Providers may enumerate certificates for several uses and slots in either order.
        for file in ["sign.cer", "invalid-constraints.cer", "client.cer"] {
            let bytes = std::fs::read(dir.join(file)).unwrap();
            assert_ne!(
                unsafe {
                    CertAddEncodedCertificateToStore(
                        store.0,
                        X509_ASN_ENCODING,
                        bytes.as_ptr(),
                        bytes.len() as u32,
                        CERT_STORE_ADD_ALWAYS,
                        null_mut(),
                    )
                },
                0
            );
        }
        let mut found = Vec::new();
        assert!(
            certificates_in_store(&store, &mut found)
                .unwrap_err()
                .contains("basic constraints")
        );
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].sha256, expected_sha);
        let mut mixed = std::fs::read_to_string(dir.join("sign.pem")).unwrap();
        mixed.push_str("\n-----BEGIN PRIVATE KEY-----\nAA==\n-----END PRIVATE KEY-----");
        std::fs::write(dir.join("mixed.pem"), mixed).unwrap();
        assert!(read_public_file(&dir.join("mixed.pem")).is_err());
        for file in [
            "sign.cer",
            "client.cer",
            "ca.cer",
            "invalid-constraints.cer",
            "sign.pem",
            "mixed.pem",
        ] {
            std::fs::remove_file(dir.join(file)).unwrap();
        }
        std::fs::remove_dir(dir).unwrap();
    }
}
