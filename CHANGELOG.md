# Changelog

Release history for iTrans (MacTranslate AI). Downloadable assets for each release are available on the [GitHub Releases](https://github.com/cduyzh/iTrans/releases) page.

## 1.1.0 — 2026-12-06: Local Agent Translation

- **Two local transports**: Translate through the local Magpie HTTP gateway or Codex CLI using your existing model access configuration, without entering another API key in iTrans.
- **Live model and reasoning selection**: Discover models and their current capabilities. Choose None when supported, or another advertised reasoning level. Selections persist, and incompatible model changes show an explicit notice.
- **Less translation overhead**: The direct Magpie route skips CLI startup, tools, and coding-agent context. Only the loopback connection bypasses system proxies; Magpie retains control of upstream routing. Upstream latency and usage charges still depend on the selected provider.
- **Existing translation context preserved**: Reuse custom instructions, personal terminology, domain knowledge, and recent translation context across local transports.
- **Native in-app updates**: Download progress, cancellation, retry, package validation, safe replacement with rollback, and restart from the update panel.
- **Compatibility**: Universal 2 for Apple Silicon and Intel, macOS 14 or later.

## 1.0.0 — 2026-11-06: Initial Official Release

- **Native Architecture & High Performance**: Ultra-fast native macOS menu bar translation utility written in pure Swift/AppKit/SwiftUI with sub-200ms cold start and minimal memory footprint (~25MB).
- **Dual Translation Engines**: Deep integration of Google Web RPC (zero-configuration, fast direct translation) and DeepSeek reasoning models (`deepseek-chat` and `deepseek-reasoner`).
- **Deep Linguistic Disambiguation & Slang Support**: Leverages DeepSeek AI to accurately decipher informal acronyms, internet slang (e.g. "wtf"), and contextual idioms with comprehensive explanations of tone, usage, and alternative terms.
- **Global Instant Shortcuts**: Double-tap `Command+C+C` or press `Option+Z` anywhere to translate selected text instantly across Safari, Xcode, PDFs, and developer tools.
- **Plateau & Liquid Glass Status Panel**: Compact macOS menu bar HUD with quick engine cycling (`Option+E`), active model status indicators, and zero clumsy system popups.
- **Native Secondary Action Drawer**: Fluid SwiftUI action drawer supporting interactive login item toggle, dynamic cache cleanup, hotkey reload, and application restart.
- **Personal Translation Memory & Glossary**: Local-first terminology repository preserving custom corrections and technical domain dictionaries.
- **Local Agent Gateway & CLI**: Loopback API (`127.0.0.1:11899`) and CLI utility for seamless integration with terminal scripts, Raycast, and automated AI agents.
- **Privacy by Design**: Direct communication with official provider endpoints, local 0600 file permission credential storage, and zero third-party telemetry.
