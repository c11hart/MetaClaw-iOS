# Contributing to MetaClaw

Start with the [simulator demo](README.md#try-the-simulator-demo). Use fictional data and a test gateway you control. You can work on chat, onboarding and settings without glasses. Camera capture, pairing and display changes need a real device for end-to-end verification.

## Where to start

| Path | Purpose |
| --- | --- |
| `MetaClaw/Models/` | Preferences, consent, messages and connection state |
| `MetaClaw/Services/` | Gateway pairing and chat, speech, device actions and glasses |
| `MetaClaw/Views/` | Onboarding, chat, glasses and settings |
| `MetaClawTests/` | Unit tests and protocol fixtures |
| `MetaClawUITests/` | Full app onboarding, conversation and settings tests |
| `scripts/review-gateway/` | Local scripted WebSocket and HTTP server |

## Run checks

Run the local gateway tests using Node.js on your Mac. Development was tested with Node.js 26.7.0. The server binds to loopback only.

```sh
node --test scripts/review-gateway/server.test.mjs
```

If you change the release checker, run `python3 scripts/test-check-release.py`. These tests use a disposable Git repository.

Create a dedicated iPhone simulator in Xcode. Use `xcrun simctl list devices available` to find its identifier. Set `UDID` in your shell to that identifier. Use English and portrait orientation. Run the suites separately so that two UI runners never compete for the same device.

```sh
for suite in MetaClawTests MetaClawUITests; do
  xcodebuild test -project MetaClaw.xcodeproj -scheme MetaClaw \
    -destination "id=$UDID" -onlyUsePackageVersionsFromResolvedFile \
    -parallel-testing-enabled NO -only-testing:"$suite" \
    CODE_SIGNING_ALLOWED=NO || exit 1
done
```

If a shared change affects the optional phone-only build, run its scripted consent and chat test on the same simulator after the other suites finish.

```sh
UDID="$UDID" RESULTS="$(mktemp -d)" scripts/test-phone
```

## Open a pull request

- Explain the user-visible change and how to reproduce it. Mention the scheme, simulator or device, relevant tests and anything you could not verify. Keep hardware and simulator results separate.
- Preserve explicit sharing choices. Keep automatic device actions and automatic photos off by default. Document any change to what leaves the phone in [PRIVACY.md](PRIVACY.md).
- Keep signing information in the ignored `Config/Local.xcconfig`. Do not include SDK binaries, keys, test result bundles, private transcripts, identifying photos or personal server addresses.
- Stage only the intended files. Review `git diff --cached`, run `git diff --cached --check` and `python3 scripts/check-release.py`. This checks the staged snapshot. See [release checks](RELEASING.md) for a full history review.
- Report privacy or security concerns using [the private reporting instructions](SECURITY.md).
