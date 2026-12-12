# Hermie website

The finished site is in `Site/public/`. It uses plain HTML, CSS and a small script for the Mac screenshot tour. The download, privacy page and installation questions work without JavaScript. All fonts and pictures are served locally.

## Run locally

From the repository root, run

```sh
python3 -m http.server 47381 --bind 127.0.0.1 --directory Site/public
```

Open [the home page](http://127.0.0.1:47381/) or [privacy](http://127.0.0.1:47381/privacy/). No dependencies to install or build step. The download button goes to the public GitHub release even when testing locally.

## Publish

Serve the **contents of `Site/public/`** at the root of hermiebot.com using a static host. For Cloudflare Pages, use the repository root, no framework, no build command and `Site/public` as the output directory. Keep directory indexes enabled so `/privacy/` serves `privacy/index.html`.

## Keeping it current

- The Mac link uses GitHub’s latest release and the asset name `Hermes.Bot.dmg`. Check both download links and the installation answer if that changes. The app’s file is still called Hermes Bot, which the installation answer says.
- The iPhone and iPad section describes private testing. Update it and the page description when availability changes. Check the privacy page against the app, Keychain and push relay when those change.
- The Mac pictures are 2× captures of the app’s SwiftUI window at 940 × 600 points, in light appearance. They use `Tools/fake-gateway.py` in groups mode with a short fictional Lisbon exchange, a personality for Trips and a reading suggestion for Reading List. The four views show Trips, its details, Weekend plans and the release checklist in Chats. The iOS pictures are the supplied pretend-gateway captures `wide-trips-light.png` and `lists-bots-light.png`. The numeric addresses shown in the pictures are loopback on the capture machine. Never use personal chats or a live gateway for site pictures.
- The winged mark and faces are transparent renders of `HermieArt` and `BotAvatar` from HermesBotUI. The clouds and flight paths are original SVG. The sharing image is a 1200 × 630 layout of the same artwork and Mac capture.
- The variable Latin fonts are Nunito and DM Sans from Fontsource. Their SIL Open Font Licenses are beside the WOFF2 files.
