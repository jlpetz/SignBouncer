using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public static class DemoCapture
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct StartupInfo
    {
        public int Size;
        public string Reserved, Desktop, Title;
        public int X, Y, Width, Height, CharsX, CharsY, FillAttribute, Flags;
        public short ShowWindow, ReservedSize;
        public IntPtr ReservedData, StdInput, StdOutput, StdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessInfo
    {
        public IntPtr Process, Thread;
        public int ProcessId, ThreadId;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct Rect
    {
        public int Left, Top, Right, Bottom;
        public int Width => Right - Left;
        public int Height => Bottom - Top;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateDesktopW(string name, IntPtr device, IntPtr devmode,
        int flags, uint access, IntPtr security);
    [DllImport("user32.dll")]
    private static extern bool CloseDesktop(IntPtr desktop);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CreateProcessW(string app, StringBuilder commandLine,
        IntPtr processSecurity, IntPtr threadSecurity, bool inherit, uint flags, IntPtr env,
        string directory, ref StartupInfo startup, out ProcessInfo info);
    [DllImport("kernel32.dll")]
    private static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetExitCodeProcess(IntPtr process, out int exitCode);
    [DllImport("user32.dll")]
    public static extern bool PrintWindow(IntPtr hwnd, IntPtr hdc, uint flags);
    [DllImport("user32.dll")]
    public static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(IntPtr hwnd, IntPtr insertAfter, int x, int y,
        int width, int height, uint flags);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool GetWindowRect(IntPtr hwnd, out Rect rect);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool GetClientRect(IntPtr hwnd, out Rect rect);
    [DllImport("dwmapi.dll")]
    private static extern int DwmGetWindowAttribute(IntPtr hwnd, int attribute, out Rect value, int size);
    [DllImport("user32.dll")]
    public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);

    // The capture host and its WinUI children get their own Win32 desktop.
    // Never call SwitchDesktop or send input to the operator's session.
    public static int RunIsolated(string pwsh, string script, string workerConfig)
    {
        string name = "SignBouncer-" + Guid.NewGuid().ToString("N");
        IntPtr desktop = CreateDesktopW(name, IntPtr.Zero, IntPtr.Zero, 0, 0x10000000, IntPtr.Zero);
        if (desktop == IntPtr.Zero) throw new Win32Exception();
        try
        {
            var startup = new StartupInfo { Size = Marshal.SizeOf<StartupInfo>(), Desktop = name };
            var command = new StringBuilder("\"" + pwsh + "\" -NoLogo -NoProfile -NonInteractive -File \"" +
                script + "\" -WorkerConfig \"" + workerConfig + "\"");
            if (!CreateProcessW(pwsh, command, IntPtr.Zero, IntPtr.Zero, false, 0x08000000,
                IntPtr.Zero, null, ref startup, out var info)) throw new Win32Exception();
            try
            {
                using (var worker = Process.GetProcessById(info.ProcessId))
                {
                    if (!worker.WaitForExit(120000))
                    {
                        worker.Kill(true);
                        worker.WaitForExit();
                        throw new TimeoutException("Timed out waiting for the demo capture desktop.");
                    }
                    if (!GetExitCodeProcess(info.Process, out int result)) throw new Win32Exception();
                    return result;
                }
            }
            finally { CloseHandle(info.Thread); CloseHandle(info.Process); }
        }
        finally { CloseDesktop(desktop); }
    }

    public static Rect WindowBounds(IntPtr hwnd)
    {
        if (!GetWindowRect(hwnd, out var rect)) throw new Win32Exception();
        return rect;
    }

    public static Rect ClientBounds(IntPtr hwnd)
    {
        if (!GetClientRect(hwnd, out var rect)) throw new Win32Exception();
        return rect;
    }

    public static Rect FrameBounds(IntPtr hwnd)
    {
        var outer = WindowBounds(hwnd);
        // DWMWA_EXTENDED_FRAME_BOUNDS excludes the invisible resize border.
        if (DwmGetWindowAttribute(hwnd, 9, out var frame, Marshal.SizeOf<Rect>()) == 0 &&
            frame.Left >= outer.Left && frame.Right <= outer.Right &&
            frame.Top >= outer.Top && frame.Bottom <= outer.Bottom && frame.Width > 0 && frame.Height > 0)
            return frame;
        return outer;
    }

    public static void SetClientSize(IntPtr hwnd, int width, int height)
    {
        var outer = WindowBounds(hwnd);
        var client = ClientBounds(hwnd);
        double scale = GetDpiForWindow(hwnd) / 96.0;
        int targetWidth = (int)Math.Round(width * scale) + outer.Width - client.Width;
        int targetHeight = (int)Math.Round(height * scale) + outer.Height - client.Height;
        if (!SetWindowPos(hwnd, IntPtr.Zero, 0, 0, targetWidth, targetHeight, 0x16))
            throw new Win32Exception();
    }
}
