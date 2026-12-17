# MetaClaw on the App Store

Submission worksheet for the **MetaClawPhone** iPhone target, US English. The public name is **MetaClaw**. Verify availability, rights and the signed archive before using this copy. Prepare one listing. Treat the glasses build as a possible future update, subject to review under [Apple’s guidelines, including 4.3](https://developer.apple.com/app-store/review/guidelines/#spam).

## Product page

| Field | Proposed value |
| --- | --- |
| Name | MetaClaw |
| Subtitle | Talk to your own AI gateway |
| Primary category | Productivity |
| Price | Free |
| Keywords | assistant,dictation,chat,prompts,reminders,calendar,speech,conversation,transcript,self-hosted |
| Promotional text | Start a question by typing, then ask a follow-up out loud. MetaClaw connects your iPhone to the OpenClaw gateway you choose. |

### Description

```text
Talk to your own OpenClaw assistant from your iPhone. MetaClaw requires a working OpenClaw gateway, its access token and a model configured on that gateway.

Type a question on the train. Later, tap the microphone and ask a follow-up. Read the answer in your conversation or hear a spoken reply. You can keep using text chat without microphone access.

Make it yours
Choose a name for your assistant and tell it how you like answers to sound. Turn on hands-free listening to use your chosen wake word while the app is open. Use the built-in iOS voice or supply your own ElevenLabs credentials for speech.

Choose what to share
Review the destination and model before connecting. Your gateway receives your prompts, recent conversation and transcribed questions. It may share them with other AI providers. You can stop future sharing in Connections and clear local chat separately.

Optional device actions
With your permission, your assistant can check your schedule, find a contact or add a reminder. Automatic actions start off. Once enabled, the assistant can create reminders and events automatically. Review each private lookup and handoff to another app separately. Approved lookup results can go to your gateway. Only enable this for a gateway you trust.

MetaClaw is an independent client. Gateway hosting and AI service are separate. Your providers may charge for usage. Check important answers and actions for accuracy.
```

Apple limits the [name and subtitle](https://developer.apple.com/help/app-store-connect/reference/app-information/app-information/) to 30 characters each. [Version field limits](https://developer.apple.com/help/app-store-connect/reference/app-information/platform-version-information/) are 170 characters for promotion, 4,000 characters for the description, 100 bytes for keywords and 4,000 bytes for review notes. Omit What’s New for the first release.

### Screenshot sequence

Capture the submitted build at [Apple’s accepted iPhone sizes](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications/). Use fictional examples on a test device, with no visible credentials, device names or real conversations.

1. **Ask a follow-up** — show an actual typed question and two responses about planning a picnic.
2. **Speak while the app is open** — show the listening state and stop control.
3. **Choose your assistant’s voice** — show Voice & listening with the iOS voice selected.
4. **Decide what your assistant can do** — show the Assistant page with automatic actions off.

## Private review notes

First complete [review access](REVIEW-ACCESS.md). Supply a live review-only service and verify access from a fresh device. Replace every bracketed item privately in App Store Connect. Include a reachable review contact. Give reviewers working access to optional integrations included in the build using dedicated, restricted credentials. Keep these out of source control. See [App Review guidelines 2.1 and 5.1](https://developer.apple.com/app-store/review/guidelines/).

```text
MetaClaw is an independent iPhone client for user-supplied OpenClaw gateways. There is no MetaClaw account, purchase flow or bundled AI service. This build needs no accessory. It has no camera feature or background audio mode.

Review gateway [HTTPS base URL]
Review token [dedicated token]
Model [exact value or leave blank]
Gateway AI provider and retention [verified service and policy]
Device pairing [tested first-use instructions and assistance contact]

1. Tap Get Started. Keep Nova as the assistant name. Leave the gateway fields empty, tap Next and finish onboarding.
2. Open Settings > Connections. Enter the review address first, then Token and Model. Tap Review sharing & connect. Check the destination and disclosure. Choosing Don't allow leaves it disconnected. Reopen the review and tap Allow sharing & connect to continue.
3. Once Connected, open the Nova tab and send "Suggest two picnic foods." Ask "Which one travels better?" to test conversation context.
4. For voice, tap the microphone, allow microphone and speech recognition, ask a question and tap the stop control when done. Text works if access is denied. Under Settings > Voice & listening, turn on Enable Hands-Free, return to the Nova tab and keep the app in front. Say "Nova" to start. Turn it off after testing.
5. The iOS voice is the default. To test optional speech synthesis, select Use ElevenLabs, review the disclosure and tap Allow sharing. Enter [review API key] and [voice ID]. Tap Preview voice. This sends text to ElevenLabs. Turn it off after testing.
6. In Settings > Assistant, inspect Automatic device actions. Cancel the confirmation to leave it off. To exercise actions, use a test device with fictional data, tap the switch again, choose Enable and ask Nova for a reminder to pack a picnic blanket. Grant Reminders access only if desired. Verify the result in Reminders, remove any test item and turn the option off.
7. Use Settings > Connections > Stop sharing to disconnect. This does not delete prior requests or revoke the separate ElevenLabs choice. Use More actions > Clear Chat in the conversation to remove local history. See Settings > About for the privacy policy, terms and support.
```

## App Privacy working sheet

The [phone manifest](../Config/Phone/PrivacyInfo.xcprivacy) currently marks six categories as linked to the user, used for app functionality and excluded from tracking. Those are starting assumptions to verify. Apple’s [App Privacy definitions](https://developer.apple.com/app-store/app-privacy-details/) turn on who can access transmitted data and whether access extends beyond serving the request. Processing confined to the phone and data Apple alone collects are treated separately. Optional features can still count.

For each row, record the recipient, retention period, deletion path, whether a device or account identifies the person, and any use beyond functionality. Distinguish what users run themselves from services the publisher or its partners administer. Verify service contracts and logs before completing the questionnaire.

| Data type | Decision to verify |
| --- | --- |
| Other User Content | The gateway receives the system prompt, up to 40 recent messages, transcribed questions and enabled action results such as calendar entries. Check gateway and model retention, including logs and training uses. Optional ElevenLabs receives reply or preview text. |
| Device ID | Pairing uses a public key and derived identifier. Check how the gateway retains device records. A hashed public key can still identify an installation. |
| Contacts | Opted-in lookups can return names, numbers and email addresses to the gateway. Check retention of those results and any quoted answers. |
| Precise Location | A permitted lookup may share a detailed address or coordinate. Verify what is retained with precise access enabled. |
| Coarse Location | Check town-level and rounded results when precise access is off or accuracy is poor. |
| Audio Data | Verify this manifest entry carefully. Speech recognition can involve Apple. The gateway chat path sends transcripts, and ElevenLabs receives text to synthesize. Establish whether the publisher or a partner retains actual voice recordings or other audio. Reconcile the manifest if the evidence differs. |
| Additional categories | Check account-level IDs, support submissions, stored IP addresses, service telemetry and any explicit email or message collection. Do not classify every possible free-form prompt as a separate data type. No photo input, advertising or payments are planned for this target. |

- [ ] Record the final collection, purpose, linkage and tracking answers for each applicable data type. Include any provider use for analytics, personalization or other purposes. Reconcile the archive privacy report, manifest, questionnaire and public policy.
- [ ] Verify the sharing sheet appears before a connection. Test refusal, revocation, and renewed permission after changing the gateway, token or model. Confirm ElevenLabs and device actions each require their own choice. Verify actual recipients and protections under [guidelines 5.1.1 and 5.1.2](https://developer.apple.com/app-store/review/guidelines/#privacy).
- [ ] Publish working support and privacy URLs. Include a support contact, retention and deletion instructions, and an accessible in-app policy link. Confirm the legal publisher, copyright, distribution territories and rights to referenced services.
- [ ] Complete the [age rating questionnaire](https://developer.apple.com/help/app-store-connect/manage-app-information/set-an-app-age-rating/) against the actual AI responses and features. Review [export compliance](https://developer.apple.com/help/app-store-connect/manage-app-information/overview-of-export-compliance/) for the archived build, including device signing and transport encryption.

## Conditional glasses update

Only after [the full target review](META-REVIEW.md), replace the phone-only review introduction, add verified hardware prerequisites and steps, and update screenshots for each supported device family. Add Photos or Videos to the privacy assessment and evaluate DAT separately. Explain streaming, optional photo sharing, display support and the precise background behavior in the submitted archive. Do not advertise those capabilities on the phone-only listing.
