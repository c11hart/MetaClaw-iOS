# Meta review for ClawLens

**Scope** — the glasses-enabled `ClawLens` target only. The separate `ClawLensPhone` target excludes the Meta toolkit. Keep the glasses release pending until the intended use, registration, hardware behavior and distribution path have been verified.

## App Store decision · December 15, 2026

**Hold the glasses build.** The [iOS integration guide](https://wearables.developer.meta.com/docs/develop/dat/build-integration-ios/#prerequisites) warns that App Store publishing is unsupported and identifies MFi accessory approval and SDK privacy information as concerns. The [December 9 support response](https://github.com/meta/meta-wearables-dat-ios/issues/404#issuecomment-7563217167) also describes the lack of MFi authorization guidance. Check the [open developer discussion](https://github.com/meta/meta-wearables-dat-ios/discussions/167) and recheck the current guide before any submission.

Meta [opened submissions on December 10](https://developers.meta.com/blog/submissions-open-ai-glasses/). That process covers approval for Meta’s production ecosystem. It does not establish that Apple accepts this iOS SDK. We found no published resolution for [DAT 1.1.1](https://github.com/meta/meta-wearables-dat-ios/tree/1.1.1). No build was submitted to Apple to obtain an individual ruling. Archive findings below are reasons to seek clarification, not a prediction of rejection.

Before distribution, verify the organization and project in Wearables Developer Center. Check the [submission requirements](https://wearables.developer.meta.com/docs/develop/dat/submit-and-publish/) for supported capabilities, the recent attested device connection, production channel and required public URLs. Review [DAT terms](https://wearables.developer.meta.com/terms/) for consent and evidence of user direction when sharing data with an external AI service. A local prompt alone cannot establish what an arbitrary gateway or its providers retain.

## Proposed use and data flows

ClawLens lets someone ask their own OpenClaw assistant about an object in front of them. For example, a person can point the glasses at a plant label, ask for the watering instructions, and hear the reply or read it on a supported display.

| Stage | What to declare and demonstrate |
| --- | --- |
| Registration | The user selects **Glasses → Connect to Glasses**. Meta AI handles registration and permissions. The production app validates the returning Universal Link before forwarding it to DAT. Test the [production configuration](REGISTRATION.md) with Developer Mode off. |
| Streaming | The user grants camera access and taps **Start Stream**. DAT delivers a live preview to the phone. The app’s chat API receives selected still images. It does not receive the live video stream. Show the visible LIVE state and **Stop Stream**. |
| Photo questions | **Capture & Ask** sends a new photo and prompt to the approved gateway, which may forward them to its AI provider. **Photos with voice questions** is a separate opt-in under **Settings → Assistant**. While streaming, each spoken question can then send a fresh image. A retry may repeat an upload. Use a staged scene free of bystanders. |
| Voice and replies | Speech recognition may use Apple services. Transcripts, recent messages and enabled device lookup results can reach the gateway. Optional ElevenLabs synthesis sends reply text to that service. Replies can be spoken or displayed via **Show replies on the lens** where supported. |
| Retention and controls | The app keeps local conversation text and photo indicators. Photo bytes are held in memory. **Clear Chat** removes local history. **Stop sharing** revokes future gateway access. Neither erases remote copies. Document the actual gateway and model providers, purposes, retention, deletion route and any use for model training before submitting. |

## Resolve with Meta

The [pinned iOS package](../ClawLens.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved) is DAT 1.1.1. Inspection of the SDK binary found linkage to Apple’s `ExternalAccessory` framework and a reference to `EAAccessoryManager`. The [app plist](../ClawLens/Info.plist) declares no `UISupportedExternalAccessoryProtocols` and no `external-accessory` background mode. SDK linkage alone does not establish how the framework is used at runtime.

1. **Accessory review.** Does DAT 1.1.1 use an MFi accessory protocol on any supported hardware or OS? If so, which plist entries, manufacturer authorization or supporting evidence should the developer provide to Apple? If the linkage is unused for these flows, can Meta provide a written explanation or a build without it?
2. **Privacy evidence.** No SDK-level `PrivacyInfo.xcprivacy` was found in the inspected artifacts. Can Meta provide a manifest or an inventory of collected data, required-reason API uses and supported versions? The app sets `MWDAT.Analytics.OptOut` to true. Confirm what registration, diagnostic or operational data still leaves the device with this setting. Compare [Meta’s analytics documentation](https://github.com/meta/meta-wearables-dat-ios) with the [app manifest](../PrivacyInfo.xcprivacy), the Xcode archive report and [Apple’s SDK requirements](https://developer.apple.com/support/third-party-SDK-requirements/).
3. **AI use and distribution.** Are user-configured gateways, downstream model providers, repeated opt-in photo uploads and optional third-party speech synthesis eligible for public distribution? What provider restrictions, consent, bystander notices, retention limits, contractual assurances or locale restrictions apply? Can a gateway be configured freely if the app cannot verify its downstream processing?
4. **Feature access.** Confirm supported device models, firmware, countries, production registration, display eligibility and intended Bluetooth and audio background behavior. Which approval or release channel permits distribution to ordinary users outside developer testing?

## Evidence to prepare

- Record the tested app build, signed identifiers, DAT version, glasses model, firmware and Meta AI version. Verify the callback domain and entitlement on the signed archive.
- Make a short hardware recording showing registration, consent, camera denial and recovery, a manual photo question, voice questions with automatic photos off and on, stopping the stream, and disconnection. Demonstrate lens output only on supported hardware. Redact tokens, identifiers and callback parameters.
- Supply a [working isolated review gateway](REVIEW-ACCESS.md), a vision-capable model, provider disclosures and live support and privacy URLs. Check the applicable [DAT terms](https://wearables.developer.meta.com/terms/), [acceptable use policy](https://wearables.developer.meta.com/acceptable-use-policy/) and [submission process](https://wearables.developer.meta.com/docs/develop/dat/submit-and-publish/) in the developer account. Record the outcome separately from Apple’s review.
