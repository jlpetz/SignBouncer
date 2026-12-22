# Refresh the README screenshots

From the source checkout on Windows 11, build the desktop app and run the capture script in PowerShell 7.6 or later.

```powershell
cargo build --release --locked
.\tests\Save-DemoScreenshots.ps1 -CheckLayout
```

The script opens a separate Win32 desktop within the signed-in Windows session and launches four instances of the built executable there, one at a time. Each opens a named `--demo --scene` state with fictional repositories, worker and certificates. Windows UI Automation waits for the expected content in that process. Windows then captures the application's own window directly, including the title bar and excluding the pointer. The operator can keep working on their current desktop throughout.

The four scenes use Dark with the navy sidebar, a 1040 × 860 logical-pixel client area and 96 DPI (100% display scaling) by default. The script checks the actual window DPI. For a capture on a test machine at 125% scaling, use `-ExpectedDpi 120`. `-CheckLayout` exercises both sidebar styles across System, Light and Dark, then restores the screenshot appearance. It also checks the sidebar at its minimum size and at the navigation layout breakpoint. Each demo process closes after capture. All four images must render successfully before the script copies them into `docs/screenshots`.

Use `-Executable` to capture a specific build that supports named demo scenes. Use `-OutputDirectory` to inspect the images in another folder. After refreshing the README, check the visible version, file lists and certificate fingerprints against the captions. The capture tooling lives in the source checkout. [SignBouncer source](https://github.com/jlpetz/SignBouncer)
