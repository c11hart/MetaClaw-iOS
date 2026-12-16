# Registering ClawLens with Meta AI on iOS

This guide covers the glasses-enabled ClawLens target. ClawLens starts registration from its Glasses tab. The Meta AI app returns a link to complete registration, permission requests or disconnection. SwiftUI delivers that link to the app, which checks its destination and forwards the original URL to the Meta SDK. The SDK validates the action.

## Developer Mode

The public project defaults to Developer Mode for **both Debug and Release**. To sign a device build, copy [Local.example.xcconfig](../Config/Local.example.xcconfig) to the ignored `Config/Local.xcconfig`. Set `CLAWLENS_BUNDLE_ID` to your own reverse-DNS identifier and `DEVELOPMENT_TEAM` to your Apple developer team. Use a bundle identifier that is also a valid URL scheme, starting with a letter.

Keep `META_REGISTRATION_MODE = developer`, `META_APP_ID = 0` and leave `META_CLIENT_TOKEN` and `META_UNIVERSAL_LINK_HOST` empty. The app uses its own bundle identifier as the callback scheme. This mode requires no Associated Domains entitlement. Follow [Meta’s setup instructions](https://wearables.developer.meta.com/docs/develop/) to enable Developer Mode and pair your glasses.

## Production Universal Links

1. Register the iOS bundle ID and Apple team in your [Meta Wearables Developer Center project](https://wearables.developer.meta.com/docs/develop/dat/manage-projects/#ios-universal-link). Enter a Universal Link on a domain you control. This project uses exactly `https://links.example.org/wearables` with your own host substituted for `links.example.org`. Omit a trailing slash, query and fragment.
2. In the ignored local configuration, set `META_REGISTRATION_MODE = production` and set `META_UNIVERSAL_LINK_HOST` to the bare lowercase DNS hostname. Set `META_APP_ID` and `META_CLIENT_TOKEN` to the app ID and client token issued for this project. Keep the same signing team and bundle ID as your Meta registration. These values are compiled into the app. Never put an app secret, signing key or server credential in the build.
3. Enable Associated Domains for your App ID in Apple Developer and refresh the signing profile. The production configuration selects [Production.entitlements](../Config/Production.entitlements), which adds `applinks:links.example.org` with your configured host and retains the Wi-Fi capabilities. The derived `MWDAT.AppLinkURLScheme` uses the HTTPS URL. Production rejects custom-scheme callbacks even though iOS still knows the app's bundle scheme.
4. Serve the following association file at `https://links.example.org/.well-known/apple-app-site-association` on your actual host. Use the signed app's exact `application-identifier` in place of the sample, including the App ID prefix. Serve JSON over HTTPS with a valid certificate, no redirect and no filename extension. Merge this entry with any existing apps using the same domain.

```json
{
  "applinks": {
    "details": [
      {
        "appIDs": ["APP_ID_PREFIX.org.example.ClawLens"],
        "components": [{ "/": "/wearables" }]
      }
    ]
  }
}
```

## Verify before distribution

- Check the **archived app** for the intended bundle ID, team, HTTPS callback and signed Associated Domains entitlement. The callback must match the Meta project, including case and path. Release configuration alone does not select production registration.
- Check that the association file is publicly accessible. Install the signed build on an iPhone and test app-initiated registration with Developer Mode off. Verify the return from Meta AI while the app is running and after a cold launch. Exercise camera permission approval, denial and disconnection. Avoid recording full callback URLs or query values in logs.
- Complete [Meta’s ownership verification and submission process](https://wearables.developer.meta.com/docs/develop/dat/submit-and-publish/) and the applicable Apple review. Configuring a link does not establish distribution eligibility or approval.

See [Meta’s iOS integration guide](https://wearables.developer.meta.com/docs/develop/dat/build-integration-ios/) and [Apple’s Associated Domains guide](https://developer.apple.com/documentation/xcode/supporting-associated-domains).
