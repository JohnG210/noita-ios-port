using System;
using System.Runtime.InteropServices;
using SteamKit2;

public static class Spike {
    // Anonymous logon to a Steam CM server: proves SteamKit2 networking + protobuf work under NativeAOT. No account.
    [UnmanagedCallersOnly(EntryPoint = "noitasteam_spike")]
    public static int Run() {
        try {
            DebugLog.AddListener((category, msg) => Log("sk " + category + ": " + msg));
            DebugLog.Enabled = true;
            var client = new SteamClient();
            var manager = new CallbackManager(client);
            var user = client.GetHandler<SteamUser>()!;
            int result = -1;
            bool done = false;
            manager.Subscribe<SteamClient.ConnectedCallback>(_ => { Log("connected"); user.LogOnAnonymous(); });
            manager.Subscribe<SteamClient.DisconnectedCallback>(cb => { Log("disconnected (user initiated " + cb.UserInitiated + ")"); done = true; });
            manager.Subscribe<SteamUser.LoggedOnCallback>(cb => { Log("logon " + cb.Result); result = (int)cb.Result; user.LogOff(); });
            client.Connect();
            var until = DateTime.UtcNow.AddSeconds(45);
            while (!done && DateTime.UtcNow < until) manager.RunWaitCallbacks(TimeSpan.FromSeconds(1));
            return result;
        } catch (Exception e) {
            foreach (var line in e.ToString().Split('\n')) Log(line.TrimEnd());
            return -2;
        }
    }
    static void Log(string s) => Console.Error.WriteLine("[steam-spike] " + s);
}
