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

## Try it in the simulator

Use a Mac with Xcode and an iOS simulator. The deployment target is iOS 26.2. Development has been tested with Xcode 27.3.

1. Open `ClawLens.xcodeproj`. Allow Swift Package Manager to resolve the pinned [Meta Wearables Device Access Toolkit for iOS](https://github.com/meta/meta-wearables-dat-ios) (DAT 1.1.1). Review its [license](https://github.com/meta/meta-wearables-dat-ios/blob/1.1.1/LICENSE) before use.
2. Select the shared **ClawLens** scheme and an iPhone simulator. Press **Run**.
3. Choose a name. Leave the gateway fields empty and tap **Next** to explore onboarding, settings and the composer. Sending a question requires a gateway. Glasses features require physical hardware.

## Connect a gateway

1. Use an OpenClaw gateway you administer. The client uses a protocol 4 WebSocket node connection and the [Chat Completions HTTP endpoint](https://docs.openclaw.ai/gateway/openai-http-api). Enable `gateway.http.endpoints.chatCompletions.enabled` on the gateway and ensure both transports reach it. For photos, select a model that accepts images.
2. In **Settings → Connections**, enter the base address, for example `https://gateway.example.com`, then the gateway bearer token. Leave **Model** blank for `openclaw` or specify your agent with `openclaw/<agentId>`. The app adds `/v1/chat/completions` itself.
3. Check the connection. If pairing is required, inspect `openclaw devices list` on the gateway and [approve the matching device](https://docs.openclaw.ai/cli/devices) with `openclaw devices approve <requestId>`. Reconnect and send a short text question. A connected socket alone does not check the HTTP endpoint.

**Treat the token as an administrator credential.** Keep the gateway behind authenticated HTTPS on a trusted network. Use a direct address without credentials, redirects, query strings or fragments. Bare private addresses can use unencrypted HTTP and WebSocket connections, exposing the token and conversation on the network. Prefer an explicit HTTPS address with a trusted certificate.

## Run on an iPhone

Create your own ignored settings file before selecting a physical device.

```sh
cp Config/Local.example.xcconfig Config/Local.xcconfig
```

- In the copy, set `CLAWLENS_BUNDLE_ID` to a unique reverse-DNS identifier and `DEVELOPMENT_TEAM` to your Apple team ID. Use an Apple development profile that supports **Hotspot Configuration** and **Access Wi-Fi Information**. The callback scheme follows the bundle ID.
- For glasses development, pair the glasses in the Meta AI app and follow [Meta’s setup guide](https://wearables.developer.meta.com/docs/develop/) for developer verification and Developer Mode. Keep `META_APP_ID` at `0` and `META_CLIENT_TOKEN` empty for this mode. For an attested build use your own registration and matching app settings. Values compiled into an app can be extracted. Keep server secrets out of the build.
- Run on the iPhone. Use the **Glasses** tab to connect. Start streaming before using **Capture & Ask**. Keep bystanders’ privacy in mind.

Developer Mode is for development. Distributing a build is a separate process. Configure your own verified links and production registration, review the [DAT terms](https://wearables.developer.meta.com/terms/) and [acceptable use policy](https://wearables.developer.meta.com/acceptable-use-policy/), and follow [Meta’s submission process](https://wearables.developer.meta.com/docs/develop/dat/submit-and-publish/). This source tree includes no production association domain or distribution approval.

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

Run `python3 scripts/check-release.py` after staging changes. It checks the full Git index for common credential, signing, file and image metadata mistakes. Review the diff, commit identity and history separately. See the [release checklist](RELEASING.md) for device testing and distribution checks.

## License

Original ClawLens code and artwork are available under the [MIT License](LICENSE). Third-party software retains its own terms. Swift Package Manager downloads the Meta SDK separately. See the bundled [third-party notices](ClawLens/ThirdPartyNotices.txt).
