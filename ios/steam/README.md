# SteamKit2 on iOS (NativeAOT) for noita-ios

Steam (Workshop, Steam Cloud) without a Steam client: SteamKit2 3.4.0 (same version as the RimWorld port), compiled
with .NET NativeAOT into a static library (`libnoitasteam.a`) that build-app.sh links when `STEAMKIT=1`.

Build (Apple-silicon Mac, .NET 11 SDK; ci/prepare-workspace.sh and ci/build-ipa.sh do this):
- SteamKit 3.4.0 source at ../steam/SteamKit (git tag 3.4.0) with `steamkit-ios-starttime.patch`: its client asked
  for the process start time, which iOS NativeAOT doesn't provide (only seeds job IDs; falls back to now).
- `python3 gen_rdxml.py <SteamKit2 src> rd.xml`: protobuf-net builds serializers by reflection; NativeAOT needs native
  code for each value-type instance (`RepeatedSerializer.CreateList<T>`, `RepeatedDecorator<List<T>,T>`).
- SteamKit2 and protobuf-net are trimmer roots (their attribute metadata is read by reflection).
- `dotnet publish -c Release -r ios-arm64 -o out-dev` (plain net11.0 + PublishAotUsingRuntimePack; the iOS app SDK
  refuses a library publish).

- Simulator: the same project publishes for `-r iossimulator-arm64 -o out-sim`; build-app.sh STEAMKIT=1 picks the
  matching library and NativeAOT runtime pack per PLATFORM.

Status: anonymous logon works inside Noita on the iPhone Duo and in the Duo Simulator (server list, WebSocket,
logon OK, logoff).
