// C# 5 for the .NET Framework 4.8 compiler included with Windows 10.
using System;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

internal static class ServerLauncher
{
    private static int Main(string[] args)
    {
        string directory = null;
        try
        {
            // The child shares our console and handles these events itself.
            Console.CancelKeyPress += delegate(object sender, ConsoleCancelEventArgs e) { e.Cancel = true; };
            OwnProcessTree();

            string root = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (!Path.IsPathRooted(root)) throw new IOException();
            string path = Path.Combine(root, "PacerServer-" + Guid.NewGuid().ToString("N"));
            directory = Directory.CreateDirectory(path).FullName;
            using (var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("Pacer.zip"))
            using (var payload = new ZipArchive(stream, ZipArchiveMode.Read))
                payload.ExtractToDirectory(directory);

            // Preserve the original working directory, inherited pipes and environment.
            var start = new ProcessStartInfo(Path.Combine(directory, "pacer-server.exe")) {
                UseShellExecute = false,
                Arguments = args.Length == 0 ? "--manage" : String.Join(" ", Array.ConvertAll(args, Quote))
            };
            using (Process child = Process.Start(start))
            {
                child.WaitForExit();
                return child.ExitCode;
            }
        }
        catch (Exception)
        {
            Console.Error.WriteLine("Cannot unpack or start Pacer Server. Check free space and write access to Local AppData, then verify SHA256SUMS.");
            if (args.Length == 0 && !Console.IsInputRedirected)
            {
                Console.Error.WriteLine("Press Enter to close.");
                Console.ReadLine();
            }
            return 1;
        }
        finally
        {
            if (directory != null) CleanUp(directory);
        }
    }

    // Double backslashes before a quote, including the closing delimiter.
    private static string Quote(string arg)
    {
        var text = new StringBuilder().Append('"');
        int slashes = 0;
        foreach (char ch in arg)
        {
            if (ch == '\\') { slashes++; continue; }
            text.Append('\\', ch == '"' ? 2 * slashes + 1 : slashes);
            text.Append(ch);
            slashes = 0;
        }
        return text.Append('\\', 2 * slashes).Append('"').ToString();
    }

    private static void CleanUp(string directory)
    {
        for (int attempt = 0; attempt < 5; attempt++)
        {
            try { Directory.Delete(directory, true); return; }
            catch (DirectoryNotFoundException) { return; }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            Thread.Sleep(100);
        }
        Console.Error.WriteLine("Pacer Server could not remove its temporary files in Local AppData.");
    }

    // Join before starting the server so even a forced launcher termination
    // cannot leave an orphan listener. The non-inherited job handle belongs
    // to this process until Windows closes it at process exit.
    private static void OwnProcessTree()
    {
        IntPtr job = CreateJobObjectW(IntPtr.Zero, null);
        var limits = new ExtendedLimits { LimitFlags = 0x2000 }; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        if (job == IntPtr.Zero ||
            !SetInformationJobObject(job, 9, ref limits, Marshal.SizeOf(typeof(ExtendedLimits))) ||
            !AssignProcessToJobObject(job, GetCurrentProcess()))
            throw new InvalidOperationException();
    }

    // JOBOBJECT_EXTENDED_LIMIT_INFORMATION on Windows x64.
    [StructLayout(LayoutKind.Sequential)]
    private struct ExtendedLimits
    {
        public long ProcessTime, JobTime;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSet, MaximumWorkingSet;
        public uint ActiveProcesses;
        public UIntPtr Affinity;
        public uint PriorityClass, SchedulingClass;
        public ulong Reads, Writes, Other, ReadBytes, WriteBytes, OtherBytes;
        public UIntPtr ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern IntPtr CreateJobObjectW(IntPtr attributes, string name);
    [DllImport("kernel32.dll")]
    private static extern bool SetInformationJobObject(IntPtr job, int infoClass, ref ExtendedLimits limits, int size);
    [DllImport("kernel32.dll")]
    private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();
}
