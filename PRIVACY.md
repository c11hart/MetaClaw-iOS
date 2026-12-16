# What ClawLens shares

ClawLens has no hosted backend of its own. Which services handle your information depends on your gateway, your model provider and the features you enable.

| Feature | What happens |
| --- | --- |
| Connection | The app contacts the gateway you enter. Pairing sends a device public key, a derived device ID, a signed challenge, app and locale information, and authentication credentials. The same app installation can be recognized across gateways. |
| Text and voice chat | Each request sends your system prompt and up to 40 recent user and assistant messages from the active gateway session. Your gateway may forward them to a model or other tools and keep logs. Use a gateway you control. |
| Speech recognition | Microphone and speech access are requested when you use voice. Hands-free mode listens for your chosen name while active. If on-device recognition is unavailable, Apple may process audio, including speech before a wake word. Transcribed questions go to your gateway. |
| Glasses | Meta’s toolkit handles device connection, streaming and permissions. This build sets the SDK analytics opt-out. The Meta AI app and glasses have their own settings and data practices. Replies can appear on supported displays. |
| Photos | **Capture & Ask** sends a fresh photo with your question. **Photos with voice questions** is off by default. Enabling it can send a photo with each spoken question while streaming. Network retries of the same request may repeat the upload. Later chat requests do not replay the image. |
| Device actions | These are off by default. Enabling them allows model output to trigger actions without an additional in-app prompt each time. They can read contacts, calendar and location, create events or reminders, set timers and open links or apps. Lookup results can go to your gateway in a follow-up. Replies may quote those results. iOS permissions still apply. |
| Spoken replies | iOS speech is the default. If you enable ElevenLabs and supply a key and voice ID, reply or preview text goes to ElevenLabs for speech synthesis. Audio and lens content may be visible or audible to others. |

## Control your data

- In **Settings → Assistant**, review your prompt and the two privacy switches. Changing the address or bearer token starts a new chat context and turns those switches off. Existing chat stays visible locally. Your custom prompt and voice preferences still apply, so review them before switching servers.
- The app keeps the last 200 messages plus the system prompt when needed. The history file uses iOS data protection until first unlock and is marked for exclusion from backup. It stores text, timestamps and photo indicators. Photo bytes stay in memory while in use. Raw device lookup results are excluded from later chat context, but an assistant’s answer can contain the same information.
- Use **Clear Chat** to clear the local conversation. Addresses, preferences and custom prompts live in app settings. Keep credentials out of these fields. Gateway tokens, saved connection credentials, device credentials and the ElevenLabs key use the iOS Keychain, which can survive an app reinstall.
- To disconnect, clear the active token and address, long-press saved connections to remove their copies, and revoke device access and credentials on the gateway. Clear the ElevenLabs key separately. Revoke system permissions in iOS Settings.
- Turning a feature off does not undo an action already started or recall data already shared. To delete remote records, consult the gateway operator and service providers.

## For developers

Use test accounts and synthetic data. Redact addresses, screenshots, logs, profiles and result bundles before sharing. Keep `Config/Local.xcconfig` private and review the [privacy manifest](PrivacyInfo.xcprivacy) against the exact services and SDKs in any build you distribute.
