// MSI custom action: restart only installed GraphClip watchers in their original user sessions.
// Compiled with the .NET Framework compiler, so this file must remain C# 5 compatible.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Management;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Threading;

internal static class GraphClipRestart
{
    [DllImport("shell32.dll", SetLastError = true)]
    private static extern IntPtr CommandLineToArgvW([MarshalAs(UnmanagedType.LPWStr)] string commandLine, out int count);
    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr memory);
    [DllImport("wtsapi32.dll", SetLastError = true)]
    private static extern bool WTSQueryUserToken(uint sessionId, out IntPtr token);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetExitCodeProcess(IntPtr process, out uint exitCode);
    [DllImport("userenv.dll", SetLastError = true)]
    private static extern bool CreateEnvironmentBlock(out IntPtr environment, IntPtr token, bool inherit);
    [DllImport("userenv.dll", SetLastError = true)]
    private static extern bool DestroyEnvironmentBlock(IntPtr environment);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CreateProcessAsUser(
        IntPtr token, string applicationName, StringBuilder commandLine, IntPtr processAttributes,
        IntPtr threadAttributes, bool inheritHandles, uint creationFlags, IntPtr environment,
        string currentDirectory, ref StartupInfo startupInfo, out ProcessInformation processInformation);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct StartupInfo
    {
        public int Size;
        public string Reserved, Desktop, Title;
        public int X, Y, XSize, YSize, XCountChars, YCountChars, FillAttribute, Flags;
        public short ShowWindow, Reserved2;
        public IntPtr Reserved2Pointer, StdInput, StdOutput, StdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessInformation
    {
        public IntPtr Process, Thread;
        public int ProcessId, ThreadId;
    }

    private sealed class Watcher
    {
        public int ProcessId;
        public uint SessionId;
        public DateTime Started;
        public string OwnerSid;
    }

    private static int Main(string[] args)
    {
        try
        {
            if (args.Length != 1 || !Path.IsPathRooted(args[0]))
                throw new ArgumentException("Expected the installed GraphClip directory.");
            string directory = Path.GetFullPath(args[0]);
            string script = Path.Combine(directory, "GraphClip-Watcher.ps1");
            string launcher = Path.Combine(directory, "GraphClip.exe");
            if (!File.Exists(script) || !File.Exists(launcher))
                throw new FileNotFoundException("Installed GraphClip files are missing.");

            List<Watcher> watchers = FindWatchers(script);
            Dictionary<uint, IntPtr> tokens = new Dictionary<uint, IntPtr>();
            try
            {
                foreach (Watcher watcher in watchers)
                {
                    if (!tokens.ContainsKey(watcher.SessionId))
                    {
                        IntPtr token;
                        if (!WTSQueryUserToken(watcher.SessionId, out token))
                            throw new Win32Exception(Marshal.GetLastWin32Error(), "Cannot obtain the watcher session token.");
                        tokens.Add(watcher.SessionId, token);
                    }
                    using (WindowsIdentity identity = new WindowsIdentity(tokens[watcher.SessionId]))
                    {
                        if (!String.Equals(identity.User.Value, watcher.OwnerSid, StringComparison.OrdinalIgnoreCase))
                            throw new InvalidOperationException("The watcher owner does not match the session user.");
                    }
                }

                foreach (Watcher watcher in watchers)
                {
                    using (Process process = Process.GetProcessById(watcher.ProcessId))
                    {
                        if (Math.Abs((process.StartTime.ToUniversalTime() - watcher.Started).TotalSeconds) > 1)
                            throw new InvalidOperationException("The watcher process changed during installation.");
                        process.Kill();
                        if (!process.WaitForExit(15000))
                            throw new TimeoutException("The existing GraphClip watcher did not exit.");
                    }
                }
                foreach (KeyValuePair<uint, IntPtr> session in tokens)
                    StartWatcher(session.Key, session.Value, launcher, directory, script);
            }
            finally
            {
                foreach (IntPtr token in tokens.Values)
                    CloseHandle(token);
            }
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine("GraphClip watcher restart failed: " + ex);
            EventLog.WriteEntry("Application", "GraphClip watcher restart failed: " + ex,
                EventLogEntryType.Error, 1000);
            return 1;
        }
    }

    private static List<Watcher> FindWatchers(string script)
    {
        List<Watcher> result = new List<Watcher>();
        using (ManagementObjectSearcher search = new ManagementObjectSearcher(
            "SELECT * FROM Win32_Process WHERE Name = 'pwsh.exe'"))
        using (ManagementObjectCollection processes = search.Get())
        {
            foreach (ManagementObject item in processes)
            using (item)
            {
                string command = item["CommandLine"] as string;
                if (String.IsNullOrEmpty(command) || !IsWatcherCommand(command, script))
                    continue;
                using (ManagementBaseObject owner = item.InvokeMethod("GetOwnerSid", null, null))
                {
                    if (Convert.ToUInt32(owner["ReturnValue"]) != 0 || owner["Sid"] == null)
                        throw new InvalidOperationException("Cannot determine the watcher owner.");
                    result.Add(new Watcher {
                        ProcessId = Convert.ToInt32(item["ProcessId"]),
                        SessionId = Convert.ToUInt32(item["SessionId"]),
                        Started = ManagementDateTimeConverter.ToDateTime((string)item["CreationDate"]).ToUniversalTime(),
                        OwnerSid = (string)owner["Sid"]
                    });
                }
            }
        }
        return result;
    }

    private static bool IsWatcherCommand(string command, string script)
    {
        int count;
        IntPtr argv = CommandLineToArgvW(command, out count);
        if (argv == IntPtr.Zero)
            throw new Win32Exception(Marshal.GetLastWin32Error(), "Cannot parse a process command line.");
        try
        {
            for (int i = 1; i + 1 < count; i++)
            {
                string option = Marshal.PtrToStringUni(Marshal.ReadIntPtr(argv, i * IntPtr.Size));
                if (String.Equals(option, "-File", StringComparison.OrdinalIgnoreCase) ||
                    String.Equals(option, "-f", StringComparison.OrdinalIgnoreCase))
                {
                    string path = Marshal.PtrToStringUni(Marshal.ReadIntPtr(argv, (i + 1) * IntPtr.Size));
                    return String.Equals(path, script, StringComparison.OrdinalIgnoreCase);
                }
            }
            return false;
        }
        finally { LocalFree(argv); }
    }

    private static void StartWatcher(uint sessionId, IntPtr token, string launcher, string directory, string script)
    {
        IntPtr environment;
        if (!CreateEnvironmentBlock(out environment, token, false))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "Cannot create the user's environment.");
        try
        {
            StartupInfo startup = new StartupInfo();
            startup.Size = Marshal.SizeOf(typeof(StartupInfo));
            startup.Desktop = @"winsta0\default";
            ProcessInformation process;
            DateTime started = DateTime.UtcNow.AddSeconds(-1);
            if (!CreateProcessAsUser(token, launcher, new StringBuilder("\"" + launcher + "\""), IntPtr.Zero,
                IntPtr.Zero, false, 0x00000400, environment, directory, ref startup, out process))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Cannot start GraphClip in the user session.");
            try
            {
                if (WaitForSingleObject(process.Process, 15000) != 0)
                    throw new TimeoutException("GraphClip launcher did not finish.");
                uint exitCode;
                if (!GetExitCodeProcess(process.Process, out exitCode))
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "Cannot read the launcher exit code.");
                if (exitCode != 0)
                    throw new InvalidOperationException("GraphClip launcher failed with exit code " + exitCode + ".");
            }
            finally { CloseHandle(process.Thread); CloseHandle(process.Process); }
            DateTime deadline = DateTime.UtcNow.AddSeconds(15);
            do
            {
                foreach (Watcher watcher in FindWatchers(script))
                    if (watcher.SessionId == sessionId && watcher.Started >= started)
                        return;
                Thread.Sleep(250);
            } while (DateTime.UtcNow < deadline);
            throw new TimeoutException("The new GraphClip watcher did not start.");
        }
        finally { DestroyEnvironmentBlock(environment); }
    }
}
