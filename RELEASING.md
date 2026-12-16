# Releasing ClawLens

**The current release is source only.** The full **ClawLens** scheme is the primary build. Keep both app distribution paths paused until the [Meta SDK questions](docs/META-REVIEW.md) are resolved and distribution is approved. The phone-only scheme remains available to developers.

## GitHub source

- [ ] Confirm permission to publish the original work under [MIT](LICENSE), check attribution and review the [DAT terms](https://wearables.developer.meta.com/terms/). Distribute only the source and package pin. Xcode downloads dependencies separately.
- [ ] Inspect `git status --short`, `git diff --cached`, `git log --all --format=fuller`, branches and tags. Check the public owner name, issues, actions, artifacts, release assets and repository settings before changing visibility. Public commits and hosting account activity can identify contributors.
- [ ] Run `git diff --cached --check` and `python3 scripts/check-release.py --history` in a full clone with all intended refs. This checks the index and each distinct file version across locally reachable commits. Inspect history, messages, author identities and the actual screenshots separately.
- [ ] Use a clean checkout without local settings. Follow the [simulator demo](README.md#try-the-simulator-demo), then run the [tests](CONTRIBUTING.md#run-checks). Verify that onboarding has no preset gateway or account, and that sharing, automatic actions and automatic photos start off.
- [ ] Read the [draft release notes](CHANGELOG.md), record the exact environments and remaining limitations, and inspect a source-only archive. Verify that private vulnerability reporting or another private contact route is available at launch. Publish only after explicit approval of the owner, visibility and reviewed revision. Keep any release tag and notes aligned with that revision.

```sh
mkdir -p .release/github
git archive --format=zip --prefix=ClawLens-iOS-0.1.0/ -o .release/github/ClawLens-iOS-0.1.0-source.zip HEAD
unzip -tq .release/github/ClawLens-iOS-0.1.0-source.zip
```

## Optional device archive checks

Run on a Mac with the selected Xcode toolchain. The following checks inspect unsigned device archives, including the embedded frameworks, permissions, legal resources and app privacy manifest. Use an empty output directory.

```sh
out="$(mktemp -d)"
for scheme in ClawLensPhone ClawLens; do
  xcodebuild archive -project ClawLens.xcodeproj -scheme "$scheme" \
    -configuration Release -destination 'generic/platform=iOS' \
    -onlyUsePackageVersionsFromResolvedFile -archivePath "$out/$scheme.xcarchive" \
    CODE_SIGNING_ALLOWED=NO || exit 1
done
python3 scripts/audit-archive.py "$out/ClawLensPhone.xcarchive" --edition phone
python3 scripts/audit-archive.py "$out/ClawLens.xcarchive" --edition glasses
```

## Deferred distribution work

Keep the following steps for a future signed distribution. They are outside the GitHub source release.

### Prepare public URLs

The app contains offline [policy and help text](ClawLens/Information/). Review it against the actual publisher, services, retention and support process. Run the preview commands below. Open the resulting `index.html` files locally. Preview pages are visibly marked and lack a contact address.

```sh
python3 scripts/build-site.py --preview
python3 scripts/build-site.py --glasses --preview --out .release/glasses-site
```

For deployment, set `CLAWLENS_SUPPORT_EMAIL` in your environment to a monitored public mailbox. Run `python3 scripts/build-site.py --out .release/public` for the phone site. Add `--glasses` for the glasses policy. Use a different output directory and host for each edition if publishing both. Serve only the generated public directory over HTTPS. Set `CLAWLENS_SITE_HOST` in the ignored `Config/Local.xcconfig` to the matching bare hostname. Verify the homepage, `/support/`, `/privacy/`, `/terms/`, contact link and in-app links from an external network. Never upload the entire `.release` directory.

### iPhone App Store candidate

- [ ] Use the **ClawLensPhone** scheme. Confirm the publisher, name availability, territories and app identifier. Set the registered `CLAWLENS_PHONE_BUNDLE_ID`, signing team, site host and release version. Create an App Store Connect record for that exact identifier. Keep review credentials out of the app.
- [ ] Follow [review access](docs/REVIEW-ACCESS.md) to prepare a reachable, isolated OpenClaw gateway and model. Confirm pairing from a fresh device, meaningful multi-turn answers, reconnection, refusal and revocation of sharing, credential rotation and changes to the gateway and model. Confirm prior messages stay out of new requests.
- [ ] On a real iPhone, exercise speech and microphone denial, hands-free start and stop, interruptions, backgrounding, lock and unlock, speaker and Bluetooth routing and optional voice synthesis. Use disposable test credentials. Test prompts and permission denial for device actions using fictional data. Verify chat clearing and credential removal.
- [ ] Finish the [listing, privacy worksheet, screenshots and reviewer notes](docs/APP-STORE.md). Reconcile the archive privacy report with the services in use. Confirm age rating, export compliance, content rights, contact details and service terms. Replace every private placeholder in App Store Connect.
- [ ] In Xcode, archive the signed release for a device. Run `python3 scripts/audit-archive.py "$SIGNED_ARCHIVE" --edition phone --store` on that archive. Check signing, profiles and distribution settings in Organizer. Validate the build and test the exact version through TestFlight before a public release. Upload and submit only with release approval.

### Glasses distribution

- [ ] Resolve the [iOS SDK questions](docs/META-REVIEW.md), verify the [production registration](docs/REGISTRATION.md) and check the Meta project, app capabilities and release channel. The local store check conservatively blocks unresolved ExternalAccessory linkage. It cannot grant or predict Apple approval.
- [ ] On supported hardware, test registration with Developer Mode off, disconnection, recovery, camera permission denial, streaming, manual and automatic photos, revocation and display output. Record what actually reaches each provider. Review applicable permissions, terms and privacy disclosures.
- [ ] For a signed candidate run `python3 scripts/audit-archive.py "$SIGNED_ARCHIVE" --edition glasses --store`. Confirm the signed identifiers, associated domain, callback and policy host. Revisit device families, listing and review access before considering any change to the App Store release.
