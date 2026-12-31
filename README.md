# AirSwipe for iPhone (unofficial build)

An IPA of [AirSwipe](https://github.com/nicorobinreal/aircue), an iPhone agent you talk to: say a task, and it taps, swipes and types in your apps. This build is made to be signed with a third-party signer such as Signulous, and has a few fixes of its own.

Unofficial. Not affiliated with the AirSwipe project, which has been called **Aircue** since version 0.5.0. This build is based on 0.4.1 and keeps the old name. In the phone app, 0.5.0 only changed the name and the shortcut link.

## Download

Get the newest IPA from [Releases](https://github.com/hotwheelz3000/airswipe-app/releases). Older builds stay there too.

## What you need

- iOS 26.4 or later, with Developer Mode on. Signing in with Claude needs iOS 27.
- A signer. The IPA has only an ad hoc signature, so it must be signed before it installs. The app is an Xcode UI test runner, so it probably needs a development-type signature to control other apps.
- Apple's developer disk image, mounted on the phone. Without it the app closes as soon as it opens. StikDebug with LocalDevVPN can mount it, again after each restart of the phone.
- A Claude or ChatGPT account, or an OpenAI or Anthropic API key.

## Setup

1. Sign the IPA and install it. Keep its plug-in, as the app is inside it.
2. Mount the developer disk image, then open AirSwipe.
3. Sign in, or add a key.
4. In AirSwipe's Settings, tap **Add the shortcut**, and choose that shortcut for the Action button in the iPhone's Settings.

## What to say

| Say | What it does |
|---|---|
| Any task, such as "open Settings and go to Battery" | Does it on the phone |
| "Pause", "next song", "volume up" or "scroll to the top" | Does it right away, without the model |
| "Hey Siri, set a timer for 10 minutes" | Hands it to Siri |
| "When I say good night, open Spotify, then go home" | Adds a phrase of your own |
| "Tap Library", "type hey" or "last app" | Does it right away, without the model |
| "Do that again" | Repeats the last command |
| "Close" or "close Spotify" | Goes to the Home Screen |
| "Stop" or "cancel" | Ends the task, and keeps listening |
| "Mic off" | Ends the task, turns off the microphone and closes the app |

While the microphone is on, what it hears is turned into text and sent to the AI provider, with pictures of the screen during a task. Turn it off when you don't use it. It can make mistakes, so check before it sends, buys or deletes something.

## What is different from the original

- **Microphone:** it comes back after dictation, a call or another app took it, and when you press the Action button or open the app. If iOS keeps it back behind another app, AirSwipe comes to the front for a moment.
- **Echo cancellation:** podcasts and music on the phone are kept out of the microphone, and the model is told when another app plays sound. There is a switch in Settings.
- **Background talk:** while another app plays sound, or after several lines of talk, only what starts like a command counts. The rest is ignored on the phone, without a vibration. Right after the Action button, anything counts.
- **"Computer" switch:** if you turn it on in Settings, only commands that start with "computer" count while audio plays.
- **Claude:** if it goes quiet behind another app, AirSwipe comes to the front for a moment to wake it, at most twice per task. If that fails, the task ends with a sound.
- **Old commands:** what waited for more than 15 seconds is dropped.
- **Closing:** "mic off" is the only phrase that closes the app. "Stop" only ends the task. A shortcut can do it too, by getting the contents of `http://127.0.0.1:8723/quit`.
- **Your phrases:** a phrase does a list of steps in order. Add one in Settings or by voice, and remove one with "forget good night".
- **Siri:** what starts with "Hey Siri" goes to Siri, which may not hear it by itself while AirSwipe uses the microphone. AirSwipe lets go of the microphone meanwhile, and comes to the front for a moment afterwards to take it back.
- **Closing when unused:** after 5 minutes without a command that did something, or a touch in the app. There is a switch in Settings.
- **Instant basics:** opening and switching apps, scrolling, going back or home, tapping by name, typing, pausing, skipping and the volume run on the phone without asking the model. Other apps are learned the first time the model opens them. What isn't clear still goes to the model.
- **Typing:** messages get normal capital letters and punctuation.

"Automation Running" on the screen comes from iOS, and goes away when the app closes. iOS may ask for the passcode when the app starts. In the iPhone's Settings, under Developer, turn on Enable UI Automation.

## In this repo

- `app/`: AirSwipe's phone app, copied from 0.4.1 (commit `e2554c2`), with the changes above. `git log -p app/` shows them.
- `VERSION`: this build's version. Two parts only, like `1.0`, as Signulous doesn't sign others.
- `.github/workflows/build-ipa.yml`: builds every branch on a Mac. `main` publishes the IPA as a release.

To move to a newer version, replace `app/` with the one from the new release, put the changes back in, and raise `VERSION`.

## License

AirSwipe is under the Apache License 2.0 (`LICENSE`). Parts of the app have their own terms: see `app/NOTICE`.
