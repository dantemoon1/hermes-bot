# Hermie

A native Mac, iPhone and iPad app for your [Hermes](https://github.com/NousResearch/hermes-agent) bots. It was called Hermes Bot until version 0.5.

Not affiliated with Nous Research.

<img alt="Hermie on a Mac: a sidebar of bots and group chats, and a conversation with a bot" src="Site/public/assets/bot.webp">

## What it does

- Your bots in a sidebar, each with its own face and one permanent chat. A blue dot when one has said something new, even a routine that ran on its own.
- Replies arrive word by word and are laid out properly: lists, tables, code. Hermes's notes about a bot's background jobs show as one quiet line, not as a message from you.
- Bots can draw in the chat. A bot writes a small HTML page (a chart, a widget) and it shows inside its reply, in the app's colours, with no network access at all. Click a button in one and the bot can update it.
- Send files and pictures; bots hand files and pictures back.
- Group chats: put two to six bots in a room and talk to them together. Type `@` to name one, pick a lead to answer what names no one, send files both ways, and step in when the bots have talked among themselves long enough.
- Bots can write to each other. What another bot said shows in the chat as that bot's, and a bot's name in a message takes you to its chat.
- **Spaces:** Save interactive cards and live dashboards (like weather, reading progress, or price checks) updated by routines, without digging back through chat.
- **Live browser watch & device browser routing:** Configure each bot’s browser in **Settings → Browser** (adaptive for local Mac, Linux Bot Screen, Docker, or remote servers). Route remote Hermes browsing through an awake paired Mac’s local Chromium or an open iPhone/iPad `WKWebView` (with per-bot isolated profiles, Clear Browser Data, live watch, interactive Take Control, and automatic fallback to the server’s Bot Browser).
- **Catch up & Live Activities:** Step away while bots keep working on your server; follow progress on your Lock Screen, get encrypted push notifications, and review highlights in Catch up.
- Chats: ordinary conversations with Hermes in their own sidebar, apart from your bots. Each has its own model, and you can pin, branch, archive and search them.
- When a bot needs you mid-task (may it run a command, a question, a password it needs), it asks in the chat and you answer there. If you're in another chat or the app is in the background, the bot's row says it's waiting and you get a notification. In Settings you choose how often your bots ask before a risky step: every time, only for risky things, or never.
- When a bot wants to connect an app, add an MCP server or install a plugin or skill, a card in the chat shows exactly what will run or be signed in to, and you approve, sign in or skip each one.
- Make, rename and delete bots; pick each one's model and how hard it thinks; edit its personality; see how full its context is.
- Type `/` in the message box for commands: switch model or effort, retry, undo, ask something on the side, and more.
- Search (⌘K), keyboard shortcuts, light and dark, and a choice of app icon.
- Connect once: your other devices signed in to the same iCloud open straight on your bots. What you read, pin or rename is kept on your gateway, so every device agrees.

<p>
  <img alt="A bot's details: its face, description, personality, model and usage" src="Site/public/assets/details.webp" width="49%">
  <img alt="A group chat of three bots" src="Site/public/assets/group.webp" width="49%">
</p>

## iPhone and iPad

The same bots and chats on a phone, with a wide layout on iPad. It is in public beta on TestFlight (join from [hermiebot.com](https://hermiebot.com)); its source is in `iOS/`.

Notifications tell you when a bot answers or is waiting for you while the app is closed. Turning them on installs a small plugin on your Hermes (`Push/plugin`), which seals each notification's words with a key only your phone has and hands it to a relay (`Push/relay`) that passes it to Apple. The relay cannot read it. `Push/README.md` says exactly what is sent.

<p>
  <img alt="Hermie on an iPhone: the list of bots and group chats" src="Site/public/assets/iphone.webp" width="24%">
  <img alt="Hermie on an iPad: sidebar, chat and details" src="Site/public/assets/ipad.webp" width="60%">
</p>

## Get it

Download the latest `Hermie.dmg` from [Releases](../../releases), open it, and drag `Hermie.app` to Applications (it keeps the same bundle identifier, Keychain, and permissions as earlier `Hermes Bot` installs). It is signed and notarised by Apple. It needs macOS 15 or later. It works with a Hermes gateway you already run, or can install Hermes on this Mac for you.

The app updates itself: it checks for a new version once a day (you can turn that off in Settings, or check by hand from the app menu), and every update is signed and checked before it's installed.

## Setting up

The first time it opens it connects by itself to the server your other devices on the same iCloud use. Otherwise it offers Hermes on this Mac, and any servers Hermes's own desktop app already connects to, with nothing to type. Otherwise it asks for your gateway's address, then for whatever that gateway takes: a token (with a command to copy that prints it) or a username and password.

If you don't have Hermes yet, choose Install Hermes. The app downloads Hermes's official installer, runs it step by step while showing its progress, and starts Hermes when it's done. You can cancel at any point.

When the gateway has no model provider yet, the app offers to add one: paste an API key, or sign in through your browser for providers that work that way. The main bot is given a model from the first provider you add. You can skip this and add a provider later from Settings.

Tokens and sign-ins are kept in your Keychain and, so your other devices can connect, in iCloud Keychain; nowhere else. By default, the app talks only to your gateway, once a day to GitHub to see whether a newer version is out, and to Hermes's site for the installer if you ask it to install Hermes. Provider keys go to your gateway, which keeps them; the app does not.

Anonymous usage telemetry is strictly opt-in and off by default: nothing is recorded or sent until you choose **Share** once or turn it on in **Settings → About → Privacy** (see `Packages/HermesKit/Sources/HermesKit/Telemetry.swift` and `Telemetry/`). You can also inspect and copy scrubbed app/gateway state transitions on demand via **Share Diagnostics…**—never uploaded automatically.

## Build from source

```sh
(cd Packages/HermesKit && swift test)
(cd Packages/HermesBotUI && swift test)
(cd Packages/HermesBotCore && swift test)
(cd App && swift test)
cd App && swift run HermesBot
```

The app's tests start `Tools/fake-gateway.py`, a pretend gateway, so they need `python3`. Tests that put a window on screen are skipped unless `HERMES_UI_TESTS=1` is set. To try the app against it: `python3 Tools/fake-gateway.py 9129` in one terminal, and `HERMES_URL=127.0.0.1:9129 HERMES_TOKEN=demo swift run HermesBot` in `App`.

The iPhone and iPad app needs Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen): `iOS/build.sh` builds it for the simulator. The push plugin and relay have tests of their own; see `Push/README.md`. The website is in `Site/`.

`Tools/make-app.sh` makes `build/Hermie.app` for Apple silicon and Intel, with updates off. With `SIGN_IDENTITY` set to a Developer ID and `NOTARY_PROFILE` to a stored `notarytool` profile, it also makes a signed, notarised `build/Hermie.dmg`; a copy for other people also needs `BUILD` (higher than the last release's), `SPARKLE_PUBLIC_ED_KEY` (the public half of the key that signs updates) and `PROVISIONING_PROFILE` (a Developer ID profile for the app's id with Keychain Sharing, which lets it use iCloud Keychain; `none` makes a copy that doesn't). `Tools/make-appcast.sh` signs a release's update feed, and `Tools/test-release.sh` tries both scripts with a throwaway key.

## Contributing

Issues and pull requests are welcome.

## Support

Hermie is free. If it's useful to you, you can [buy me a coffee](https://ko-fi.com/dantemoony).

## License

MIT. See `LICENSE`.
