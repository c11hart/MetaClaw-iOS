<p align="center">
  <img src="MetaClaw/Assets.xcassets/AppIcon.appiconset/MetaClaw.png" width="88" alt="">
</p>

# MetaClaw for iOS

**[Try the HUD demo on metaclawapp.com](https://metaclawapp.com/)** to see simulated lens replies in your browser. No glasses or Xcode required.

Talk to your own [OpenClaw](https://docs.openclaw.ai/) assistant from your iPhone or ask about what you see through compatible Meta glasses. For example, with **Photos with voice questions** enabled, start a stream, point the camera at a plant label and ask how often to water it. Hear the answer on your phone or read it on a supported lens display.

**Build from source in Xcode.** MetaClaw is an independent iOS client. It is unaffiliated with Meta, OpenClaw and other projects with a similar name. You supply the gateway and model. You can try a scripted conversation in the simulator without an account, keys or glasses. App Store distribution is on hold pending [Meta SDK guidance](docs/META-REVIEW.md).

[iOS simulator demo](#try-the-simulator-demo) · [Connect OpenClaw](#connect-a-gateway) · [Set up glasses](#run-on-an-iphone-with-glasses) · [Privacy](PRIVACY.md) · [Contribute](CONTRIBUTING.md)

<p align="center">
  <img src="docs/media/welcome.png" width="30%" alt="MetaClaw welcome screen">
  <img src="docs/media/conversation.png" width="30%" alt="Chat with Nova using text or the microphone">
  <img src="docs/media/settings.png" width="30%" alt="Settings in dark mode with connections, voice, assistant and help">
</p>

*The full MetaClaw scheme running in the iPhone simulator before pairing.*

## What you can do

- **Chat by text or voice.** Choose your assistant’s name and wake word. The default is Nova. Use iOS speech or opt into ElevenLabs with your own credentials.
- **Ask about a photo.** Select **Capture & Ask** to send a still image and “What do you see?” to a vision-capable model. To ask your own question aloud with a photo, opt into **Settings → Assistant → Photos with voice questions**. While streaming, that setting can send a new image with every spoken question.
- **Choose what the assistant can access.** Device actions start off. If enabled, the assistant can create reminders or events automatically. You review each request to read private data or open an app on your iPhone. [Review the data flows](PRIVACY.md) first.

## Try the simulator demo

Use a Mac with Xcode and an iOS 26.2 or newer simulator. The optional demo server was tested with Node.js 26.7.0. It has no npm dependencies.

1. Download the source from **Code → Download ZIP** or clone the repository. Open `MetaClaw.xcodeproj` in Xcode and let Swift Package Manager resolve the pinned [Meta Wearables DAT 1.1.1](https://github.com/meta/meta-wearables-dat-ios/tree/1.1.1).
2. Select the **MetaClaw** scheme and an iPhone simulator, then press **Run**. You can leave the gateway blank to browse the app. For a scripted chat, run this command from the repository root on the same Mac.

   ```sh
   node scripts/review-gateway/server.mjs
   ```

3. Enter the printed `127.0.0.1:<port>` address during onboarding or under **Settings → Connections**. Enter `fixture` as the token and leave **Model** blank. Use sample data only.
4. Tap **Review sharing & connect**, check the destination, then **Allow sharing & connect**. Finish onboarding and ask “Which platform is my train on?” The local server always gives a sample answer mentioning **Platform 3**.
5. Choose **Stop sharing** in Connections and press Control-C in the terminal. The server listens only on this Mac. Never expose it through a tunnel. It cannot serve a physical phone.

## Connect a gateway

1. Use an OpenClaw gateway you administer. MetaClaw uses a protocol 4 WebSocket connection for pairing and the [Chat Completions endpoint](https://docs.openclaw.ai/gateway/openai-http-api) for questions. Enable `gateway.http.endpoints.chatCompletions.enabled` and make sure both transports reach the gateway.
2. Open **Settings → Connections**. Enter the HTTPS base address first, such as `https://gateway.example.com`, then your bearer token. Leave **Model** blank for `openclaw` or specify `openclaw/<agentId>`. The app adds `/v1/chat/completions`.
3. Review the destination and model before approving sharing. If pairing is requested, inspect `openclaw devices list` and [approve only the matching device](https://docs.openclaw.ai/cli/devices) with `openclaw devices approve <requestId>`. Reconnect and send a short text question.

**Treat your token as an administrator credential.** Use a trusted HTTPS address without credentials, redirects, query strings or fragments. Plain HTTP can expose both your token and your conversation. Keep tokens out of source, screenshots and issue reports.

Addresses without a scheme use HTTPS and WSS except on loopback. The simulator demo uses local HTTP and WebSockets. A local gateway can also use an explicit `http://` or `ws://` address. Review the cleartext warning before connecting.

Changing the gateway, bearer token or model requires fresh approval. If the Keychain cannot save or remove a credential, unlock the phone and retry the change before approving sharing. Older installations may ask for a new review to bind approval to the saved credential. **Stop sharing** disconnects the gateway. ElevenLabs has its own switch under **Voice & listening**.

## If a chat is interrupted

- **Missing reply.** The gateway may have acted even if a reply never arrived. Check the result before selecting **Send Again**. MetaClaw retries automatically only for connection failures before delivery. Cancelled and unanswered questions stay out of later requests.
- **Locked history.** Unlock the phone and choose **Try Again** if chat stays paused. **Clear Chat** removes the transcript and any local recovery copy. If it fails, the app tells you so you can retry. Your gateway may retain its own records.

## Run on an iPhone with glasses

1. Copy the example configuration once. Edit only the ignored local copy.

   ```sh
   cp -n Config/Local.example.xcconfig Config/Local.xcconfig
   ```

2. Set `DEVELOPMENT_TEAM` and a unique `METACLAW_BUNDLE_ID`. The full scheme needs a profile supporting **Hotspot Configuration** and **Access Wi-Fi Information**. Keep `META_APP_ID` at `0` and the client token empty for Developer Mode.
3. Follow [Meta’s setup guide](https://wearables.developer.meta.com/docs/develop/dat/getting-started-toolkit) to verify your developer account, pair the glasses in Meta AI and enable Developer Mode. See [registration details](docs/REGISTRATION.md) for callback settings.
4. Run **MetaClaw** on the iPhone. Connect your gateway and verify a typed question. Then choose **Glasses → Connect to Glasses**, complete the permission flow and tap **Start Stream**.
5. Point at a non-sensitive object. Use **More actions → Capture & Ask** in chat, then **Stop Stream** when finished. Get permission before photographing anyone. For supported displays, enable **Show replies on the lens**.

## Troubleshooting

| Symptom | First check |
| --- | --- |
| No Glasses tab | Select **MetaClaw**. The optional **MetaClawPhone** scheme excludes glasses, camera support and the Meta SDK from its archive. |
| Demo prints no address | Check `node --version` against the tested version. Use the port printed on the latest launch. |
| Connected but no answer | Pairing tests the socket. Check the HTTP endpoint, token, model and reverse proxy routing separately. |
| Text works but photos fail | Check camera access, the live stream and whether the configured model accepts images. |
| Registration does not return to the app | Verify Developer Mode, your signing team, bundle ID and the [callback configuration](docs/REGISTRATION.md). |

## Development

The project was tested with Xcode 27.3 and an iOS 27.2 simulator. Real glasses, signed installs and live gateway behavior still require device validation. See [contributing and tests](CONTRIBUTING.md), [security reporting](SECURITY.md) and the [release notes](CHANGELOG.md).

## License

The [MIT License](LICENSE) covers original MetaClaw code and artwork. Swift Package Manager downloads Meta’s SDK separately. Review the [SDK license](https://github.com/meta/meta-wearables-dat-ios/blob/1.1.1/LICENSE), [DAT terms](https://wearables.developer.meta.com/terms/), [acceptable use policy](https://wearables.developer.meta.com/acceptable-use-policy/) and [third-party notices](MetaClaw/ThirdPartyNotices.txt).
