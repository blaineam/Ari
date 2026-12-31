<p align="center">
  <a href="https://wemiller.com/apps/ari-helper/"><img src="docs/readme/icon.png" width="128" height="128" alt="Ari Helper's app icon"></a>
</p>

<h1 align="center">Ari Helper</h1>

<p align="center"><b>Ask anything. Point at anything.</b></p>

<p align="center">
  <a href="https://apps.apple.com/app/id6480045555"><img src="docs/readme/app-store.png" height="44" alt="Get Ari Helper on the App Store"></a>&nbsp;
  <a href="https://wemiller.com/apps/ari-helper/"><img src="docs/readme/website.png" height="44" alt="See more on the website"></a>
</p>

<p align="center">
  <img src="docs/readme/hero.webp" width="100%" alt="Four Ari screens on an iPhone: a generated owl in a wizard outfit, a question about a barn owl photo, the live camera explaining a rock, and a person being brushed out of a holiday photo">
</p>

Ask Ari for an owl in a wizard outfit, and you get an owl in a wizard outfit. Point the camera at a rock, and you find out it's probably sandstone. Some days you need both.

Ari is an AI assistant for iPhone, iPad, Mac and Apple Watch, and you choose the brain. It can be Apple Intelligence, a model that lives on your device, one on your own computer, or a cloud service you have a key for.

## What Ari gets up to

- **One chat, any model.** Start with one, ask another for a second opinion, and stay in the same conversation.
- **Look at Something.** Point the camera and ask out loud. Ari answers, reads it to you, and listens for the next question.
- **Photo Studio.** Brush over a leash, a sign or a stranger, and it's gone. Repair, colorize and enlarge old photos too, right on your device.
- **Film Studio.** Write a film one shot at a time, keep the takes that work, and clean up old video.
- **Soundboard.** Describe a song and hear it, made with your own Suno or ElevenLabs account.
- **A wrist to talk to.** Ask from your Apple Watch, and the answer streams in from your iPhone.

AI makes mistakes, and Ari is no exception. Check the answers that matter.

## Who hears what

With a model on your device, no AI company sees your questions. With a cloud service, that company sees what you send it, and bills you directly. Fortress Mode limits Ari to the services you trust.

## Included, and Pro

| Included | Ari Pro |
|---|---|
| Chat with on-device models, up to three installed | As many models as you like |
| Apple Intelligence | Cloud services, and models on your own computer |
| Fortress Mode | Film Studio and Soundboard |
| | Code Sessions on the Mac, and sending work between devices |

Pro is optional. You can pay monthly, yearly, or once for good, and it's also part of the Miller Suite and Ultimate plans. [Prices are here](https://wemiller.com/apps/ari-helper/pricing/). If you bought Ari before Pro existed, you keep every feature.

## Get it

[Ari Helper is on the App Store](https://apps.apple.com/app/id6480045555) for iOS, iPadOS, macOS and watchOS 26 or later. You buy the app once, and Pro is extra if you want it.

## Build it yourself

You need a Mac with a current version of Xcode. The first build takes a while.

```sh
git clone https://github.com/blaineam/Ari.git
cd Ari
echo '{}' > Ari/Suite/MillerSuiteRegistry.json
open Ari.xcodeproj
```

The third line makes an empty stand-in for a file that isn't in this repository. Choose your own team and bundle identifiers under Signing, then press Run. [The building guide](docs/BUILDING.md) has the details.

## Lend a brain

Bugs, ideas and pull requests are all welcome. [Open an issue](https://github.com/blaineam/Ari/issues), or read [how to contribute](CONTRIBUTING.md) first. We keep things friendly here, and the [code of conduct](CODE_OF_CONDUCT.md) says how. For a security problem, please use **Report a vulnerability** on the Security tab.

## License

Ari's code is free software under the [GNU AGPL, version 3 or later](LICENSE). Read it, learn from it, change it and share it, as long as you pass the same freedoms on.

The name, icon and artwork stay with Ari, and [TRADEMARKS.md](TRADEMARKS.md) explains what that means for a fork. Parts made by other people keep [their own licenses](THIRD-PARTY-NOTICES.md).

<p align="center"><sub>Made by <a href="https://wemiller.com">Blaine Miller</a>, along with <a href="https://wemiller.com/apps/">a whole family of apps</a>.</sub></p>
