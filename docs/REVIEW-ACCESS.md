# Review access

ClawLens normally connects to a gateway supplied by the user. For a submission, prepare a separate, working OpenClaw service for the reviewer. The local simulator fixture below is only a development check. Its answers are scripted and it cannot be reached from the reviewer's device.

## Check the client locally

From the repository root on the simulator's Mac, run these commands with Node.js (tested with v26.7.0). No package installation, gateway account, or model key is needed.

```sh
node --test scripts/review-gateway/server.test.mjs
node scripts/review-gateway/server.mjs
```

1. On a fresh simulator installation, enter the printed `127.0.0.1:<port>` in the gateway address field. The port changes with each launch. Use `fixture` as the token and leave the model blank. Use only synthetic data and keep optional integrations off.
2. Choose **Review sharing & connect**, then **Allow sharing & connect**. **Connected** verifies that the client completed the protocol 4 WebSocket challenge. The fixture checks the signed challenge and issues no pairing token.
3. Send “Which platform?” as a typed message. Expect **Local simulation. The sample train leaves Platform 3 at 10:15.** This checks the separate HTTP request and response. Every supported text question produces the same answer.
4. Quit the simulator app and stop the server with Control-C. Discard the test simulator or remove its saved connection and history.

The server binds only to IPv4 loopback. It keeps no chat history, makes no outbound calls and logs only its startup line. It accepts text requests up to 64 KiB. The fixed token is public test data. Never expose this service through a tunnel or reverse proxy. A passing run provides no evidence of live model quality, real device approval, TLS, hardware compatibility or App Review readiness.

## Prepare a real service for review

1. **Isolate the service.** Create a disposable gateway installation with its own host or isolated environment, state directory, device registry and model account. Keep it separate from production networks, private files, personal assistants, chat history, paired devices and shared integrations. Use a limited provider budget with enough headroom for review. Disable host tools, external messaging and scheduled jobs. Seed only fictional examples if needed.
2. **Provide access to the required endpoints.** Follow the [gateway setup](../README.md#connect-a-gateway) for protocol 4 and Chat Completions. Use a direct HTTPS base URL with a trusted certificate. Route WebSocket upgrades at the base path and POST requests at `/v1/chat/completions` under that path. Keep management interfaces private. Verify that no redirects, interactive browser challenges, private network requirements or source IP restrictions block the reviewer.
3. **Use dedicated credentials.** Generate a new token for this installation and treat it as administrative access. Keep the model provider key on the server. Prevent request bodies, authentication headers and device credentials from reaching access logs or analytics. Document who receives prompts and how long review data is retained.
4. **Rehearse first use.** From a clean device outside the hosting network, install the exact submission build. Enter the address first, then the dedicated token and any required model name. Check the connection. If pairing is requested, have the operator [inspect and approve the matching device](https://docs.openclaw.ai/cli/devices) and test reconnecting. Never approve unknown requests in bulk. Arrange a reliable, documented path for a fresh reviewer device, including support coverage if pairing needs an operator. A previously approved developer device cannot establish this.
5. **Verify the complete interaction.** Send two different questions that require different answers. Test a follow-up, relaunch, reconnection and the voice flow offered in the submission. Check permission denial and opt-in behavior with synthetic device data. Verify any additional features advertised for that build. Resolve failures before providing access.
6. **Keep access usable.** Monitor availability and quota without recording message contents. Keep the service and credentials available throughout review and any follow-up. After review, revoke credentials and pairings, remove temporary state and destroy the isolated environment.

## What to provide privately

In the submission's review information, explain that the review gateway is dedicated to evaluation and ordinary users supply their own. Include the verified base URL, working review token, model selection, exact first-run steps, pairing instructions and a reachable support contact. Include any hardware or account prerequisites that apply to the submitted build and identify any limitations honestly. Never put live credentials in Git, screenshots, the app binary or public notes.

Do not submit an address placeholder, the loopback fixture or its token. If the team cannot provide reliable access to the functionality under review, resolve that before submitting.
