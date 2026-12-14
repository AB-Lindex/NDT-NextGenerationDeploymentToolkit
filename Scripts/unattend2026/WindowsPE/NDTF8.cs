// NDT F8 listener for WinPE (the MDT / ConfigMgr "F8 command prompt").
// Compiled by New-NDTPEImage with the in-box .NET Framework csc.exe (C# 5, /target:winexe) into X:\Deploy\NDTF8.exe
// and started by StartDeploy.cmd. Each F8 press opens a new cmd.exe as a child of this process; Wait-F8Shell.ps1
// finds those children and holds the WinPE reboot/shutdown until they are all closed.
// Keep this file plain ASCII.
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;

static class NDTF8
{
    [StructLayout(LayoutKind.Sequential)]
    struct MSG
    {
        public IntPtr hwnd;
        public uint message;
        public UIntPtr wParam;
        public IntPtr lParam;
        public uint time;
        public int ptX;
        public int ptY;
    }

    [DllImport("user32.dll", SetLastError = true)]
    static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

    [DllImport("user32.dll")]
    static extern int GetMessage(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax);

    const uint WM_HOTKEY    = 0x0312;
    const uint VK_F8        = 0x77;
    const uint MOD_NOREPEAT = 0x4000;
    const int  HOTKEY_ID    = 1;

    static int Main()
    {
        bool first;
        using (Mutex single = new Mutex(true, @"Global\NDTF8", out first))
        {
            if (!first) return 0;

            // hWnd = NULL: WM_HOTKEY is posted to this thread's message queue.
            if (!RegisterHotKey(IntPtr.Zero, HOTKEY_ID, MOD_NOREPEAT, VK_F8))
                return Marshal.GetLastWin32Error();

            MSG msg;
            while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0)
            {
                if (msg.message == WM_HOTKEY) OpenShell();
            }
            GC.KeepAlive(single);
        }
        return 0;
    }

    static void OpenShell()
    {
        try
        {
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = Path.Combine(Environment.SystemDirectory, "cmd.exe");
            psi.Arguments = "/k \"title NDT F8 command prompt & echo WinPE will not reboot until this window is closed. Type EXIT when done.\"";
            psi.WorkingDirectory = Path.GetPathRoot(Environment.SystemDirectory);
            // No shell execute: cmd.exe gets its own console and stays a direct child of this process.
            psi.UseShellExecute = false;
            Process.Start(psi);
        }
        catch
        {
        }
    }
}
