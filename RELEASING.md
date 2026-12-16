# Release checklist

## Before sharing source

- [ ] Confirm permission to publish the original code and artwork under the proposed license. Check dependency terms and attribution, including [Meta’s DAT terms](https://wearables.developer.meta.com/terms/). Keep SDK binaries, sign-in material and local builds out of Git.
- [ ] Inspect `git status --short`, `git diff --cached`, `git log --all --format=fuller` and `git tag`. Run `python3 scripts/check-release.py`. The checker only reads indexed files. Review all branches, history, author metadata, hosted assets, automation logs and repository settings before making a private project public.
- [ ] Clone into an empty directory. Without a local config, resolve the pinned package, build the shared scheme and run both suites using the [test commands](README.md#development).
- [ ] Check onboarding with empty settings. Verify the app has no default gateway, account, team, client token or production callback domain. Confirm both privacy switches start off.
- [ ] Document tested environments and any unverified features. Avoid sharing personal screenshots, test bundles or device logs.

## Before distributing a build

- [ ] Sign with your own team, App ID and entitlements. Confirm device registration, callback handling and any required verified domain under your own account. Review [Meta’s submission requirements](https://wearables.developer.meta.com/docs/develop/dat/submit-and-publish/) and applicable Apple distribution requirements.
- [ ] On a test gateway, verify pairing, text replies, reconnection, token rotation, and switching accounts without transferring previous messages. Confirm a failed connection gives useful guidance.
- [ ] On an iPhone, exercise microphone and speech denial, hands-free start and stop, interruptions, lock and unlock, and speaker and Bluetooth routing. Test optional voice synthesis with a disposable key.
- [ ] Test pairing, disconnection and recovery on supported glasses. Verify streaming, manual capture, photo opt-in and withdrawal, and display behavior on a compatible model. Confirm what actually reaches the gateway.
- [ ] With disposable contact and calendar data, check that model-directed device actions stay blocked by default and respect iOS permission denial. Verify chat clearing and credential removal.
- [ ] Verify the archived build’s privacy manifest, third-party notices and data flows. Publish accurate disclosures for the services you operate. Complete required reviews before distributing the app.
