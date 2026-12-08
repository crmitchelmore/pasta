# 🍝 Pasta

> Your clipboard, al dente.

A blazing-fast, local-first clipboard history manager for macOS with intelligent content detection.

## Features

- **Unlimited History** — Never lose a copied item again
- **Smart Detection** — Auto-categorizes emails, JWTs, code, URLs, env vars, and more
- **Detection Rules** — Tune detector strictness, override regex patterns, and add custom detectors
- **Ultra-Fast Search** — Full-text search with fuzzy matching
- **Semantic Search** — Optional search by meaning (OpenAI, Azure OpenAI or a local Ollama/LM Studio server), so a query like "apple watch serial number" finds a bare `F4GXK2J1HG7Q`. Off by default; secrets are never sent ([details](Docs/semantic-search.md)).
- **Keyboard-First** — Global hotkey (`⌃⌘V`) and full keyboard navigation
- **Preview Everything** — Images, decoded base64, syntax-highlighted code
- **Privacy-First** — Local-first storage with existing transient-content capture exclusions. iCloud sync and approved Tailnet Sync pairings are optional and off by default. Clipboard content is shared only through those enabled sync routes and opt-in semantic search; crash reporting and anonymous usage analytics are separate opt-ins ([details](SECURITY.md#security-considerations)).
- **Tailnet Sync** — Pair your personal Macs across iCloud accounts through Tailscale discovery and approval on the target. Sync new history, optionally send older items, and transfer files/folders into managed receiver storage. Large file selections require sender approval (50 MB by default). [Setup and behaviour](Docs/tailnet-sync.md).

## Installation

### Homebrew (Recommended)

```bash
brew tap crmitchelmore/pasta
brew install --cask pasta
```

### Download

Download Pasta from [pasta.thinkplay.chatgpt.site](https://pasta.thinkplay.chatgpt.site/download), which picks the build for your Mac. You can also choose the [Apple Silicon](https://pasta.thinkplay.chatgpt.site/download/apple-silicon) or [Intel](https://pasta.thinkplay.chatgpt.site/download/intel) build, or get the universal DMG from [Releases](https://github.com/crmitchelmore/pasta/releases/latest).

### Alpha testing

On Mac, Alpha installs alongside Stable with separate app data: use [Pasta Alpha for Mac](https://pasta.thinkplay.chatgpt.site/alpha/download) and choose a separate Alpha keyboard shortcut in Settings. On iOS, Alpha builds are TestFlight builds of the Pasta app and replace the App Store version on your device: join the [Pasta Public Alpha on TestFlight](https://testflight.apple.com/join/AnEywxJF). Builds become available after commissioning and Apple beta approval. Most users should stay on Stable.

[Release channels and Stable promotion](Docs/release-trains.md).

### Build from Source

```bash
git clone https://github.com/crmitchelmore/pasta.git
cd pasta
swift build -c release
swift run PastaApp
```

## Usage

1. Copy anything (text, URLs, images, files, etc.).
2. Press **`⌃⌘V`** to show Pasta.
3. Search, navigate with **↑/↓**, then press **Enter** to paste.

> Note: Pasting via simulated **⌘V** requires Accessibility permission.

## Keyboard Shortcuts

| Shortcut | Action |
|----------|--------|
| `⌃⌘V` | Show/hide Pasta |
| `↑` `↓` | Navigate history |
| `Enter` | Paste selected item |
| `⇧Enter` | Paste as plain text (strip formatting) |
| `⌘1-9` | Quick-paste by position |
| `⌘O` | Open selected entry as URL in browser |
| `⇧`/`⌘`-click, `⌘A` | Select multiple / all items |
| `⌘C` | Copy selected item(s) |
| `⌘⌫` | Delete selected item(s) |
| `⌃⇧X` | Clear all history (with confirmation) |
| `Esc` | Close window |

## Content Detection

| Type | Examples |
|------|----------|
| 📧 Email | user@example.com |
| 🔐 JWT | eyJhbGciOiJIUzI1NiIs... |
| 🔧 Env Var | `API_KEY=abc123` |
| 🔗 URL | https://github.com/... |
| 📁 File Path | `/Users/dev/project/` |
| 💻 Code | Swift, Python, JS, and more |
| 🖼️ Image | Screenshots, copied images |

Detection behaviour is configurable in **Settings → Detection** with:
- Global and per-detector strictness profiles (`Lax`, `Medium`, `Strict`)
- Advanced regex overrides with performance ratings (`Fast`, `Reasonable`, `Slow`)
- User-defined custom detectors for domain-specific patterns

## Requirements

- macOS 14.0 (Sonoma) or later
- Accessibility permission (recommended for paste simulation)

## Data Storage

All data stored locally:
- Database: `~/Library/Application Support/Pasta/pasta.sqlite`
- Images: `~/Library/Application Support/Pasta/Images/`

## Contributing

Contributions are welcome! Please feel free to submit a Pull Request.

## Support

Pasta is free and open source. If you find it useful, consider supporting development:

- 💝 [GitHub Sponsors](https://github.com/sponsors/crmitchelmore)
- ☕️ [Ko-fi](https://ko-fi.com/crmitchelmore)
- ⭐️ Star this repo!

## License

MIT
