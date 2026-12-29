# Repository Guidelines

- Update `specs/zcode-mac-swift.md` before changing `ZCode Native` behavior or state ownership.
- Keep `apps/zcode-mac` at `0` external Swift package dependencies (Apple system frameworks only: SwiftUI, AppKit, Foundation, Security, CryptoKit, SQLite3, Darwin, PDFKit, Vision, CoreGraphics, ImageIO, UniformTypeIdentifiers, WebKit, Network).
- Keep `~/.zcode/v2/tasks-index.sqlite`, `~/.zcode/cli/db/db.sqlite`, and `~/.zcode/v2/credentials.json` strictly read-only from `ZCode Native`; native sessions belong in `~/.zcode/native/sessions.sqlite` and native secrets belong in an owner-only (`0600`) AES-256-GCM encrypted local vault (`~/.zcode/native/vault.enc` + `~/.zcode/native/vault.key`) so ad-hoc macOS builds never trigger repeated Keychain password prompts.
- Run `swift test --package-path apps/zcode-mac --disable-xctest --enable-swift-testing` and `bash apps/zcode-mac/scripts/build-dmg.sh` after changes.
- Preserve unrelated local changes (e.g., untracked specs) without deleting them.
