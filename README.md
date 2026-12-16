<p align="center">
  <img src="ClawLens/Assets.xcassets/AppIcon.appiconset/ClawLens.png" width="96" alt="">
</p>

# ClawLens for iOS

ClawLens connects your iPhone to your own [OpenClaw](https://docs.openclaw.ai/) gateway. Type a question, speak it, or ask about a photo from compatible Meta glasses. The phone works on its own for text and voice.

- Choose a name and wake word. The default is **Nova**.
- Hear replies with the iOS voice or connect your own ElevenLabs account.
- Pair compatible glasses for camera questions and, on supported models, a lens display.
- Opt into device actions such as creating reminders or checking your calendar. Review [what leaves the phone](PRIVACY.md) before enabling them.

This is an independent developer project. The repository contains the iOS client, tests and setup instructions. You supply the gateway, model access and any hardware. There is no hosted service or preconfigured account.

## Choose a build

| Shared scheme | What you can use | Distribution status |
| --- | --- | --- |
| **ClawLens** | iPhone and iPad client with optional Meta glasses, camera questions and supported lens displays | Developer build. [Meta’s iOS distribution warning](docs/META-REVIEW.md) still applies to DAT 1.1.1. |
| **ClawLensPhone** | iPhone text, voice and optional device actions. No glasses, camera input or Meta SDK in the app. | Candidate for a separate App Store review. No public build is offered here. |

Both schemes build from this repository. Xcode may resolve DAT for the shared project even when building the phone scheme. The phone app excludes the SDK from its dependencies and archive.

## Try it in the simulator

Use a Mac with Xcode and an iOS simulator. The deployment target is iOS 26.2. Development has been tested with Xcode 27.3.

1. Open `ClawLens.xcodeproj`. Allow Swift Package Manager to resolve the pinned [Meta Wearables Device Access Toolkit for iOS](https://github.com/meta/meta-wearables-dat-ios) (DAT 1.1.1). Review its [license](https://github.com/meta/meta-wearables-dat-ios/blob/1.1.1/LICENSE) before use.
2. Select **ClawLensPhone** or **ClawLens** and an iPhone simulator. Press **Run**.
3. Choose a name. Leave the gateway fields empty and tap **Next** to explore onboarding, settings and the composer. Sending a question requires a gateway. Glasses features require physical hardware. To try a scripted chat with no account, use the [local simulator gateway](docs/REVIEW-ACCESS.md#check-the-client-locally).

## Connect a gateway

1. Use an OpenClaw gateway you administer. The client uses a protocol 4 WebSocket node connection and the [Chat Completions HTTP endpoint](https://docs.openclaw.ai/gateway/openai-http-api). Enable `gateway.http.endpoints.chatCompletions.enabled` on the gateway and ensure both transports reach it. For photos, select a model that accepts images.
2. In **Settings → Connections**, enter the base address, for example `https://gateway.example.com`, then the gateway bearer token. Leave **Model** blank for `openclaw` or specify your agent with `openclaw/<agentId>`. The app adds `/v1/chat/completions` itself.
3. Choose **Review sharing & connect**. Check which gateway and model will receive your data. Choose **Allow sharing & connect** only if you trust the gateway and its downstream services. If pairing is required, inspect `openclaw devices list` on the gateway and [approve the matching device](https://docs.openclaw.ai/cli/devices) with `openclaw devices approve <requestId>`. Reconnect and send a short text question. A connected socket alone does not check the HTTP endpoint.

Use **Settings → Connections → Stop sharing** to disconnect. Editing the gateway, token or model also requires fresh permission. Chat history stays on your device until you clear it. ElevenLabs has a separate sharing choice in **Voice & listening**. Find privacy, terms and support in **Settings → About**.

**Treat the token as an administrator credential.** Keep the gateway behind authenticated HTTPS on a trusted network. Use a direct address without credentials, redirects, query strings or fragments. Bare private addresses can use unencrypted HTTP and WebSocket connections, exposing the token and conversation on the network. Prefer an explicit HTTPS address with a trusted certificate.

## Run on an iPhone

Create your own ignored settings file before selecting a physical device.

```sh
cp Config/Local.example.xcconfig Config/Local.xcconfig
```

- Set `DEVELOPMENT_TEAM` to your Apple team ID. Use a unique bundle ID for each scheme you sign.
- For **ClawLensPhone**, set `CLAWLENS_PHONE_BUNDLE_ID` and run on your iPhone. No Meta registration is needed.
- For **ClawLens**, set `CLAWLENS_BUNDLE_ID` and use an Apple development profile that supports **Hotspot Configuration** and **Access Wi-Fi Information**. The callback scheme follows the bundle ID.
- For glasses development, pair the glasses in the Meta AI app and follow [Meta’s setup guide](https://wearables.developer.meta.com/docs/develop/) for developer verification and Developer Mode. Keep `META_APP_ID` at `0` and `META_CLIENT_TOKEN` empty for this mode. For an attested build use your own registration and matching app settings. Values compiled into an app can be extracted. Keep server secrets out of the build.
- Run on the iPhone. Use the **Glasses** tab to connect. Start streaming before using **Capture & Ask**. Keep bystanders’ privacy in mind.

Developer Mode is for development. Distributing a build is a separate process. Follow the [production registration instructions](docs/REGISTRATION.md), review the [DAT terms](https://wearables.developer.meta.com/terms/) and [acceptable use policy](https://wearables.developer.meta.com/acceptable-use-policy/), and follow [Meta’s submission process](https://wearables.developer.meta.com/docs/develop/dat/submit-and-publish/). This source tree includes no production association domain or distribution approval.

## Development

Run unit and UI tests on a dedicated simulator. Use `xcrun simctl list devices available` to find its identifier and set `UDID` in your shell. The UI tests expect English and portrait orientation.

```sh
for suite in ClawLensTests ClawLensUITests; do
  xcodebuild test -project ClawLens.xcodeproj -scheme ClawLens \
    -destination "id=$UDID" -onlyUsePackageVersionsFromResolvedFile \
    -parallel-testing-enabled NO -only-testing:"$suite" \
    CODE_SIGNING_ALLOWED=NO || exit 1
done
```

For the phone scheme, run the signed connection and chat test with Node.js on the simulator’s Mac. This uses fictional data on loopback and writes screenshots to an Xcode test result outside the project.

```sh
node --test scripts/review-gateway/server.test.mjs
UDID="$UDID" RESULTS="$(mktemp -d)" scripts/test-phone
```

Run `python3 scripts/check-release.py` after staging changes. It checks the full Git index for common credential, signing, file and image metadata mistakes. Review the diff, commit identity and history separately. See the [release checklist](RELEASING.md) for device testing and distribution checks.

## License

Original ClawLens code and artwork are available under the [MIT License](LICENSE). Third-party software retains its own terms. Swift Package Manager downloads the Meta SDK separately. See the bundled [third-party notices](ClawLens/ThirdPartyNotices.txt).
