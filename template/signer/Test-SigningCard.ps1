#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][ValidatePattern('\A[0-9A-Fa-f]{64}\z')][string]$Sha256)
$ErrorActionPreference = 'Stop'

# Called in a bounded child in the signing account. Windows can cache CurrentUser\My after unplug.
# Read the public store of each currently present card, even across RDP. No PIN or key operation.
Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

public static class SigningCardReader {
    const int NoReaders = unchecked((int)0x8010002e);
    const uint Unknown = 0x4, Unavailable = 0x8, Empty = 0x10, Present = 0x20, Exclusive = 0x80, Mute = 0x200;
    // Windows "Certificate Requirements and Enumeration": open the named reader's default container
    // with CRYPT_SILENT, then retrieve PP_USER_CERTSTORE. No key or container operations are required.
    const uint CardStoreFlags = 0x40;
    const uint RsaFull = 1, UserCertStore = 42;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct ReaderState {
        [MarshalAs(UnmanagedType.LPWStr)] public string Name;
        public IntPtr UserData;
        public uint Current, Event, AtrSize;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 36)] public byte[] Atr;
    }
    [DllImport("winscard.dll")] static extern int SCardEstablishContext(uint scope, IntPtr a, IntPtr b, out IntPtr context);
    [DllImport("winscard.dll")] static extern int SCardReleaseContext(IntPtr context);
    [DllImport("winscard.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    static extern int SCardListReadersW(IntPtr context, string groups, [Out] char[] names, ref uint size);
    [DllImport("winscard.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    static extern int SCardGetStatusChangeW(IntPtr context, uint timeout, [In,Out] ReaderState[] readers, uint count);
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)]
    static extern bool CryptAcquireContextW(out IntPtr provider, string container, string name, uint type, uint flags);
    [DllImport("advapi32.dll", SetLastError=true)] static extern bool CryptGetProvParam(IntPtr provider, uint param, out IntPtr data, ref uint size, uint flags);
    [DllImport("advapi32.dll")] static extern bool CryptReleaseContext(IntPtr provider, uint flags);
    [DllImport("crypt32.dll")] static extern bool CertCloseStore(IntPtr store, uint flags);

    static bool CardMatches(string name, string expected) {
        if (!CryptAcquireContextW(out IntPtr provider, @"\\.\" + name + @"\", "Microsoft Base Smart Card Crypto Provider",
                RsaFull, CardStoreFlags))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not open the card provider");
        try {
            uint size = (uint)IntPtr.Size;
            if (!CryptGetProvParam(provider, UserCertStore, out IntPtr store, ref size, 0))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not read the card's public certificate store");
            if (store == IntPtr.Zero)
                throw new InvalidOperationException("Card certificate store is unavailable.");
            try {
                using var publicStore = new X509Store(store); // duplicates the handle
                bool found = false;
                foreach (var cert in publicStore.Certificates) {
                    using (cert) {
                        if (cert.GetCertHashString(HashAlgorithmName.SHA256).Equals(expected, StringComparison.OrdinalIgnoreCase))
                            found = true;
                    }
                }
                return found;
            } finally { CertCloseStore(store, 0); }
        } finally { CryptReleaseContext(provider, 0); }
    }

    // Preserve native errors across the process boundary; ordinary Win32 codes use HRESULT_FROM_WIN32.
    static int HResult(int error) => error < 0 ? error : error == 0 ? 12 : unchecked((int)0x80070000) | (error & 0xffff);

    public static int Check(string fingerprint) {
        int code = SCardEstablishContext(0, IntPtr.Zero, IntPtr.Zero, out IntPtr context);
        if (code != 0) return HResult(code);
        try {
            uint size = 0;
            code = SCardListReadersW(context, null, null, ref size);
            if (code == NoReaders || (code == 0 && size == 0)) return 10;
            if (code != 0) return HResult(code);
            if (size > 65536) return 12;
            var buffer = new char[size];
            code = SCardListReadersW(context, null, buffer, ref size);
            if (code != 0) return HResult(code);
            bool present = false, unreadable = false;
            int? firstError = null;
            foreach (var name in new string(buffer).Split('\0', StringSplitOptions.RemoveEmptyEntries)) {
                var states = new[] { new ReaderState { Name = name, Atr = new byte[36] } };
                code = SCardGetStatusChangeW(context, 0, states, 1);
                if (code != 0 || (states[0].Event & (Unknown | Unavailable | Exclusive | Mute)) != 0) {
                    unreadable = true;
                    if (code != 0) firstError ??= HResult(code);
                    continue;
                }
                if ((states[0].Event & Present) == 0) {
                    if ((states[0].Event & Empty) == 0) unreadable = true;
                    continue;
                }
                present = true;
                try { if (CardMatches(name, fingerprint)) return 0; }
                catch (Win32Exception e) { firstError ??= HResult(e.NativeErrorCode); unreadable = true; }
                catch (CryptographicException e) { firstError ??= e.HResult; unreadable = true; }
                catch (Exception) { unreadable = true; }
            }
            return firstError ?? (unreadable ? 12 : present ? 11 : 10);
        } finally { SCardReleaseContext(context); }
    }
}
'@
exit [SigningCardReader]::Check($Sha256)
