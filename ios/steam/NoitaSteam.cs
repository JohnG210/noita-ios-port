// Steam for noita-ios: sign-in and Workshop mods, through SteamKit2 (NativeAOT static library, see README.md).
// Adapted from the RimWorld port's workshop/Session.cs + Downloads.cs (same SteamKit2 3.4.0).
//
// The app (glue/launcher.m) drives it through the C entry points at the bottom:
//   noita_steam_start(dir, account, token)  connect; sign in with the remembered login (from the iOS Keychain,
//                                           kept by the app) or offer a QR code
//   noita_steam_status(buf, len)            JSON snapshot for the setup screen
//   noita_steam_take_login(...)             a new sign-in, once, for the app to store in the Keychain
//   noita_steam_password / _code / _qr / _sign_out / _sync_mods / _stop
// Tokens never go to a file or the log. Workshop: one-way download of the account's subscriptions into the game's
// mods folder (new mods arrive disabled: Noita lists them, the player enables them). Nothing is ever uploaded,
// unsubscribed or deleted; a local mod with the same folder name is left alone.
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;
using SteamKit2;
using SteamKit2.Authentication;
using SteamKit2.CDN;
using SteamKit2.Internal;

public static class NoitaSteam
{
    const uint App = 881100;  // Noita; its Workshop items live in the app's own depot
    const EOSType OsType = EOSType.Linux6x;  // as in the RimWorld port: "Unknown" gets TryAnotherCM from some servers

    static readonly object gate = new object();
    static SteamClient? client;
    static CallbackManager? manager;
    static SteamUser? user;
    static SteamApps? apps;
    static SteamContent? content;
    static PublishedFile? published;
    static Cloud? cloud;
    static Client? cdn;
    static Machine? machine;
    static string dir = "";

    static volatile string state = "off";  // off, connecting, signed_out, authenticating, approve, logging_on, online
    static volatile string qr = "", message = "", account = "", progress = "", codePrompt = "";
    static volatile bool connected, busy, dropLogin, cloudConflict;
    static volatile int partialUpload;
    // Result of CloudCheck: "", "checking", "same", "phone" (only the phone changed), "cloud" (only Steam Cloud changed),
    // "both", "none" (no save anywhere), "error"; cloudNewest is the cloud save's newest file time (local, readable).
    static volatile string cloudCheck = "", cloudNewest = "";  // files committed by an upload that then failed
    static string? rememberedAccount, rememberedToken;  // what the app passed in (from its Keychain)
    static string? newAccount, newToken;                // a fresh sign-in for the app to store
    static CancellationTokenSource? authCancel;
    static CancellationTokenSource? passwordAuth;  // set while a password sign-in waits for approval or a code
    static TaskCompletionSource<string>? codeSource;
    static uint cellId;
    static byte[]? depotKey;
    static List<Server>? servers;
    static int logOnAttempts;
    static volatile bool moved;

    static void Log(string s) => Console.Error.WriteLine("[steam] " + s);

    sealed class Machine : IMachineInfoProvider
    {
        readonly byte[] guid;
        public Machine(string file)
        {
            if (File.Exists(file) && new FileInfo(file).Length == 16) guid = File.ReadAllBytes(file);
            else { guid = RandomNumberGenerator.GetBytes(16); File.WriteAllBytes(file, guid); }
        }
        public uint LoginId => BitConverter.ToUInt32(guid, 0);
        public byte[] GetMachineGuid() => guid;
        public byte[] GetMacAddress() => guid.Take(6).ToArray();
        public byte[] GetDiskId() => guid.Reverse().ToArray();
    }

    // ---- connection and sign-in ----

    static void Start(string privateDir, string? acct, string? token)
    {
        lock (gate)
        {
            dir = privateDir;
            Directory.CreateDirectory(dir);
            rememberedAccount = string.IsNullOrEmpty(acct) ? null : acct;
            rememberedToken = string.IsNullOrEmpty(token) ? null : token;
            if (client == null)
            {
                machine = new Machine(Path.Combine(dir, "machine"));
                var config = SteamConfiguration.Create(b => b.WithMachineInfoProvider(machine)
                    .WithProtocolTypes(ProtocolTypes.WebSocket | ProtocolTypes.Tcp)
                    .WithServerListProvider(new SteamKit2.Discovery.FileStorageServerListProvider(Path.Combine(dir, "servers"))));
                client = new SteamClient(config);
                manager = new CallbackManager(client);
                user = client.GetHandler<SteamUser>();
                apps = client.GetHandler<SteamApps>();
                content = client.GetHandler<SteamContent>();
                published = client.GetHandler<SteamUnifiedMessages>()!.CreateService<PublishedFile>();
                cloud = client.GetHandler<SteamUnifiedMessages>()!.CreateService<Cloud>();
                cdn = new Client(client);
                manager.Subscribe<SteamClient.ConnectedCallback>(OnConnected);
                manager.Subscribe<SteamClient.DisconnectedCallback>(OnDisconnected);
                manager.Subscribe<SteamUser.LoggedOnCallback>(OnLoggedOn);
                manager.Subscribe<SteamUser.LoggedOffCallback>(cb => { Log("signed off by Steam: " + cb.Result); state = "signed_out"; message = "Steam signed this session off (" + cb.Result + ")."; });
                new Thread(() =>
                {
                    while (true)
                    {
                        try { manager.RunWaitCallbacks(TimeSpan.FromMilliseconds(200)); }
                        catch (Exception e) { Log("callback failed: " + e.GetType().Name + ": " + e.Message); }
                    }
                }) { IsBackground = true, Name = "SteamKit2" }.Start();
            }
            if (!connected && state != "connecting")
            {
                state = "connecting";
                message = "";
                client.Connect();
            }
            else if (connected && state == "signed_out" && rememberedToken != null)
            {
                LogOn(rememberedAccount!, rememberedToken);
            }
        }
    }

    static void OnConnected(SteamClient.ConnectedCallback _)
    {
        connected = true;
        message = "";  // logOnAttempts resets only on a successful sign-in, so reconnects can't make retries endless
        bool signingIn = passwordAuth != null;
        Log("connected; a sign-in is remembered: " + (rememberedToken != null ? "yes" : "no") + (signingIn ? "; a password sign-in is under way" : ""));
        if (rememberedToken != null) LogOn(rememberedAccount!, rememberedToken);
        else if (signingIn) { state = codePrompt.Length > 0 ? "authenticating" : "approve"; message = ""; }  // polling goes on
        else { state = "signed_out"; StartQr(); }
    }

    static void OnDisconnected(SteamClient.DisconnectedCallback cb)
    {
        connected = false;
        // A password sign-in waiting for approval or a code survives a server move (its polling goes through whichever
        // connection is current); a QR code is tied to the connection and is made anew.
        if (passwordAuth == null) CancelAuth();
        Log("disconnected" + (cb.UserInitiated ? " (asked for)" : ""));
        if (!cb.UserInitiated)
        {
            if (passwordAuth == null) state = "connecting";
            message = moved ? "" : "The connection to Steam was lost, reconnecting...";  // a server move is routine
            moved = false;
            Task.Delay(3000).ContinueWith(_ => { lock (gate) { if (!connected) client!.Connect(); } });
        }
        else state = "off";
    }

    static void OnLoggedOn(SteamUser.LoggedOnCallback cb)
    {
        if (state != "logging_on")
        {
            // Not an answer to a sign-in of ours: Steam telling a not-yet-signed-in connection to move to another
            // server (TryAnotherCM). The disconnect that follows reconnects; nothing remembered is touched.
            Log("Steam moved the connection (" + cb.Result + "); reconnecting");
            moved = true;
            return;
        }
        if (cb.Result == EResult.OK)
        {
            logOnAttempts = 0;
            cellId = cb.CellID;
            state = "online";
            message = "";
            Log("signed in (account " + client!.SteamID!.AccountID + ")");  // the number, never the name or token
            return;
        }
        Log("sign-in refused: " + cb.Result + " / " + cb.ExtendedResult);
        // Only answers that mean the token itself is no good drop it; anything else (rate limits, server trouble, no
        // connection) keeps it for a later try.
        bool badToken = cb.Result is EResult.InvalidPassword or EResult.AccessDenied or EResult.Expired or EResult.Revoked
            or EResult.InvalidSignature or EResult.AccountDisabled or EResult.AccountNotFound or EResult.InvalidLoginAuthCode
            or EResult.AccountLogonDenied or EResult.AccountLoginDeniedNeedTwoFactor;
        if (!badToken && rememberedToken != null)
        {
            if (logOnAttempts < 6)
            {
                logOnAttempts++;
                message = "Steam did not take it just now (" + cb.Result + "), trying again...";
                Task.Delay(1500 * logOnAttempts).ContinueWith(_ => { if (connected && rememberedToken != null && state == "logging_on") LogOn(rememberedAccount!, rememberedToken); });
                return;
            }
            state = "signed_out";
            message = "Steam is not taking sign-ins right now (" + cb.Result + "). Your sign-in is kept; try again later.";
            return;
        }
        // A remembered login Steam no longer takes (expired, revoked, password changed): the app drops it.
        rememberedAccount = rememberedToken = null;
        dropLogin = true;
        account = "";
        state = "signed_out";
        message = "Steam did not accept the sign-in (" + cb.Result + "); please sign in again.";
        StartQr();
    }

    static void LogOn(string acct, string token)
    {
        account = acct;
        state = "logging_on";
        user!.LogOn(new SteamUser.LogOnDetails
        {
            Username = acct,
            AccessToken = token,
            ShouldRememberPassword = true,
            LoginID = machine!.LoginId,
            ClientOSType = OsType,
        });
    }

    static AuthSessionDetails Details(string? acct = null, string? password = null) => new AuthSessionDetails
    {
        Username = acct,
        Password = password,
        IsPersistentSession = true,
        DeviceFriendlyName = "Noita (iPhone)",
        ClientOSType = OsType,
        Authenticator = acct != null ? new Guard() : null,  // a QR code is approved by scanning; Guard is for passwords
    };

    static void CancelAuth()
    {
        authCancel?.Cancel();
        authCancel = null;
        passwordAuth = null;
        codeSource?.TrySetCanceled();
        codeSource = null;
        codePrompt = "";
    }

    static void StartQr()
    {
        CancelAuth();
        if (!connected) return;
        var cancel = authCancel = new CancellationTokenSource();
        Task.Run(async () =>
        {
            try
            {
                QrAuthSession session = await client!.Authentication.BeginAuthSessionViaQRAsync(Details());
                qr = session.ChallengeURL;
                Log("QR code ready");
                session.ChallengeURLChanged = () => qr = session.ChallengeURL;
                Signed(await session.PollingWaitForResultAsync(cancel.Token));
            }
            catch (Exception e) when (cancel.IsCancellationRequested || e is OperationCanceledException) { }
            catch (Exception e)
            {
                Log("QR sign-in failed: " + e.GetType().Name + ": " + e.Message);
                qr = "";
                if (state == "signed_out") message = "The QR sign-in failed: " + e.Message;
            }
        });
    }

    static void SignInWithPassword(string acct, string password)
    {
        CancelAuth();
        qr = "";
        var cancel = authCancel = passwordAuth = new CancellationTokenSource();
        state = "authenticating";
        message = "";
        Log("password sign-in started");
        Task.Run(async () =>
        {
            try
            {
                CredentialsAuthSession session = await client!.Authentication.BeginAuthSessionViaCredentialsAsync(Details(acct.Trim(), password));
                AuthPollResult result;
                while (true)
                {
                    try { result = await session.PollingWaitForResultAsync(cancel.Token); break; }
                    catch (Exception e) when (!cancel.IsCancellationRequested && !(e is AuthenticationException))
                    {
                        // The connection dropped mid-poll (server move): wait for the next one and poll again.
                        Log("password sign-in: polling interrupted (" + e.GetType().Name + "), waiting for the connection");
                        for (int i = 0; i < 60 && !connected && !cancel.IsCancellationRequested; i++) await Task.Delay(500);
                        if (!connected) throw;
                    }
                }
                passwordAuth = null;
                Signed(result);
            }
            catch (Exception e) when (cancel.IsCancellationRequested || e is OperationCanceledException) { passwordAuth = null; }
            catch (Exception e)
            {
                passwordAuth = null;
                Log("password sign-in failed: " + e.GetType().Name);
                state = "signed_out";
                message = e is AuthenticationException a && a.Result == EResult.InvalidPassword ? "Wrong account name or password." : "Signing in failed: " + e.Message;
                StartQr();
            }
        });
    }

    static void Signed(AuthPollResult result)
    {
        Log("sign-in approved; signing in");
        codePrompt = "";
        lock (gate) { newAccount = result.AccountName; newToken = result.RefreshToken; dropLogin = false; }
        rememberedAccount = result.AccountName;
        rememberedToken = result.RefreshToken;
        qr = "";
        LogOn(result.AccountName, result.RefreshToken);
    }

    static void SignOut()
    {
        Log("signed out; the app deletes the remembered sign-in");
        rememberedAccount = rememberedToken = null;
        dropLogin = true;
        account = "";
        depotKey = null;
        if (connected && state == "online") user!.LogOff();
        state = "signed_out";
        message = "";
        if (connected) StartQr();
    }

    sealed class Guard : IAuthenticator
    {
        public Task<string> GetDeviceCodeAsync(bool wrong) => Ask((wrong ? "That code was wrong. " : "") + "Enter the code from the Steam Mobile Authenticator (Steam app):");
        public Task<string> GetEmailCodeAsync(string email, bool wrong) => Ask((wrong ? "That code was wrong. " : "") + "Enter the code Steam sent to " + email + ":");
        public Task<bool> AcceptDeviceConfirmationAsync()
        {
            state = "approve";  // "approve the sign-in in the Steam app"
            return Task.FromResult(true);
        }
        static Task<string> Ask(string prompt)
        {
            var source = new TaskCompletionSource<string>();
            codeSource = source;
            codePrompt = prompt;
            state = "authenticating";
            return source.Task;
        }
    }

    // ---- Workshop ----

    static void RequireOnline()
    {
        if (state != "online" || client?.SteamID == null) throw new InvalidOperationException("Not signed in to Steam.");
    }

    static async Task<List<PublishedFileDetails>> Subscriptions()
    {
        RequireOnline();
        var all = new List<PublishedFileDetails>();
        uint total = 0;
        for (uint page = 1; page <= 50; page++)
        {
            var response = await published!.GetUserFiles(new CPublishedFile_GetUserFiles_Request
            {
                steamid = client!.SteamID!.ConvertToUInt64(), appid = App, type = "mysubscriptions", page = page, numperpage = 100,
            });
            if (response.Result != EResult.OK) throw new Exception("Reading the subscriptions failed: " + response.Result);
            var got = response.Body.publishedfiledetails;
            total = response.Body.total;
            all.AddRange(got);
            if (got.Count < 100 || all.Count >= total) break;
        }
        Log("subscriptions: " + all.Count + " of " + total);
        if (all.Count < total) throw new Exception("Steam listed only " + all.Count + " of " + total + " subscriptions; nothing was changed.");
        return all;
    }

    static async Task<byte[]> DepotKey()
    {
        if (depotKey == null)
        {
            var key = await apps!.GetDepotDecryptionKey(App, App);
            if (key.Result != EResult.OK) throw new Exception("This account may not download Noita's Workshop content (" + key.Result + ").");
            depotKey = key.DepotKey;
        }
        return depotKey;
    }

    static async Task<List<Server>> Servers()
    {
        if (servers == null || servers.Count == 0)
        {
            IReadOnlyCollection<Server> found;
            try { found = await content!.GetServersForSteamPipe(cellId); }
            catch (Exception) { found = await ContentServerDirectoryService.LoadAsync(client!.Configuration, cellId, CancellationToken.None); }
            var usable = found.Where(s => (s.Type == "SteamCache" || s.Type == "CDN") && (s.AllowedAppIds == null || s.AllowedAppIds.Length == 0 || s.AllowedAppIds.Contains(App)))
                .OrderBy(s => s.Type == "SteamCache" ? 0 : 1).ThenBy(s => s.WeightedLoad).ToList();
            servers = usable.Count > 0 ? usable : found.ToList();
        }
        return servers;
    }

    static readonly Dictionary<string, (string token, DateTime until)> cdnTokens = new();
    static async Task<string?> CdnToken(Server server)
    {
        if (server.Type != "CDN" || string.IsNullOrEmpty(server.Host)) return null;
        lock (cdnTokens) if (cdnTokens.TryGetValue(server.Host, out var k) && k.until > DateTime.UtcNow.AddMinutes(2)) return k.token;
        var answer = await content!.GetCDNAuthToken(App, App, server.Host);
        if (answer.Result != EResult.OK) return null;
        lock (cdnTokens) cdnTokens[server.Host] = (answer.Token, answer.Expiration);
        return answer.Token;
    }

    // Folder names a mod may have (its Lua refers to "mods/<name>/..."): plain names only.
    internal static bool SafeName(string n) => n.Length > 0 && n.Length <= 100 && n.All(c => char.IsLetterOrDigit(c) || c == '_' || c == '-' || c == '.') && !n.StartsWith(".");

    // The folder name the mod expects: Noita's Workshop uploader stores it in mod_id.txt.
    internal static string FolderNameFor(string staged, ulong id)
    {
        string f = Path.Combine(staged, "mod_id.txt");
        if (File.Exists(f))
        {
            string n = File.ReadAllText(f).Trim();
            if (SafeName(n)) return n;
        }
        // Older uploads have no mod_id.txt: the name the mod's own files use in "mods/<name>/..." paths, if they agree.
        var counts = new Dictionary<string, int>();
        foreach (string file in Directory.EnumerateFiles(staged, "*.*", SearchOption.AllDirectories))
        {
            if (!file.EndsWith(".lua", StringComparison.OrdinalIgnoreCase) && !file.EndsWith(".xml", StringComparison.OrdinalIgnoreCase)) continue;
            if (new FileInfo(file).Length > 2_000_000) continue;
            foreach (System.Text.RegularExpressions.Match m in System.Text.RegularExpressions.Regex.Matches(File.ReadAllText(file), @"mods/([A-Za-z0-9_.\-]+)/"))
            {
                string n = m.Groups[1].Value;
                if (SafeName(n)) counts[n] = counts.GetValueOrDefault(n) + 1;
            }
        }
        if (counts.Count > 0)
        {
            var best = counts.OrderByDescending(kv => kv.Value).First();
            if (counts.Count == 1 || best.Value >= 3 * counts.Where(kv => kv.Key != best.Key).Max(kv => kv.Value)) return best.Key;
        }
        return "workshop_" + id;  // the mod never names its own folder, so the name doesn't matter to it
    }

    // mods/<name>/.workshop records what we installed: id, manifest, time_updated, title.
    internal static Dictionary<string, (ulong id, ulong manifest, uint updated)> Installed(string mods)
    {
        var found = new Dictionary<string, (ulong, ulong, uint)>();
        if (!Directory.Exists(mods)) return found;
        foreach (string d in Directory.GetDirectories(mods))
        {
            string marker = Path.Combine(d, ".workshop");
            if (!File.Exists(marker)) continue;
            string[] l = File.ReadAllLines(marker);
            if (l.Length >= 3 && ulong.TryParse(l[0], out ulong id) && ulong.TryParse(l[1], out ulong m) && uint.TryParse(l[2], out uint u))
                found[Path.GetFileName(d)] = (id, m, u);
        }
        return found;
    }

    static async Task SyncMods(string mods)
    {
        Directory.CreateDirectory(mods);
        List<PublishedFileDetails> subs = await Subscriptions();
        var installed = Installed(mods);
        int added = 0, updated = 0, current = 0, skipped = 0, failed = 0, n = 0;
        var notes = new List<string>();
        foreach (PublishedFileDetails d in subs)
        {
            n++;
            string title = string.IsNullOrWhiteSpace(d.title) ? d.publishedfileid.ToString() : d.title.Trim();
            var mine = installed.FirstOrDefault(kv => kv.Value.id == d.publishedfileid);
            if (mine.Key != null && mine.Value.manifest == d.hcontent_file && mine.Value.updated == d.time_updated)
            {
                current++;
                continue;
            }
            progress = "Workshop " + n + "/" + subs.Count + ": " + title;
            try
            {
                string result = await Install(d, title, mods, mine.Key);
                if (result == "added") added++;
                else if (result == "updated") updated++;
                else { skipped++; notes.Add(title + ": " + result); }
            }
            catch (Exception e)
            {
                failed++;
                notes.Add(title + ": " + e.Message);
                Log("Workshop " + d.publishedfileid + " failed: " + e.GetType().Name + ": " + e.Message);
            }
        }
        progress = subs.Count + " subscribed: " + added + " new, " + updated + " updated, " + current + " up to date" +
                   (skipped > 0 ? ", " + skipped + " skipped" : "") + (failed > 0 ? ", " + failed + " failed" : "") +
                   (added + updated > 0 ? ". Restart Noita to load them" + (added > 0 ? "; new mods start off: enable them in the Mods menu." : ".") : ".");
        if (notes.Count > 0) progress += "\n" + string.Join("\n", notes.Take(6));
        Log(progress.Replace("\n", " | "));
    }

    static async Task<string> Install(PublishedFileDetails d, string title, string mods, string? existingName)
    {
        ulong id = d.publishedfileid;
        string stage = Path.Combine(dir, "stage", id.ToString());
        if (Directory.Exists(stage)) Directory.Delete(stage, true);
        Directory.CreateDirectory(stage);
        try
        {
            Log("Workshop " + id + ": " + (d.hcontent_file != 0 ? "depot manifest " + d.hcontent_file : "file " + (d.file_url ?? "-")));
            if (d.hcontent_file != 0) await FromDepot(d.hcontent_file, stage);
            else if (!string.IsNullOrEmpty(d.file_url)) await FromUrl(d.file_url, stage);
            else return "the Workshop gives no content for it";
            // Some items wrap the mod in one folder.
            string root = stage;
            if (!File.Exists(Path.Combine(root, "mod.xml")))
            {
                var subdirs = Directory.GetDirectories(root);
                if (Directory.GetFiles(root).Length == 0 && subdirs.Length == 1 && File.Exists(Path.Combine(subdirs[0], "mod.xml"))) root = subdirs[0];
                else return "no mod.xml in it";
            }
            string name = existingName ?? FolderNameFor(root, id);
            string target = Path.Combine(mods, name);
            Log("Workshop " + id + " -> mods/" + name + " (" + Directory.GetFiles(root, "*", SearchOption.AllDirectories).Length + " files)");
            if (Directory.Exists(target) && existingName == null)
                return "mods/" + name + " is already a mod you installed yourself; left alone";
            File.WriteAllLines(Path.Combine(root, ".workshop"), new[] { id.ToString(), d.hcontent_file.ToString(), d.time_updated.ToString(), title });
            // Replace: the old copy steps aside and comes back if the move fails.
            string old = Path.Combine(dir, "old", name);
            if (Directory.Exists(old)) Directory.Delete(old, true);
            Directory.CreateDirectory(Path.GetDirectoryName(old)!);
            bool had = Directory.Exists(target);
            if (had) Directory.Move(target, old);
            try { Directory.Move(root, target); }
            catch
            {
                if (had && !Directory.Exists(target)) Directory.Move(old, target);
                throw;
            }
            if (had) Directory.Delete(old, true);
            return had ? "updated" : "added";
        }
        finally
        {
            try { if (Directory.Exists(stage)) Directory.Delete(stage, true); } catch { }
        }
    }

    // As the Steam client does it: the item is a manifest in Noita's depot; its chunks come from Steam's CDN.
    static async Task FromDepot(ulong manifestId, string folder)
    {
        byte[] key = await DepotKey();
        List<Server> list = await Servers();
        ulong code = await content!.GetManifestRequestCode(App, App, manifestId, "public");
        DepotManifest? manifest = null;
        Server? chunkServer = null;
        Exception? last = null;
        foreach (Server server in list.Take(10))
        {
            try
            {
                manifest = await cdn!.DownloadManifestAsync(App, manifestId, code, server, key, null, await CdnToken(server));
                chunkServer = server;
                break;
            }
            catch (Exception e) { last = e; }
        }
        if (manifest == null || chunkServer == null) throw new Exception("The manifest could not be downloaded: " + last?.Message);
        if (manifest.FilenamesEncrypted) manifest.DecryptFilenames(key);
        var files = manifest.Files ?? new List<DepotManifest.FileData>();
        long total = files.Sum(f => (long)f.TotalSize);
        if (total > 1024L * 1024 * 1024) throw new Exception("too large (" + total / 1048576 + " MB)");
        string root = Path.GetFullPath(folder);
        var jobs = new List<(string path, DepotManifest.ChunkData chunk)>();
        foreach (var file in files)
        {
            string path = Path.GetFullPath(Path.Combine(root, file.FileName.Replace('\\', '/').TrimStart('/')));
            if (!path.StartsWith(root + "/", StringComparison.Ordinal)) throw new Exception("bad file name in the manifest: " + file.FileName);
            if ((file.Flags & EDepotFileFlag.Directory) != 0) { Directory.CreateDirectory(path); continue; }
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            using (var s = new FileStream(path, FileMode.Create, FileAccess.Write)) s.SetLength((long)file.TotalSize);
            foreach (var chunk in file.Chunks) jobs.Add((path, chunk));
        }
        using var limit = new SemaphoreSlim(8);
        int next = 0;
        await Task.WhenAll(jobs.Select(async job =>
        {
            await limit.WaitAsync();
            try
            {
                byte[] buffer = new byte[job.chunk.UncompressedLength];
                int written = -1, start = Interlocked.Increment(ref next);
                Exception? failure = null;
                for (int attempt = 0; attempt < 5 && written < 0; attempt++)
                {
                    Server server = attempt == 0 ? chunkServer : list[(start + attempt) % Math.Min(list.Count, 10)];
                    try { written = await cdn!.DownloadDepotChunkAsync(App, job.chunk, server, buffer, key, null, await CdnToken(server)); }
                    catch (Exception e) { failure = e; }
                }
                if (written < 0) throw new Exception("A chunk could not be downloaded: " + failure?.Message);
                using SafeFileHandle h = File.OpenHandle(job.path, FileMode.Open, FileAccess.Write, FileShare.Write);
                RandomAccess.Write(h, new ReadOnlySpan<byte>(buffer, 0, written), (long)job.chunk.Offset);
            }
            finally { limit.Release(); }
        }));
    }

    // An old item that is a single file (a zip of the mod).
    static async Task FromUrl(string url, string folder)
    {
        if (!url.StartsWith("https://", StringComparison.OrdinalIgnoreCase)) throw new Exception("not an https download");
        string zip = Path.Combine(folder, "..", Path.GetFileName(folder) + ".zip");
        using (var http = new HttpClient { Timeout = TimeSpan.FromMinutes(10) })
        using (var response = await http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead))
        {
            response.EnsureSuccessStatusCode();
            using var source = await response.Content.ReadAsStreamAsync();
            using var target = File.Create(zip);
            byte[] buf = new byte[81920];
            long got = 0;
            int n;
            while ((n = await source.ReadAsync(buf)) > 0)
            {
                got += n;
                if (got > 1024L * 1024 * 1024) throw new Exception("too large");
                await target.WriteAsync(buf.AsMemory(0, n));
            }
        }
        try { System.IO.Compression.ZipFile.ExtractToDirectory(zip, folder); }  // .NET refuses entries outside folder
        finally { File.Delete(zip); }
    }

    // ---- Steam Cloud (read-only listing for now) ----

    internal sealed class CloudFile { public string Name = ""; public long Size; public string Sha1 = ""; public DateTime TimeUtc; }

    static async Task<List<CloudFile>> CloudFiles()
    {
        RequireOnline();
        var all = new List<CloudFile>();
        try
        {
            for (uint start = 0; ; )
            {
                var r = await cloud!.EnumerateUserFiles(new CCloud_EnumerateUserFiles_Request { appid = App, extended_details = true, count = 500, start_index = start });
                if (r.Result != EResult.OK) throw new InvalidOperationException("Steam answered " + r.Result);
                foreach (var f in r.Body.files)
                    all.Add(new CloudFile { Name = f.filename, Size = (long)f.file_size, Sha1 = (f.file_sha ?? "").ToLowerInvariant(), TimeUtc = DateTimeOffset.FromUnixTimeSeconds((long)f.timestamp).UtcDateTime });
                start += (uint)r.Body.files.Count;
                if (r.Body.files.Count == 0 || start >= r.Body.total_files) break;
            }
            Log("Steam Cloud: " + all.Count + " files (EnumerateUserFiles)");
            return all;
        }
        catch (Exception e) { Log("Steam Cloud: EnumerateUserFiles failed (" + e.GetType().Name + ": " + e.Message + "); trying the changelist"); }
        var ch = await cloud!.GetAppFileChangelist(new CCloud_GetAppFileChangelist_Request { appid = App, synced_change_number = 0 });
        if (ch.Result != EResult.OK) throw new InvalidOperationException("Steam answered " + ch.Result);
        all.Clear();
        foreach (var f in ch.Body.files)
        {
            string prefix = f.path_prefix_index < ch.Body.path_prefixes.Count ? ch.Body.path_prefixes[(int)f.path_prefix_index] : "";
            all.Add(new CloudFile { Name = prefix + f.file_name, Size = f.raw_file_size, Sha1 = Convert.ToHexString(f.sha_file ?? Array.Empty<byte>()).ToLowerInvariant(), TimeUtc = DateTimeOffset.FromUnixTimeSeconds((long)f.time_stamp).UtcDateTime });
        }
        Log("Steam Cloud: " + all.Count + " files (changelist)");
        return all;
    }

    // Read-only: what the account's Noita cloud holds, summarised by folder (no names of individual files beyond a
    // few examples, nothing downloaded, nothing written).
    static async Task CloudProbe()
    {
        List<CloudFile> files = await CloudFiles();
        long total = files.Sum(f => f.Size);
        Log("Steam Cloud probe: " + files.Count + " files, " + (total / 1024) + " KB, newest " +
            (files.Count > 0 ? files.Max(f => f.TimeUtc).ToString("u") : "-") + ", oldest " + (files.Count > 0 ? files.Min(f => f.TimeUtc).ToString("u") : "-"));
        foreach (var g in files.GroupBy(f =>
                 {
                     string n = f.Name.Replace('\\', '/');
                     var parts = n.Split('/');
                     return string.Join("/", parts.Take(Math.Min(parts.Length - 1, 4)));
                 }).OrderByDescending(g => g.Count()).Take(25))
            Log("  " + g.Key + "/ : " + g.Count() + " files, " + (g.Sum(f => f.Size) / 1024) + " KB, newest " + g.Max(f => f.TimeUtc).ToString("u"));
        foreach (var f in files.OrderByDescending(f => f.TimeUtc).Take(8))
            Log("  recent: " + f.Name + " (" + f.Size + " B, " + f.TimeUtc.ToString("u") + ")");
        progress = "Steam Cloud: " + files.Count + " files, " + (total / 1048576.0).ToString("0.0") + " MB.";
    }

    // ---- Steam Cloud save download (download-only; applied by the app at the next start) ----

    const string CloudSavePrefix = "%WinAppDataLocalLow%Nolla_Games_Noita/save00/";

    // A cloud key below save00 -> its relative path, or null if it isn't a plain, safe path.
    internal static string? SaveRelative(string key)
    {
        string k = key.Replace('\\', '/');
        if (!k.StartsWith(CloudSavePrefix, StringComparison.OrdinalIgnoreCase)) return null;
        string rel = k.Substring(CloudSavePrefix.Length);
        if (rel.Length == 0 || rel.Length > 300) return null;
        foreach (string seg in rel.Split('/'))
            if (seg.Length == 0 || seg == "." || seg == ".." || seg.IndexOfAny(new[] { ':', '\0' }) >= 0) return null;
        return rel;
    }

    static async Task<byte[]> CloudDownload(string key, long expected)
    {
        const long Limit = 64L * 1024 * 1024;
        var r = await cloud!.ClientFileDownload(new CCloud_ClientFileDownload_Request { appid = App, filename = key });
        if (r.Result != EResult.OK) throw new InvalidOperationException("Steam answered " + r.Result);
        var b = r.Body;
        if (b.encrypted) throw new InvalidOperationException("Steam sent the file encrypted");
        if (b.file_size > Limit || b.raw_file_size > Limit) throw new InvalidOperationException("file too large");
        if (b.raw_file_size == 0 && string.IsNullOrEmpty(b.url_host)) return Array.Empty<byte>();
        using var http = new HttpClient { Timeout = TimeSpan.FromMinutes(5) };
        var req = new HttpRequestMessage(HttpMethod.Get, "https://" + b.url_host + b.url_path);
        foreach (var h in b.request_headers) req.Headers.TryAddWithoutValidation(h.name, h.value);
        using var answer = await http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead);
        answer.EnsureSuccessStatusCode();
        byte[] data;
        using (Stream st = await answer.Content.ReadAsStreamAsync()) data = ReadCapped(st, Limit);
        if (data.Length != b.raw_file_size && data.Length >= 4 && data[0] == (byte)'P' && data[1] == (byte)'K')
        {
            using var zip = new System.IO.Compression.ZipArchive(new MemoryStream(data));
            if (zip.Entries.Count != 1) throw new InvalidOperationException("unexpected compressed download");
            using Stream e = zip.Entries[0].Open();
            data = ReadCapped(e, Limit);
        }
        return data;
    }

    static byte[] ReadCapped(Stream s, long limit)
    {
        var ms = new MemoryStream();
        byte[] buf = new byte[81920];
        int n;
        while ((n = s.Read(buf, 0, buf.Length)) > 0)
        {
            if (ms.Length + n > limit) throw new InvalidOperationException("file too large");
            ms.Write(buf, 0, n);
        }
        return ms.ToArray();
    }

    // Downloads save00 from Steam Cloud into <stage>/save00 and marks it ready; the app swaps it in at the next start.
    static async Task CloudGetSave(string stage)
    {
        List<CloudFile> files = (await CloudFiles()).Where(f => SaveRelative(f.Name) != null).ToList();
        if (files.Count == 0) throw new Exception("Steam Cloud has no Noita save (save00) for this account.");
        long total = files.Sum(f => f.Size);
        if (total > 512L * 1024 * 1024) throw new Exception("the cloud save is unexpectedly large (" + total / 1048576 + " MB)");
        string dest = Path.Combine(stage, "save00");
        if (Directory.Exists(stage)) Directory.Delete(stage, true);
        Directory.CreateDirectory(dest);
        string root = Path.GetFullPath(dest);
        int done = 0;
        using var limit = new SemaphoreSlim(6);
        await Task.WhenAll(files.Select(async f =>
        {
            await limit.WaitAsync();
            try
            {
                string rel = SaveRelative(f.Name)!;
                string path = Path.GetFullPath(Path.Combine(root, rel));
                if (!path.StartsWith(root + "/", StringComparison.Ordinal)) throw new Exception("bad cloud path: " + f.Name);
                byte[] data = await CloudDownload(f.Name, f.Size);
                if (data.Length != f.Size) throw new Exception("incomplete download of " + rel + " (" + data.Length + " of " + f.Size + " bytes)");
                if (f.Sha1.Length == 40 && Convert.ToHexString(SHA1.HashData(data)).ToLowerInvariant() != f.Sha1)
                    throw new Exception("checksum mismatch for " + rel);
                Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                File.WriteAllBytes(path, data);
                File.SetLastWriteTimeUtc(path, f.TimeUtc);
                int now = Interlocked.Increment(ref done);
                progress = "Steam Cloud: downloading " + now + "/" + files.Count + "...";
            }
            finally { limit.Release(); }
        }));
        DateTime newest = files.Max(f => f.TimeUtc);
        File.WriteAllLines(Path.Combine(stage, "manifest"), files.Select(f => f.Sha1 + " " + f.Name));
        File.WriteAllLines(Path.Combine(stage, "ready"), new[] { client!.SteamID!.AccountID.ToString(), files.Count.ToString(), total.ToString(), newest.ToString("u") });
        Log("Steam Cloud save staged: " + files.Count + " files, " + total / 1024 + " KB, newest " + newest.ToString("u"));
        progress = "Steam Cloud save downloaded (" + files.Count + " files, last changed " + newest.ToLocalTime().ToString("MMM d yyyy HH:mm") +
                   "). Restart Noita to use it; the phone's current save is kept as a backup.";
    }

    // ---- Steam Cloud save upload ----

    // Noita's Auto-Cloud rules (steamdb app 881100 ufs): save00 root, persistent, its bones_new/flags/orbs_new and
    // stats are non-recursive; world is recursive. Steam's own steam_autocloud.vdf markers never upload.
    internal static bool CloudCovered(string rel)
    {
        string name = rel.Substring(rel.LastIndexOf('/') + 1);
        if (name.Equals("steam_autocloud.vdf", StringComparison.OrdinalIgnoreCase)) return false;
        // Noita's empty "DONT PLACE ANY FILES HERE..." markers: the game recreates them, and Azure rejects the
        // signed upload Steam hands out for them (403 AuthenticationFailed, seen twice). Left as they are in the cloud.
        if (name.StartsWith("DONT PLACE ANY FILES HERE", StringComparison.Ordinal)) return false;
        string dir = rel.Contains('/') ? rel.Substring(0, rel.LastIndexOf('/')) : "";
        if (dir == "world" || dir.StartsWith("world/", StringComparison.Ordinal)) return true;
        return dir is "" or "persistent" or "persistent/bones_new" or "persistent/flags" or "persistent/orbs_new" or "stats";
    }

    static Dictionary<string, string> ReadManifest(string path)
    {
        var m = new Dictionary<string, string>(StringComparer.Ordinal);
        if (!File.Exists(path)) return m;
        foreach (string line in File.ReadAllLines(path))
        {
            int sp = line.IndexOf(' ');
            if (sp == 40) m[line.Substring(41)] = line.Substring(0, 40);
        }
        return m;
    }

    static ulong ClientId()
    {
        ulong id = 0;
        foreach (byte b in SHA1.HashData(System.Text.Encoding.UTF8.GetBytes(machine?.LoginId.ToString() ?? "noita-ios")).Take(8)) id = (id << 8) | b;
        return id;
    }

    // Uploads the phone's save00 to Steam Cloud: changed/new files go up, cloud save00 files the phone no longer has
    // are deleted. Refuses (cloudConflict) when the cloud changed since this phone last synced, unless force.
    static async Task CloudPutSave(string saveDir, string syncedPath, bool force)
    {
        if (!Directory.Exists(saveDir)) throw new Exception("there is no save on this phone yet.");
        // A downloaded cloud save still waiting to be swapped in would replace what we upload at the next start.
        if (File.Exists(Path.Combine(Path.GetDirectoryName(syncedPath)!, "cloud-stage", "ready")))
            throw new Exception("a downloaded Steam Cloud save is waiting to be used. Restart Noita first (swipe it away in the app switcher), then upload.");
        List<CloudFile> cloudFiles = (await CloudFiles()).Where(f => SaveRelative(f.Name) != null).ToList();
        var cloudMap = cloudFiles.ToDictionary(f => f.Name, f => f.Sha1, StringComparer.Ordinal);
        Dictionary<string, string> synced = ReadManifest(syncedPath);
        bool cloudMoved = cloudMap.Count != synced.Count || cloudMap.Any(kv => !synced.TryGetValue(kv.Key, out string? h) || h != kv.Value);
        if (cloudMoved && cloudMap.Count > 0 && !force)
        {
            DateTime newest = cloudFiles.Max(f => f.TimeUtc);
            cloudConflict = true;
            Log("Steam Cloud upload stopped: the cloud save changed since this phone last synced (newest " + newest.ToString("u") + ")");
            progress = "Steam Cloud has a save this phone hasn't downloaded (last changed " + newest.ToLocalTime().ToString("MMM d yyyy HH:mm") +
                       "). Nothing was uploaded.";
            return;
        }
        string root = Path.GetFullPath(saveDir).TrimEnd('/');
        var local = new Dictionary<string, (string Path, string Sha, DateTime Time, long Size)>(StringComparer.Ordinal);
        foreach (string f in Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories))
        {
            string rel = f.Substring(root.Length + 1);
            if (!CloudCovered(rel)) continue;
            var fi = new FileInfo(f);
            if (fi.Length > 64L * 1024 * 1024) throw new Exception("a save file is unexpectedly large: " + rel);
            byte[] data = File.ReadAllBytes(f);
            local[CloudSavePrefix + rel] = (f, Convert.ToHexString(SHA1.HashData(data)).ToLowerInvariant(), fi.LastWriteTimeUtc, fi.Length);
        }
        if (local.Count == 0) throw new Exception("the phone's save folder is empty.");
        var up = local.Where(kv => !cloudMap.TryGetValue(kv.Key, out string? h) || h != kv.Value.Sha).Select(kv => kv.Key).ToList();
        var del = cloudMap.Keys.Where(k => !local.ContainsKey(k) && CloudCovered(SaveRelative(k)!)).ToList();
        Log("Steam Cloud upload: " + local.Count + " local files, " + up.Count + " to upload, " + del.Count + " to delete, cloud had " + cloudMap.Count + (force ? " (replacing a newer cloud save)" : ""));
        if (up.Count == 0 && del.Count == 0)
        {
            File.WriteAllLines(syncedPath, local.Select(kv => kv.Value.Sha + " " + kv.Key));
            progress = "Steam Cloud already has this phone's save.";
            return;
        }
        var begin = await cloud!.BeginAppUploadBatch(new CCloud_BeginAppUploadBatch_Request
        {
            appid = App, machine_name = "iPhone (Noita iOS port)", client_id = ClientId(), app_build_id = 0,
        }.Also(r => { r.files_to_upload.AddRange(up); r.files_to_delete.AddRange(del); }));
        if (begin.Result != EResult.OK) throw new Exception("Steam refused to start the upload (" + begin.Result + ")");
        ulong batch = begin.Body.batch_id;
        // What Steam Cloud holds as far as this phone knows; kept per file so a failed upload isn't later mistaken
        // for another device's save.
        var record = new Dictionary<string, string>(cloudMap, StringComparer.Ordinal);
        Log("Steam Cloud upload batch " + batch + ", change number " + begin.Body.app_change_number);
        var gateRec = new object();
        EResult outcome = EResult.Fail;
        try
        {
            using var http = new HttpClient { Timeout = TimeSpan.FromMinutes(5) };
            int done = 0;
            void Committed(string key, string? sha)
            {
                lock (gateRec)  // written after every file: an exit cut short can't later look like another device's save
                {
                    if (sha == null) record.Remove(key); else record[key] = sha;
                    partialUpload++;
                    File.WriteAllLines(syncedPath, record.Select(kv => kv.Value + " " + kv.Key));
                }
            }
            using var parallel = new SemaphoreSlim(8);  // Steam's own client uploads several files at once too
            await Task.WhenAll(up.Select(async key =>
            {
              await parallel.WaitAsync();
              try
              {
                var l = local[key];
                byte[] data = File.ReadAllBytes(l.Path);
                byte[] sha = SHA1.HashData(data);
                if (Convert.ToHexString(sha).ToLowerInvariant() != l.Sha) throw new Exception("a save file changed during the upload; try again from the main menu.");
                var b = await cloud.ClientBeginFileUpload(new CCloud_ClientBeginFileUpload_Request
                {
                    appid = App, file_size = (uint)data.Length, raw_file_size = (uint)data.Length, file_sha = sha,
                    time_stamp = (ulong)new DateTimeOffset(l.Time).ToUnixTimeSeconds(), filename = key,
                    platforms_to_sync = uint.MaxValue, can_encrypt = false, is_shared_file = false, upload_batch_id = batch,
                });
                bool ok;
                if (b.Result == EResult.DuplicateRequest) ok = true;  // Steam already has these exact bytes
                else
                {
                    if (b.Result != EResult.OK) throw new Exception("Steam refused " + key + " (" + b.Result + ")");
                    if (b.Body.encrypt_file) throw new Exception("Steam asked for an encrypted upload, which this app doesn't do");
                    foreach (var br in b.Body.block_requests)
                    {
                        var req = new HttpRequestMessage(new HttpMethod(br.http_method == 2 ? "POST" : br.http_method == 1 ? "GET" : "PUT"),
                            (br.use_https ? "https://" : "http://") + br.url_host + br.url_path);
                        byte[] body = br.explicit_body_data != null && br.explicit_body_data.Length > 0
                            ? br.explicit_body_data
                            : data.AsSpan((int)br.block_offset, (int)br.block_length).ToArray();
                        req.Content = new ByteArrayContent(body);
                        foreach (var h in br.request_headers)
                            if (!req.Headers.TryAddWithoutValidation(h.name, h.value)) req.Content.Headers.TryAddWithoutValidation(h.name, h.value);
                        using var answer = await http.SendAsync(req);
                        if (!answer.IsSuccessStatusCode)
                        {
                            string why = "";
                            try { why = (await answer.Content.ReadAsStringAsync()).Replace('\n', ' '); } catch { }
                            Log("Steam Cloud block: method " + br.http_method + " https " + br.use_https + " host " + br.url_host + " offset " + br.block_offset +
                                " length " + br.block_length + " explicit " + (br.explicit_body_data?.Length ?? -1) + " size " + data.Length +
                                " headers " + string.Join(",", br.request_headers.Select(h => h.name)) + " answer " + (why.Length > 300 ? why.Substring(0, 300) : why));
                            throw new Exception("upload of " + key + " failed: HTTP " + (int)answer.StatusCode);
                        }
                    }
                    ok = true;
                }
                var c = await cloud.ClientCommitFileUpload(new CCloud_ClientCommitFileUpload_Request
                { transfer_succeeded = ok, appid = App, file_sha = sha, filename = key });
                if (c.Result != EResult.OK || !c.Body.file_committed) throw new Exception("Steam did not keep " + key + " (" + c.Result + ")");
                Committed(key, l.Sha);
                progress = "Steam Cloud: uploading " + Interlocked.Increment(ref done) + "/" + up.Count + "...";
              }
              finally { parallel.Release(); }
            }));
            foreach (string key in del)
            {
                var d = await cloud.Delete(new CCloud_Delete_Request { appid = App, filename = key, upload_batch_id = batch });
                if (d.Result != EResult.OK && d.Result != EResult.FileNotFound) throw new Exception("Steam did not delete " + key + " (" + d.Result + ")");
                Committed(key, null);
            }
            outcome = EResult.OK;
        }
        finally
        {
            try
            {
                await cloud.CompleteAppUploadBatchBlocking(new CCloud_CompleteAppUploadBatch_Request { appid = App, batch_id = batch, batch_eresult = (uint)outcome });
            }
            catch (Exception e) { Log("Steam Cloud: closing the upload batch failed: " + e.Message); }
            lock (gateRec) File.WriteAllLines(syncedPath, record.Select(kv => kv.Value + " " + kv.Key));
        }
        cloudConflict = false;
        partialUpload = 0;
        Log("Steam Cloud upload done: " + up.Count + " uploaded, " + del.Count + " deleted");
        progress = "Uploaded this phone's save to Steam Cloud (" + up.Count + " files changed" + (del.Count > 0 ? ", " + del.Count + " removed" : "") +
                   "). Your PC or Steam Deck picks it up the next time Noita starts there.";
    }

    static Dictionary<string, string> LocalHashes(string saveDir)
    {
        var m = new Dictionary<string, string>(StringComparer.Ordinal);
        if (!Directory.Exists(saveDir)) return m;
        string root = Path.GetFullPath(saveDir).TrimEnd('/');
        foreach (string f in Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories))
        {
            string rel = f.Substring(root.Length + 1);
            if (!CloudCovered(rel)) continue;
            m[CloudSavePrefix + rel] = Convert.ToHexString(SHA1.HashData(File.ReadAllBytes(f))).ToLowerInvariant();
        }
        return m;
    }

    static bool SameMap(Dictionary<string, string> a, Dictionary<string, string> b) =>
        a.Count == b.Count && a.All(kv => b.TryGetValue(kv.Key, out string? h) && h == kv.Value);

    // Compares the phone's save, Steam Cloud's and the record of the last sync (what Steam Cloud held then). Read-only.
    static async Task CloudCheck(string saveDir, string syncedPath)
    {
        List<CloudFile> cloudFiles = (await CloudFiles()).Where(f => SaveRelative(f.Name) != null && CloudCovered(SaveRelative(f.Name)!)).ToList();
        var cloud = cloudFiles.ToDictionary(f => f.Name, f => f.Sha1, StringComparer.Ordinal);
        var local = LocalHashes(saveDir);
        bool haveRecord = File.Exists(syncedPath);
        var record = ReadManifest(syncedPath).Where(kv => SaveRelative(kv.Key) != null && CloudCovered(SaveRelative(kv.Key)!))
                                             .ToDictionary(kv => kv.Key, kv => kv.Value, StringComparer.Ordinal);
        cloudNewest = cloudFiles.Count > 0 ? cloudFiles.Max(f => f.TimeUtc).ToLocalTime().ToString("MMM d, HH:mm") : "";
        string r;
        if (cloud.Count == 0 && local.Count == 0) r = "none";
        else if (SameMap(cloud, local))
        {
            r = "same";
            if (!haveRecord || !SameMap(record, cloud)) File.WriteAllLines(syncedPath, cloud.Select(kv => kv.Value + " " + kv.Key));
        }
        else if (cloud.Count == 0) r = "phone";
        else if (local.Count == 0) r = "cloud";
        else if (!haveRecord) r = "both";  // first sync on this phone and the saves differ: ask
        else
        {
            bool phoneChanged = !SameMap(local, record), cloudChanged = !SameMap(cloud, record);
            r = phoneChanged && cloudChanged ? "both" : phoneChanged ? "phone" : cloudChanged ? "cloud" : "same";
        }
        Log("Steam Cloud check: " + r + " (phone " + local.Count + " files, cloud " + cloud.Count + ", last sync record " +
            (haveRecord ? record.Count.ToString() : "none") + ")");
        cloudCheck = r;
    }

    // ---- C entry points ----

    static string? Str(IntPtr p) => p == IntPtr.Zero ? null : Marshal.PtrToStringUTF8(p);

    static int Copy(string s, IntPtr buf, int len)
    {
        byte[] b = Encoding.UTF8.GetBytes(s);
        if (buf == IntPtr.Zero || len <= 0) return b.Length;
        int n = Math.Min(b.Length, len - 1);
        Marshal.Copy(b, 0, buf, n);
        Marshal.WriteByte(buf, n, 0);
        return b.Length;
    }

    static string J(string s)
    {
        var sb = new StringBuilder("\"");
        foreach (char c in s)
        {
            if (c == '"' || c == '\\') sb.Append('\\').Append(c);
            else if (c == '\n') sb.Append("\\n");
            else if (c < 0x20) sb.Append("\\u").Append(((int)c).ToString("x4"));
            else sb.Append(c);
        }
        return sb.Append('"').ToString();
    }

    static int Guarded(Action a, string what)
    {
        try { a(); return 0; }
        catch (Exception e) { Log(what + " failed: " + e.GetType().Name + ": " + e.Message); message = what + " failed: " + e.Message; return -1; }
    }

    [UnmanagedCallersOnly(EntryPoint = "noita_steam_start")]
    public static int CStart(IntPtr privateDir, IntPtr acct, IntPtr token) => Guarded(() => Start(Str(privateDir)!, Str(acct), Str(token)), "Connecting to Steam");

    [UnmanagedCallersOnly(EntryPoint = "noita_steam_status")]
    public static int CStatus(IntPtr buf, int len)
    {
        string json = "{\"state\":" + J(state) + ",\"qr\":" + J(qr) + ",\"account\":" + J(account) + ",\"message\":" + J(message) +
                      ",\"progress\":" + J(progress) + ",\"busy\":" + (busy ? "true" : "false") + ",\"code_prompt\":" + J(codePrompt) +
                      ",\"drop_login\":" + (dropLogin ? "true" : "false") + ",\"cloud_conflict\":" + (cloudConflict ? "true" : "false") +
                      ",\"cloud_check\":" + J(cloudCheck) + ",\"cloud_newest\":" + J(cloudNewest) + "}";
        return Copy(json, buf, len);
    }

    // Returns 1 (once) with a fresh sign-in for the app's Keychain; also clears the drop flag the app has acted on.
    [UnmanagedCallersOnly(EntryPoint = "noita_steam_take_login")]
    public static int CTakeLogin(IntPtr acct, int alen, IntPtr token, int tlen)
    {
        lock (gate)
        {
            if (newAccount == null || newToken == null) return 0;
            if (Encoding.UTF8.GetByteCount(newAccount) >= alen || Encoding.UTF8.GetByteCount(newToken) >= tlen) return -1;
            Copy(newAccount, acct, alen);
            Copy(newToken, token, tlen);
            newAccount = newToken = null;
            dropLogin = false;
            return 1;
        }
    }

    [UnmanagedCallersOnly(EntryPoint = "noita_steam_login_dropped")]
    public static void CLoginDropped() => dropLogin = false;

    // Returns 1 (once) when the app should delete its Keychain item; never while a fresh sign-in waits to be taken.
    [UnmanagedCallersOnly(EntryPoint = "noita_steam_take_drop")]
    public static int CTakeDrop()
    {
        lock (gate)
        {
            if (!dropLogin || newToken != null) return 0;
            dropLogin = false;
            return 1;
        }
    }

    [UnmanagedCallersOnly(EntryPoint = "noita_steam_password")]
    public static int CPassword(IntPtr acct, IntPtr password) => Guarded(() => SignInWithPassword(Str(acct) ?? "", Str(password) ?? ""), "Signing in");

    [UnmanagedCallersOnly(EntryPoint = "noita_steam_code")]
    public static void CCode(IntPtr code) { codePrompt = ""; codeSource?.TrySetResult((Str(code) ?? "").Trim()); }

    [UnmanagedCallersOnly(EntryPoint = "noita_steam_qr")]
    public static int CQr() => Guarded(() => { state = "signed_out"; message = ""; StartQr(); }, "QR code");

    [UnmanagedCallersOnly(EntryPoint = "noita_steam_sign_out")]
    public static int CSignOut() => Guarded(SignOut, "Signing out");

    [UnmanagedCallersOnly(EntryPoint = "noita_steam_sync_mods")]
    public static int CSyncMods(IntPtr modsDir)
    {
        string? mods = Str(modsDir);
        if (mods == null || busy) return -1;
        busy = true;
        progress = "Reading your Workshop subscriptions...";
        Task.Run(async () =>
        {
            try { await SyncMods(mods); }
            catch (Exception e)
            {
                Exception root = e;
                while (root.InnerException != null) root = root.InnerException;
                progress = "Workshop: " + root.Message;
                foreach (string line in e.ToString().Split('\n').Take(40)) Log("Workshop sync failed: " + line.TrimEnd());
            }
            finally { busy = false; }
        });
        return 0;
    }

    [UnmanagedCallersOnly(EntryPoint = "noita_steam_cloud_probe")]
    public static int CCloudProbe()
    {
        if (busy) return -1;
        busy = true;
        Task.Run(async () =>
        {
            try { await CloudProbe(); }
            catch (Exception e) { Log("Steam Cloud probe failed: " + e.GetType().Name + ": " + e.Message); progress = "Steam Cloud: " + e.Message; }
            finally { busy = false; }
        });
        return 0;
    }

    [UnmanagedCallersOnly(EntryPoint = "noita_steam_cloud_get_save")]
    public static int CCloudGetSave(IntPtr stageDir)
    {
        string? stage = Str(stageDir);
        if (stage == null || busy) return -1;
        busy = true;
        progress = "Steam Cloud: reading the file list...";
        Task.Run(async () =>
        {
            try { await CloudGetSave(stage); }
            catch (Exception e)
            {
                Exception root = e;
                while (root.InnerException != null) root = root.InnerException;
                progress = "Steam Cloud: " + root.Message + " Nothing was changed.";
                foreach (string line in e.ToString().Split('\n').Take(30)) Log("Steam Cloud download failed: " + line.TrimEnd());
                try { if (Directory.Exists(stage)) Directory.Delete(stage, true); } catch { }
            }
            finally { busy = false; }
        });
        return 0;
    }

    [UnmanagedCallersOnly(EntryPoint = "noita_steam_cloud_put_save")]
    public static int CCloudPutSave(IntPtr saveDir, IntPtr syncedPath, int force)
    {
        string? save = Str(saveDir), synced = Str(syncedPath);
        if (save == null || synced == null || busy) return -1;
        busy = true;
        cloudConflict = false;
        partialUpload = 0;
        progress = "Steam Cloud: comparing saves...";
        Task.Run(async () =>
        {
            try { await CloudPutSave(save, synced, force != 0); }
            catch (Exception e)
            {
                Exception root = e;
                while (root.InnerException != null) root = root.InnerException;
                progress = "Steam Cloud upload failed: " + root.Message;
                if (partialUpload > 0)
                    progress += " It stopped part-way (" + partialUpload + " files changed in Steam Cloud), so the cloud save is now mixed: " +
                                "tap Upload again before playing Noita on another device.";
                foreach (string line in e.ToString().Split('\n').Take(30)) Log("Steam Cloud upload failed: " + line.TrimEnd());
            }
            finally { busy = false; }
        });
        return 0;
    }

    [UnmanagedCallersOnly(EntryPoint = "noita_steam_cloud_check")]
    public static int CCloudCheck(IntPtr saveDir, IntPtr syncedPath)
    {
        string? save = Str(saveDir), synced = Str(syncedPath);
        if (save == null || synced == null || busy) return -1;
        busy = true;
        cloudCheck = "checking";
        Task.Run(async () =>
        {
            try { await CloudCheck(save, synced); }
            catch (Exception e) { cloudCheck = "error"; Log("Steam Cloud check failed: " + e.GetType().Name + ": " + e.Message); }
            finally { busy = false; }
        });
        return 0;
    }

    [UnmanagedCallersOnly(EntryPoint = "noita_steam_clear_progress")]
    public static void CClearProgress() { if (!busy) progress = ""; }

    [UnmanagedCallersOnly(EntryPoint = "noita_steam_stop")]
    public static void CStop()
    {
        CancelAuth();
        if (client != null && connected && !busy) client.Disconnect();
    }
}

static class ObjectExt
{
    public static T Also<T>(this T o, Action<T> f) { f(o); return o; }
}
