import assert from 'node:assert/strict'
import { createHash, generateKeyPairSync, randomUUID, sign } from 'node:crypto'
import { once } from 'node:events'
import { test } from 'node:test'
import { start } from './server.mjs'

async function gateway(t) {
  const service = await start()
  t.after(() => service.close())
  assert.match(service.address, /^127\.0\.0\.1:\d+$/)
  return service.address
}

function signedConnect(nonce) {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519')
  const key = Buffer.from(publicKey.export({ format: 'jwk' }).x, 'base64url')
  const id = createHash('sha256').update(key).digest('hex')
  const signedAt = Date.now()
  const payload = `v2|${id}|openclaw-ios|node|node||${signedAt}|fixture|${nonce}`
  return {
    type: 'req', id: randomUUID(), method: 'connect',
    params: {
      minProtocol: 4, maxProtocol: 4, role: 'node', scopes: [], commands: [],
      client: { id: 'openclaw-ios', mode: 'node', platform: 'ios', version: '1.0' },
      auth: { token: 'fixture' },
      device: {
        id, signedAt, nonce, publicKey: key.toString('base64'),
        signature: sign(null, Buffer.from(payload), privateKey).toString('base64')
      }
    }
  }
}

async function handshake(address, modify = () => {}) {
  const socket = new WebSocket(`ws://${address}/`)
  const receive = async () => {
    const [event] = await once(socket, 'message', { signal: AbortSignal.timeout(3000) })
    return JSON.parse(event.data)
  }
  const challenge = await receive()
  assert.equal(challenge.event, 'connect.challenge')
  const request = signedConnect(challenge.payload.nonce)
  modify(request.params)
  const response = receive()
  socket.send(JSON.stringify(request))
  const reply = await response
  assert.equal(reply.id, request.id)
  assert.equal(reply.type, 'res')
  return { socket, reply, nonce: challenge.payload.nonce }
}

function chat(address, options = {}) {
  return fetch(`http://${address}/v1/chat/completions`, {
    method: 'POST',
    headers: { Authorization: 'Bearer fixture', 'Content-Type': 'application/json' },
    body: JSON.stringify({ model: 'openclaw', max_tokens: 1024, messages: [
      { role: 'system', content: 'Synthetic smoke test' },
      { role: 'user', content: 'Which platform? Never echo this text.' }
    ] }),
    signal: AbortSignal.timeout(3000),
    ...options
  })
}

test('signed protocol 4 handshake, independent HTTP answer and fresh reconnect', async t => {
  const address = await gateway(t)
  const { socket, reply, nonce } = await handshake(address)
  assert.equal(reply.ok, true)
  assert.deepEqual(reply.payload, { type: 'hello-ok', protocol: 4 })
  const response = await chat(address)
  assert.equal(response.status, 200)
  assert.equal(response.headers.get('cache-control'), 'no-store')
  assert.deepEqual((await response.json()).choices[0].message, {
    role: 'assistant', content: 'Local simulation. The sample train leaves Platform 3 at 10:15.'
  })
  assert.equal(socket.readyState, WebSocket.OPEN)
  const closed = once(socket, 'close', { signal: AbortSignal.timeout(3000) })
  socket.close()
  await closed
  const second = await handshake(address)
  assert.equal(second.reply.ok, true)
  assert.notEqual(second.nonce, nonce)
})

test('declines wrong token, reused nonce, invalid signature and unsupported protocol', async t => {
  const address = await gateway(t)
  const { nonce } = await handshake(address)
  for (const change of [
    p => { p.auth.token = 'wrong' },
    p => { p.device.nonce = nonce },
    p => { p.device.signature = Buffer.alloc(64).toString('base64') },
    p => { p.minProtocol = 3 }
  ]) {
    const { reply } = await handshake(address, change)
    assert.equal(reply.ok, false)
    assert.equal(reply.error.code, 'UNAUTHORIZED')
  }
})

test('rejects missing bearer, other origins, malformed data, photos and oversized bodies', async t => {
  const address = await gateway(t)
  for (const [status, options] of [
    [401, { headers: {} }],
    [403, { headers: { Origin: 'https://example.org' } }],
    [400, { body: '{bad-input' }],
    [400, { body: JSON.stringify({ model: 'openclaw', messages: [
      { role: 'user', content: [{ type: 'image_url', image_url: { url: 'bad-input' } }] }
    ] }) }],
    [413, { body: 'bad-input'.repeat(10000) }]
  ]) {
    const response = await chat(address, options)
    assert.equal(response.status, status)
    assert.doesNotMatch(await response.text(), /bad-input/)
  }
})
