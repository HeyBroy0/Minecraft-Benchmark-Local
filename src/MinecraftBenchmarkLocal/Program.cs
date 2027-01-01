using System;
using System.Windows.Forms;
using MinecraftBenchmarkLocal.Services;

namespace MinecraftBenchmarkLocal;

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        ApplicationConfiguration.Initialize();
        var paths = new AppPaths();
        paths.EnsureCreated();
        var logger = new AppLogger(paths.LogFile);
        Application.Run(new MainForm(paths, logger));
    }
}
