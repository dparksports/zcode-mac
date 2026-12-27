# Mobile Remote Control Guide (`ZCode Native`)

`ZCode Native` includes built-in **Mobile Remote Control** using only native Apple frameworks (`Network.framework`, `URLSessionWebSocketTask`, `CoreImage`, and `CryptoKit`). It lets you monitor your Mac's projects (in exact desktop sidebar order), active task progress, and concurrent subagent statuses from your phone—and optionally send follow-up prompts.

---

## Choosing a Connection Mode

Open **Settings (`⌘,`) → Remote Devices** and choose one of two modes:

| Mode | Best For | Endpoint / Transport |
| --- | --- | --- |
| **Official ZCode Cloud Relay** *(Default)* | Accessing your Mac **outside home, office, or school** (cellular / external Wi-Fi) | `wss://zcode.z.ai/api/v1/remote/ws2` (`https://zcode.z.ai/remote/v4?token=...`) |
| **Local LAN / Tailscale** | Same Wi-Fi, **Tailscale**, or **WireGuard** with zero cloud relay | Embedded HTTP server on port `48721` (`http://<lan-ip>:48721/?token=...`) |

> **Default safety:** Mobile Remote Control is **stopped by default** on launch and **Read-only monitoring** is **enabled by default** so remote clients cannot send prompts unless you explicitly allow it.

---

## Step-by-Step Setup

1. Open **ZCode Native** on your Mac and press **`⌘,`** (or click the **Settings** gear in the bottom-left sidebar).
2. Select **Remote Devices**.
3. Pick your **Connection Mode**:
   - **Official ZCode Cloud Relay** *(default)*: Leave the Relay URL as `wss://zcode.z.ai/api/v1/remote/ws2` (or enter a custom relay URL).
   - **Local LAN / Tailscale**: Switch to **Local LAN / Tailscale** if your phone is on the same Wi-Fi or connected via Tailscale/WireGuard.
4. *(Optional)* Uncheck **Read-only monitoring (disable remote prompt sending)** if you want to send prompts from your phone.
5. Click **Start Remote Control**. The status indicator will change to **Connected**.
6. On your phone, scan the **QR code** under **Pair Mobile Device** (or tap **Copy Pairing URL** to open the link directly).

---

## Security & Token Management

- **Encrypted storage:** Your 256-bit pairing token is stored in `ZCode Native`'s owner-only (`0600`) AES-256-GCM vault (`~/.zcode/native/vault.enc`).
- **Rotate Token / Revoke:** Click **Rotate Token / Revoke** at any time to immediately invalidate all previously paired QR codes and URLs and generate a fresh token.
- **Stop anytime:** Click **Stop** to close the relay WebSocket or local `NWListener` immediately.

---

## Troubleshooting

- **Phone loses connection when switching apps or dropping Wi-Fi:** The mobile companion view automatically reconnects with exponential backoff (`1s → 2s → 5s → 10s → 15s`) and re-syncs immediately when the browser comes back to the foreground or regains network (`online`).
- **Local LAN mode cannot be reached from your phone:**
  - Verify your Mac and phone are on the same Wi-Fi network (or both connected to Tailscale/WireGuard).
  - If macOS prompts to allow incoming network connections for `ZCode Native`, click **Allow**.
- **Cloud Relay shows "Error":** Verify internet access from your Mac and that `wss://zcode.z.ai/api/v1/remote/ws2` is reachable, or switch to **Local LAN / Tailscale**.
