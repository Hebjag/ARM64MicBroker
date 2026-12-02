using System.Drawing;
using System.Windows.Forms;
using Arm64MicBroker.Hubs;
using Arm64MicBroker.Services;

namespace Arm64MicBroker;

public static class Program
{
    [STAThread]
    public static void Main(string[] args)
    {
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);

        var builder = WebApplication.CreateBuilder(args);

        if (string.IsNullOrWhiteSpace(builder.Configuration["urls"]))
        {
            builder.WebHost.UseUrls("http://127.0.0.1:5000");
        }

        builder.Services.AddCors(options =>
        {
            options.AddDefaultPolicy(policy =>
            {
                policy
                    .SetIsOriginAllowed(_ => true)
                    .AllowAnyHeader()
                    .AllowAnyMethod()
                    .AllowCredentials();
            });
        });

        builder.Services.AddSignalR(options =>
        {
            options.MaximumReceiveMessageSize = 64 * 1024 * 1024;
            options.EnableDetailedErrors = true;
        });

        builder.Services.AddSingleton<AudioRecorderService>();

        var app = builder.Build();

        app.UseCors();

        app.MapGet("/", () => Results.Ok(new
        {
            name = "Arm64MicBroker",
            architecture = System.Runtime.InteropServices.RuntimeInformation.ProcessArchitecture.ToString(),
            status = "running"
        }));

        app.MapHub<MicHub>("/michub");
        app.MapHub<SpmHub>("/spmhub");
        app.MapHub<PedalHub>("/pedalhub");
        app.MapHub<DvrHub>("/dvrhub");

        try
        {
            app.StartAsync().GetAwaiter().GetResult();
        }
        catch (Exception ex)
        {
            MessageBox.Show(
                $"Could not start Swift ARM64 Mic Broker:\n\n{ex.Message}\n\nMake sure no other DeviceBroker is using port 5000.",
                "Swift ARM64 Mic Broker",
                MessageBoxButtons.OK,
                MessageBoxIcon.Error);
            return;
        }

        using var tray = new TrayApplicationContext(app);
        Application.Run(tray);
    }
}

internal sealed class TrayApplicationContext : ApplicationContext
{
    private readonly WebApplication _app;
    private readonly NotifyIcon _notifyIcon;

    public TrayApplicationContext(WebApplication app)
    {
        _app = app;

        Icon icon = SystemIcons.Application;
        string icoPath = Path.Combine(AppContext.BaseDirectory, "app.ico");
        if (File.Exists(icoPath))
        {
            icon = new Icon(icoPath);
        }

        var menu = new ContextMenuStrip();
        var statusItem = new ToolStripMenuItem("Swift ARM64 Mic Broker (127.0.0.1:5000)")
        {
            Enabled = false
        };
        var exitItem = new ToolStripMenuItem("Exit", null, (_, _) => ExitApp());

        menu.Items.Add(statusItem);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(exitItem);

        _notifyIcon = new NotifyIcon
        {
            Icon = icon,
            Text = "Swift ARM64 Mic Broker",
            ContextMenuStrip = menu,
            Visible = true
        };
    }

    private void ExitApp()
    {
        _notifyIcon.Visible = false;
        try
        {
            _app.StopAsync().GetAwaiter().GetResult();
            _app.DisposeAsync().AsTask().GetAwaiter().GetResult();
        }
        catch
        {
            // Ignore shutdown errors
        }
        ExitThread();
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _notifyIcon.Visible = false;
            _notifyIcon.Dispose();
        }
        base.Dispose(disposing);
    }
}
