# ClawLens release notes

## 0.1.0 · Source release candidate

ClawLens connects an iPhone to an OpenClaw gateway you choose. Ask by text or voice, hear replies, name your assistant and optionally enable device actions. You supply the gateway and model. A local simulator example can demonstrate a scripted exchange without a live account.

- **ClawLens** supports compatible Meta glasses for photo questions and, on supported models, lens display. Development uses Meta DAT 1.1.1 through Swift Package Manager.
- **ClawLensPhone** is an iPhone-only build with no Meta SDK, glasses controls or camera access.
- Both builds ask before connecting to a gateway. Changing the destination, token or model requires a fresh review. Device actions and optional ElevenLabs speech have separate controls.
- Privacy, terms and support are available offline. The repository includes simulator tests, a loopback gateway for development and scripts for inspecting device archives.

Start with the [setup guide](README.md) and [data flows](PRIVACY.md). The deployment target is iOS 26.2. This candidate contains source code only. Signed device behavior, live gateway compatibility, glasses hardware and store approval require separate validation. Read the [current Meta distribution assessment](docs/META-REVIEW.md) before distributing a glasses-enabled build.
