<img src="Resources/AppIcon-1024.png" alt="PanMule icon" width="128" align="right">

# PanMule

A small native macOS client for the **eDonkey2000 (ed2k) network** and **Kad**, in the spirit of eMule. It does two things: **search** and **download**. There's no uploading or sharing and no chat.

Built with Swift + SwiftUI, with no third-party dependencies. Requires macOS 14+.

![PanMule search window, with the Kad/Server switch and the connection status bar](docs/screenshot.png)

## Build & run

```bash
./build.sh
```

```bash
open build/PanMule.app
```

`build.sh` calls the Xcode toolchain's `swiftc` directly and produces a universal (arm64 + x86_64), ad-hoc-signed `build/PanMule.app`. Drag it to `/Applications` if you like. It also registers as the handler for `ed2k://` links.

## Using it

- **Connecting.** At launch PanMule connects to the best known server and tries the next one if a server refuses. The status bar shows the server, user/file counts and whether you have a **High ID** or a **Low ID**.
- **Search.** Pick **Kad** (serverless, works behind VPNs) or **Server**, type words and press Return. Optionally pick a type (Audio, Video, Document…) and open the filter button for min/max size, extension and minimum sources. Double-click a result (or select and press **Download**) to start downloading. **More Results** asks the server for the next page.
- **Transfers.** Shows progress with an eMule-style part map (green = verified part, blue = partly downloaded), speed, sources as *downloading/queued/known*, and a per-source table below. You can paste `ed2k://|file|…|/` links at the top. Right-click a transfer to pause, resume, copy its link or remove it.
- **Kad.** Shows Kad status and contacts. The first time, click **Import from URL** to load a `nodes.dat` (a list of Kad nodes to start from). PanMule then keeps its own list. Downloads get sources from Kad automatically while it's connected.
- **Servers.** Connect to a specific server (double-click), add one by IP and port, or import an eMule `server.met` from a URL or a file.
- **Settings (⌘,).** Nickname, TCP port, download folder.

Finished files are moved to `~/Downloads/PanMule`. Partial files (`<hash>.part` + `.part.json`) live in `~/Library/Application Support/PanMule/Temp`, so downloads resume after a restart.

### VPNs

ed2k servers rate-limit or block VPN addresses: you're logged in, but searches get no answer, and many servers refuse Low-ID clients entirely. **Use Kad search when you're on a VPN.** Kad has no central server, so these blocks don't apply. Sources found through Kad are downloaded over plain TCP, just like server sources.

### High ID vs Low ID

If peers can't open a TCP connection to you (the default behind a home router), the server gives you a **Low ID**. Two Low-ID clients can't talk to each other, so the server won't even tell you about Low-ID sources. Many files then show sources in search results but none you can reach. **Forward TCP port 4662** (or whatever port you set) on your router to the Mac to get a High ID. PanMule then accepts incoming connections and can ask the server to have Low-ID sources call back.

## How it works

| File | What it does |
| --- | --- |
| `Sources/Core/Protocol.swift` | Packet framing (`0xE3`/`0xC5`/zlib-packed `0xD4`), tags, opcodes, MD4/ed2k hashing |
| `Sources/Core/Server.swift` | Server login, search-expression encoding, result parsing, `GETSOURCES`, callbacks, `server.met` import |
| `Sources/Core/Peer.swift` | Client-to-client session: Hello handshake, file request, queue, `REQUESTPARTS` / `SENDINGPART` (32- and 64-bit) |
| `Sources/Core/Download.swift` | Part file: 9.28 MB parts split into 180 KB blocks, rarest-first block picking with end-game, hashset fetch, per-part MD4 verification, resume metadata |
| `Sources/Core/Kad.swift` | Kad 2 over UDP: nodes.dat import/save, bootstrap, iterative lookups, keyword and source searches |
| `Sources/Core/PortMapper.swift` | NAT-PMP port mapping (routers, ProtonVPN P2P servers) |
| `Sources/Core/Engine.swift` | Coordinator: server failover, source scheduling, re-asks for queued sources, incoming listener |
| `Sources/App/*` | SwiftUI interface |

The downloader follows the classic eDonkey flow that eMule-compatible clients still serve: `HELLO` → `REQUESTFILENAME` + `SETREQFILEID` → `FILESTATUS` (+ `HASHSETREQUEST`) → `STARTUPLOADREQ` → wait in queue → `ACCEPTUPLOADREQ` → `REQUESTPARTS` (3 blocks at a time). Every part is verified against its MD4 hash before it counts. A corrupted part is downloaded again.

## Limitations

- **Protocol obfuscation isn't implemented.** Servers or clients that *require* encrypted connections refuse PanMule. In testing (Nov 2026), *eMule Sunrise* accepted the login and the other default servers closed the connection.
- Kad is search-only: PanMule doesn't publish, store keywords or act as a buddy for firewalled clients, so firewalled (Low-ID) Kad sources are skipped. Kad search also matches the longest word of the query and filters the rest locally.
- No UDP for ed2k servers: no global search across servers and no UDP re-asks. Queued sources are re-asked over TCP about every 20 minutes.
- No uploading or sharing, so you get no eMule upload credits and queue waits can be long.
- Servers rate-limit searches and source requests per IP. Hammering them gets you ignored for a while.

## Privacy

Like any ed2k or Kad client, PanMule shows your IP address to the servers, Kad nodes and peers it talks to. That includes everyone you download from. Copyright holders monitor these networks, so keep that in mind, VPN or not.

## Disclaimer

PanMule is a general-purpose client for the ed2k and Kad file-sharing networks. It doesn't host, index or provide any content, and it isn't affiliated with the eMule project. You're responsible for what you search for and download: only download files you have the right to, and follow the copyright laws of your country.

## Dev tools

`./build.sh tool <name>` builds a headless test binary from `Tools/<name>.swift` plus the core sources:

- `servertest <host> <port> <words>`: log in, search, and request sources for the top results.
- `NODES=<nodes.dat> enginetest kad <words>`: join Kad and run a keyword search.
- `enginetest search <words>` / `enginetest get '<ed2k link>' [seconds]`: drive the full engine. Set `PANMULE_HOME=<dir>` to keep its files out of your real folders.

### App icon

The icon (a slice of *pan*, or bread, with mule ears and a download arrow) is drawn in code by `Tools/icon/make_icon.swift`. `Resources/AppIcon.icns` and `Resources/AppIcon-1024.png` are generated from it. After changing the drawing, regenerate them:

```bash
swiftc Tools/icon/make_icon.swift -o build/make_icon && rm -rf build/AppIcon.iconset && mkdir build/AppIcon.iconset && for s in 16 32 128 256 512; do build/make_icon build/AppIcon.iconset/icon_${s}x${s}.png $s; build/make_icon build/AppIcon.iconset/icon_${s}x${s}@2x.png $((s*2)); done && iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns && build/make_icon Resources/AppIcon-1024.png 1024
```

## License

[MIT](LICENSE). PanMule is an independent implementation of the ed2k and Kad protocols and contains no code from eMule or other clients.
