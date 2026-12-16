// Local simulator fixture only. Never proxy or deploy this service.
import { createHash, createPublicKey, randomUUID, verify } from 'node:crypto'
import { once } from 'node:events'
import { createServer } from 'node:http'

const fixture = 'fixture'
const answer = 'Local simulation. The sample train leaves Platform 3 at 10:15.'
const maxBody = 64 * 1024

function localRequest(req) {
  const authority = `127.0.0.1:${req.socket.localPort}`
  return req.headers.host === authority &&
    (!req.headers.origin || req.headers.origin === `http://${authority}`)
}

function chat(req, res) {
  const reply = (status, data) => {
    res.writeHead(status, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' })
    res.end(JSON.stringify(data))
  }
  const reject = status => reply(status, { error: { message: 'Unsupported local fixture request.' } })
  if (!localRequest(req)) return reject(403)
  if (req.method !== 'POST' || req.url !== '/v1/chat/completions') return reject(404)
  if (req.headers.authorization !== `Bearer ${fixture}`) return reject(401)
  if (req.headers['content-type']?.split(';')[0] !== 'application/json') return reject(415)

  const chunks = []
  let size = 0
  req.on('data', chunk => {
    size += chunk.length
    if (size <= maxBody) chunks.push(chunk)
    else if (!res.writableEnded) reject(413)
  })
  req.on('end', () => {
    if (size > maxBody) return
    let body
    try { body = JSON.parse(Buffer.concat(chunks)) } catch { return reject(400) }
    const messages = body?.messages
    if (body?.model !== 'openclaw' || body.stream || !Array.isArray(messages) ||
        messages.at(-1)?.role !== 'user' || messages.some(m => typeof m?.content !== 'string')) {
      return reject(400)
    }
    reply(200, { choices: [{ message: { role: 'assistant', content: answer } }] })
  })
}

// Match the v2 signature string in OpenClawService.finishHandshake. No pairing
// database, model, tool dispatch or credential issuance is involved.
function accepts(frame, nonce) {
  const p = frame?.params
  const d = p?.device
  if (frame?.type !== 'req' || frame.method !== 'connect' ||
      p?.minProtocol !== 4 || p.maxProtocol !== 4 || p.role !== 'node' ||
      p.client?.id !== 'openclaw-ios' || p.client.mode !== 'node' ||
      p.auth?.token !== fixture || p.auth.deviceToken !== undefined ||
      d?.nonce !== nonce || !Number.isSafeInteger(d.signedAt)) return false

  const key = Buffer.from(d.publicKey, 'base64')
  const id = createHash('sha256').update(key).digest('hex')
  if (d.id !== id) return false
  const signed = ['v2', id, p.client.id, p.client.mode, p.role, '', d.signedAt, fixture, nonce].join('|')
  const publicKey = createPublicKey({
    key: { kty: 'OKP', crv: 'Ed25519', x: key.toString('base64url') }, format: 'jwk'
  })
  return verify(null, Buffer.from(signed), publicKey, Buffer.from(d.signature, 'base64'))
}

// Only the small, masked, single-frame connect message and control frames
// are needed. TCP segments can split a frame anywhere or contain several.
function readFrame(bytes) {
  if (bytes.length < 2) return
  const opcode = bytes[0] & 15
  const size = bytes[1] & 127
  if ((bytes[0] & 240) !== 128 || !(bytes[1] & 128) || size === 127 ||
      (opcode >= 8 && size > 125)) throw Error('Unsupported frame')
  if (size === 126 && bytes.length < 4) return
  const length = size === 126 ? bytes.readUInt16BE(2) : size
  if (length > 8192) throw Error('Oversized frame')
  const start = size === 126 ? 8 : 6
  if (bytes.length < start + length) return
  const data = bytes.subarray(start, start + length)
  for (let i = 0; i < length; i++) data[i] ^= bytes[start - 4 + i % 4]
  return { opcode, data, rest: bytes.subarray(start + length) }
}

function outbound(opcode, body) {
  const length = body.length
  const header = length < 126 ? [128 | opcode, length] : [128 | opcode, 126, length >> 8, length & 255]
  return Buffer.concat([Buffer.from(header), body])
}

function upgrade(req, socket, head) {
  const key = req.headers['sec-websocket-key']
  if (!localRequest(req) || req.method !== 'GET' || req.url !== '/' ||
      req.headers.upgrade?.toLowerCase() !== 'websocket' ||
      req.headers['sec-websocket-version'] !== '13' || !/^[a-zA-Z0-9+/]{22}==$/.test(key)) {
    return socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n')
  }
  const accept = createHash('sha1').update(key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64')
  socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n' +
    `Sec-WebSocket-Accept: ${accept}\r\n\r\n`)
  const text = value => outbound(1, Buffer.from(JSON.stringify(value)))
  const nonce = randomUUID()
  socket.write(text({ type: 'event', event: 'connect.challenge', payload: { nonce } }))
  socket.setTimeout(15000, () => socket.destroy())
  let pending = Buffer.alloc(0)
  let connected = false
  function receive(chunk) {
    if (socket.writableEnded) return
    pending = Buffer.concat([pending, chunk])
    try {
      let frame
      while ((frame = readFrame(pending))) {
        pending = frame.rest
        if (frame.opcode === 8) return socket.end(outbound(8, Buffer.alloc(0)))
        if (frame.opcode === 9) { socket.write(outbound(10, frame.data)); continue }
        if (frame.opcode === 10) continue
        if (connected || frame.opcode !== 1) return socket.destroy()
        const request = JSON.parse(frame.data)
        const id = request?.id
        if (typeof id !== 'string' || id.length > 64) return socket.destroy()
        if (!accepts(request, nonce)) {
          return socket.end(text({ type: 'res', id, ok: false,
            error: { code: 'UNAUTHORIZED', message: 'Check local fixture settings.' } }))
        }
        connected = true
        socket.setTimeout(0)
        socket.write(text({ type: 'res', id, ok: true, payload: { type: 'hello-ok', protocol: 4 } }))
      }
    } catch { socket.destroy() } // No frame contents or parser exceptions in logs.
  }
  socket.on('data', receive)
  if (head.length) receive(head)
}

export async function start() {
  const server = createServer({ requestTimeout: 15000, headersTimeout: 10000 }, chat)
  const sockets = new Set()
  server.on('connection', socket => {
    sockets.add(socket)
    socket.on('error', () => socket.destroy())
    socket.on('close', () => sockets.delete(socket))
  })
  server.on('upgrade', upgrade)
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  return {
    address: `127.0.0.1:${server.address().port}`,
    close() {
      for (const socket of sockets) socket.destroy()
      return new Promise(resolve => server.close(resolve))
    }
  }
}

if (import.meta.main) {
  const { address } = await start()
  console.log(`Simulator fixture only. Gateway address ${address}. Press Ctrl-C to stop.`)
}
