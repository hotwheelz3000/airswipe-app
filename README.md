# Airswipe IPA (unofficial build)

Builds an IPA of [AirSwipe](https://github.com/nicorobinreal/airswipe), an iPhone agent you talk to with the Action button, so it can be signed with a third-party signer such as Signulous. Not affiliated with the AirSwipe project.

- `app/`: AirSwipe's phone app, copied from v0.4.1 (commit `e2554c2`). Changes from the original:
  - `app/package.sh` also sets the app's version.
  - `Voice.swift`, `Claude.swift`, `Main.swift`: a lost microphone is taken back when you press the Action button or open the app, when the other app lets go of it, and every 2 seconds until then. Claude Code's page waits for it.
  - `Claude.swift`, `Pixel.swift`, `Model.swift`: messages are typed with normal capital letters and punctuation.
- `VERSION`: this build's version. Two parts only, like `1.0`.
- `.github/workflows/build-ipa.yml`: builds every branch on a Mac; `main` publishes the IPA as a release.

The IPA has only an ad hoc signature, so it must be signed before it installs. The app is an Xcode UI test runner: it needs Developer Mode, and probably a development-type signature to control other apps.

## Update to a newer AirSwipe

Replace `app/` with the one from the new AirSwipe release, put these changes back in, and raise `VERSION`. `git log -p app/` shows them.

## License

AirSwipe is under the Apache License 2.0 (`LICENSE`). Parts of the app have their own terms: see `app/NOTICE`.
