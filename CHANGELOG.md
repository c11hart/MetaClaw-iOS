# MetaClaw release notes

## 0.1.0 · GitHub source candidate

MetaClaw connects an iPhone to an OpenClaw gateway you choose. Ask by text or voice, hear replies, name your assistant and optionally enable device actions. You supply the gateway and model. A local simulator example can demonstrate a scripted exchange without a live account.

- **MetaClaw** supports compatible Meta glasses for photo questions and, on supported models, lens display. Development uses Meta DAT 1.1.1 through Swift Package Manager.
- **MetaClawPhone** is an iPhone-only build with no Meta SDK, glasses controls or camera access.
- Both builds ask before connecting to a gateway. Changing the destination, token or model requires a fresh review. Device actions and optional ElevenLabs speech have separate controls.
- Privacy, terms and support are available offline. The repository includes simulator tests, a loopback gateway for development and scripts for inspecting device archives.

### Try it

Open `MetaClaw.xcodeproj`, choose **MetaClaw** and follow the [simulator demo](README.md#try-the-simulator-demo). It includes a scripted train question so you can check pairing and chat before supplying any credentials. For your own setup, read [what leaves the phone](PRIVACY.md).

### Compatibility and limits

The deployment target is iOS 26.2. Simulator checks used Xcode 27.3 and iOS 27.2. This package contains source only. Signed installs, live gateway compatibility, real voice routing and physical glasses still need device validation. Store distribution is paused pending [Meta SDK clarification](docs/META-REVIEW.md).
