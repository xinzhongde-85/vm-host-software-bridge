using System;
using System.Text;
using System.Runtime.InteropServices;
using System.ComponentModel;

public static class ClaudeHostExecNative
{
    private const uint EXTENDED_STARTUPINFO_PRESENT = 0x00080000;
    private const uint CREATE_UNICODE_ENVIRONMENT = 0x400;
    private const uint CREATE_BREAKAWAY_FROM_JOB = 0x01000000;
    private const uint CREATE_NO_WINDOW = 0x08000000;
    private const uint GENERIC_READ = 0x80000000;
    private const uint FILE_APPEND_DATA = 4;
    private const uint FILE_SHARE_READ = 1;
    private const uint FILE_SHARE_WRITE = 2;
    private const uint OPEN_EXISTING = 3;
    private const uint OPEN_ALWAYS = 4;
    private const int PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES = 0x00020009;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct STARTUPINFO
    {
        public uint cb;
        public string lpReserved, lpDesktop, lpTitle;
        public uint dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public ushort wShowWindow, cbReserved2;
        public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)] private struct STARTUPINFOEX { public STARTUPINFO StartupInfo; public IntPtr lpAttributeList; }
    [StructLayout(LayoutKind.Sequential)] private struct PROCESS_INFORMATION { public IntPtr hProcess, hThread; public uint dwProcessId, dwThreadId; }
    [StructLayout(LayoutKind.Sequential)] private struct SECURITY_ATTRIBUTES { public int nLength; public IntPtr lpSecurityDescriptor; [MarshalAs(UnmanagedType.Bool)] public bool bInheritHandle; }
    [StructLayout(LayoutKind.Sequential)] private struct SECURITY_CAPABILITIES { public IntPtr AppContainerSid, Capabilities; public uint CapabilityCount, Reserved; }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern IntPtr CreateFileW(string name, uint access, uint share, ref SECURITY_ATTRIBUTES sa, uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attribute, IntPtr value, IntPtr size, IntPtr previous, IntPtr returned);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern bool CreateProcessW(string app, StringBuilder cmd, IntPtr procAttr, IntPtr threadAttr, bool inherit, uint flags, IntPtr env, IntPtr cwd, ref STARTUPINFOEX si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool DeleteProcThreadAttributeList(IntPtr list);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool CloseHandle(IntPtr handle);
    [DllImport("userenv.dll", CharSet = CharSet.Unicode)] private static extern int CreateAppContainerProfile(string name, string display, string description, IntPtr capabilities, uint count, out IntPtr sid);
    [DllImport("userenv.dll", CharSet = CharSet.Unicode)] private static extern int DeriveAppContainerSidFromAppContainerName(string name, out IntPtr sid);
    [DllImport("kernel32.dll")] private static extern IntPtr LocalFree(IntPtr p);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool ConvertSidToStringSidW(IntPtr sid, out IntPtr text);
    [DllImport("advapi32.dll", EntryPoint = "FreeSid", ExactSpelling = true)] private static extern IntPtr FreeSid(IntPtr sid);
    private const uint TOKEN_ASSIGN_PRIMARY = 0x0001;
    private const uint TOKEN_DUPLICATE = 0x0002;
    private const uint TOKEN_QUERY = 0x0008;
    private const uint TOKEN_ADJUST_DEFAULT = 0x0080;
    private const uint DISABLE_MAX_PRIVILEGE = 0x00000001;
    private const uint SE_GROUP_ENABLED = 0x00000004;
    [StructLayout(LayoutKind.Sequential)] private struct SID_AND_ATTRIBUTES { public IntPtr Sid; public uint Attributes; }
    [DllImport("kernel32.dll")] private static extern IntPtr GetCurrentProcess();
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool CreateRestrictedToken(IntPtr existing, uint flags, uint disabledSidCount, IntPtr disabledSids, uint deletedPrivilegeCount, IntPtr deletedPrivileges, uint restrictedSidCount, IntPtr restrictedSids, out IntPtr newToken);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] private static extern bool CreateProcessAsUserW(IntPtr token, string app, StringBuilder commandLine, IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles, uint flags, IntPtr environment, string currentDirectory, ref STARTUPINFO startupInfo, out PROCESS_INFORMATION processInfo);
    private static Exception LastError(string operation) { return new Win32Exception(Marshal.GetLastWin32Error(), operation); }

    public static string GetProfileSid(string name)
    {
        IntPtr sid;
        int hr = CreateAppContainerProfile(name, name, "Claude host task worker with no network capabilities", IntPtr.Zero, 0, out sid);
        if (hr == unchecked((int)0x800700B7))
        {
            hr = DeriveAppContainerSidFromAppContainerName(name, out sid);
        }
        if (hr != 0) Marshal.ThrowExceptionForHR(hr);
        IntPtr text;
        if (!ConvertSidToStringSidW(sid, out text)) throw LastError("ConvertSidToStringSidW");
        string result = Marshal.PtrToStringUni(text);
        LocalFree(text);
        FreeSid(sid);
        return result;
    }

    public static int Start(string profile, string exe, string[] arguments, string cwd, string stdoutPath, string stderrPath, string environmentBlock)
    {
        string sidText = GetProfileSid(profile);
        var sid = new System.Security.Principal.SecurityIdentifier(sidText);
        byte[] sidBytes = new byte[sid.BinaryLength];
        sid.GetBinaryForm(sidBytes, 0);
        IntPtr sidPtr = Marshal.AllocHGlobal(sidBytes.Length);
        Marshal.Copy(sidBytes, 0, sidPtr, sidBytes.Length);
        IntPtr capsPtr = IntPtr.Zero, list = IntPtr.Zero, handleList = IntPtr.Zero, envPtr = IntPtr.Zero;
        IntPtr hIn = IntPtr.Zero, hOut = IntPtr.Zero, hErr = IntPtr.Zero;
        PROCESS_INFORMATION pi = new PROCESS_INFORMATION();
        try
        {
            var caps = new SECURITY_CAPABILITIES { AppContainerSid = sidPtr, Capabilities = IntPtr.Zero, CapabilityCount = 0, Reserved = 0 };
            capsPtr = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(SECURITY_CAPABILITIES)));
            Marshal.StructureToPtr(caps, capsPtr, false);
            IntPtr bytes = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref bytes);
            list = Marshal.AllocHGlobal(bytes);
            if (!InitializeProcThreadAttributeList(list, 1, 0, ref bytes)) throw LastError("InitializeProcThreadAttributeList");
            if (!UpdateProcThreadAttribute(list, 0, new IntPtr(PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES), capsPtr, (IntPtr)Marshal.SizeOf(typeof(SECURITY_CAPABILITIES)), IntPtr.Zero, IntPtr.Zero)) throw LastError("Set AppContainer security capabilities");
            var si = new STARTUPINFOEX();
            si.StartupInfo.cb = (uint)Marshal.SizeOf(typeof(STARTUPINFOEX));
            si.lpAttributeList = list;
            var cmd = new StringBuilder(Quote(exe));
            foreach (string arg in arguments) cmd.Append(" ").Append(Quote(arg));
            if (!String.IsNullOrEmpty(environmentBlock))
            {
                char[] environmentChars = environmentBlock.ToCharArray();
                envPtr = Marshal.AllocHGlobal((environmentChars.Length + 1) * sizeof(char));
                Marshal.Copy(environmentChars, 0, envPtr, environmentChars.Length);
                Marshal.WriteInt16(envPtr, environmentChars.Length * sizeof(char), 0);
            }
            // OpenSSH may place each forced-command session in a kill-on-close job object.
            // Break away and avoid inheriting a console so submitted AppContainer tasks survive
            // SSH disconnects without keeping the client's stdout/stderr handles open.
            uint flags = EXTENDED_STARTUPINFO_PRESENT | CREATE_BREAKAWAY_FROM_JOB | CREATE_NO_WINDOW | (envPtr == IntPtr.Zero ? 0 : CREATE_UNICODE_ENVIRONMENT);
            if (!CreateProcessW(null, cmd, IntPtr.Zero, IntPtr.Zero, false, flags, envPtr, IntPtr.Zero, ref si, out pi))
            {
                int error = Marshal.GetLastWin32Error();
                string detail = new Win32Exception(error).Message;
                throw new Win32Exception(error, "CreateProcessW AppContainer Win32Error=" + error + " Detail=" + detail + " exe=" + exe + " cmd=" + cmd + " cwd=" + cwd);
            }
            int pid = (int)pi.dwProcessId;
            return pid;
        }
        finally
        {
            if (pi.hThread != IntPtr.Zero) CloseHandle(pi.hThread);
            if (pi.hProcess != IntPtr.Zero) CloseHandle(pi.hProcess);
            if (hIn != IntPtr.Zero && hIn != new IntPtr(-1)) CloseHandle(hIn);
            if (hOut != IntPtr.Zero && hOut != new IntPtr(-1)) CloseHandle(hOut);
            if (hErr != IntPtr.Zero && hErr != new IntPtr(-1)) CloseHandle(hErr);
            if (list != IntPtr.Zero) { DeleteProcThreadAttributeList(list); Marshal.FreeHGlobal(list); }
            if (handleList != IntPtr.Zero) Marshal.FreeHGlobal(handleList);
            if (capsPtr != IntPtr.Zero) Marshal.FreeHGlobal(capsPtr);
            if (sidPtr != IntPtr.Zero) Marshal.FreeHGlobal(sidPtr);
            if (envPtr != IntPtr.Zero) Marshal.FreeHGlobal(envPtr);
        }
    }

    public static int StartNoCaps(string exe, string cwd)
    {
        var si = new STARTUPINFOEX();
        si.StartupInfo.cb = (uint)Marshal.SizeOf(typeof(STARTUPINFO));
        var cmd = new StringBuilder(Quote(exe));
        PROCESS_INFORMATION pi;
        if (!CreateProcessW(null, cmd, IntPtr.Zero, IntPtr.Zero, false, CREATE_NO_WINDOW, IntPtr.Zero, IntPtr.Zero, ref si, out pi)) throw LastError("CreateProcessW baseline");
        int pid = (int)pi.dwProcessId;
        CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
        return pid;
    }

    public static int StartHostUser(string exe, string[] arguments, string cwd)
    {
        PROCESS_INFORMATION pi = new PROCESS_INFORMATION();
        IntPtr cwdPtr = IntPtr.Zero;
        try
        {
            var startup = new STARTUPINFOEX(); startup.StartupInfo.cb = (uint)Marshal.SizeOf(typeof(STARTUPINFOEX));
            var command = new StringBuilder(Quote(exe));
            foreach (string arg in arguments) command.Append(" ").Append(Quote(arg));
            cwdPtr = Marshal.StringToHGlobalUni(cwd);
            uint flags = CREATE_BREAKAWAY_FROM_JOB | CREATE_NO_WINDOW;
            // Run with the existing non-administrator ClaudeHostExec logon token so licensed
            // host applications see the ordinary account's profile, registry and environment.
            // The caller still cannot select an executable: HostExec resolves fixed profiles.
            if (!CreateProcessW(null, command, IntPtr.Zero, IntPtr.Zero, false, flags, IntPtr.Zero, cwdPtr, ref startup, out pi))
            {
                int error = Marshal.GetLastWin32Error();
                throw new Win32Exception(error, "CreateProcessW host-user profile Win32Error=" + error + " exe=" + exe + " cmd=" + command + " cwd=" + cwd);
            }
            return (int)pi.dwProcessId;
        }
        finally
        {
            if (pi.hThread != IntPtr.Zero) CloseHandle(pi.hThread);
            if (pi.hProcess != IntPtr.Zero) CloseHandle(pi.hProcess);
            if (cwdPtr != IntPtr.Zero) Marshal.FreeHGlobal(cwdPtr);
        }
    }
    private static string Quote(string s)
    {
        if (s.Length > 0 && s.IndexOfAny(new[] { ' ', '\t', '"' }) < 0) return s;
        var b = new StringBuilder("\""); int slashes = 0;
        foreach (char c in s)
        {
            if (c == '\\') { slashes++; continue; }
            if (c == '"') { b.Append('\\', slashes * 2 + 1).Append('"'); slashes = 0; continue; }
            if (slashes > 0) { b.Append('\\', slashes); slashes = 0; }
            b.Append(c);
        }
        if (slashes > 0) b.Append('\\', slashes * 2);
        b.Append('"'); return b.ToString();
    }
}
