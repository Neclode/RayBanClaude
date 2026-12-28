#!/usr/bin/env bun
/**
 * Plays the PC for the app tests in the iPhone simulator (ios/RayBanClaudeTests):
 * the real channel server with a stand-in Claude, behind a proxy that can cut the connection.
 *
 *   bun test/sim-rig.ts
 *
 * App connection: port 18901. Control (plain HTTP, port 18902):
 *   GET  /token            pairing token
 *   GET  /heard            questions that reached "Claude"
 *   GET  /app-log          log lines the app handed over
 *   POST /drop?ms=1500     cut the connection and refuse new ones for this long
 *   POST /say              {text}: Claude speaks without being asked
 *   POST /ask              {id, text}: Claude Code asks for permission; GET /verdicts shows the answers
 *   POST /settings         {…}: the "app" part of glasses.config.json
 *
 * Claude answers "Answer to: <question>"; a question with the word "slowly" takes a second.
 */

import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'fs'
import { tmpdir } from 'os'
import { join } from 'path'
import type { Socket, Subprocess } from 'bun'

const SERVER_PORT = 18797
const APP_PORT = 18901
const CONTROL_PORT = 18902
const LOCALHOST = '127.0.0.1'
const SLOW_MS = 1000

interface Rpc {
  readonly method?: string
  readonly params?: { readonly content?: string; readonly meta?: Readonly<Record<string, string>>; readonly request_id?: string; readonly behavior?: string }
}

const home = mkdtempSync(join(tmpdir(), 'raybanclaude-rig-'))
const configFile = join(home, 'glasses.config.json')
const stateDir = join(home, '.claude', 'channels', 'raybanclaude')
const server: Subprocess<'pipe', 'pipe', 'inherit'> = Bun.spawn([process.execPath, join(import.meta.dir, '..', 'server.ts')], {
  stdin: 'pipe', stdout: 'pipe', stderr: 'inherit',
  env: {
    ...process.env, HOME: home, USERPROFILE: home, RAYBANCLAUDE_PORT: String(SERVER_PORT), RAYBANCLAUDE_NO_BROWSER: '1',
    RAYBANCLAUDE_CONFIG: configFile, RAYBANCLAUDE_LOOPBACK_ONLY: '1',
  },
})

const state = { rpcId: 0, buffer: '', refuseUntil: 0 }
const heard: string[] = []
const verdicts: Record<string, string> = {}

function send(message: Record<string, unknown>): void {
  server.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', ...message })}\n`)
  server.stdin.flush()
}
function request(method: string, params: Record<string, unknown>): void {
  state.rpcId++
  send({ id: state.rpcId, method, params })
}
function reply(text: string, replyTo?: string): void {
  request('tools/call', { name: 'reply', arguments: { text, reply_to: replyTo } })
}

function handle(message: Rpc): void {
  if (message.method === 'notifications/claude/channel/permission') {
    verdicts[message.params?.request_id ?? ''] = message.params?.behavior ?? ''
  }
  if (message.method !== 'notifications/claude/channel') return
  const question = message.params?.content ?? ''
  heard.push(question)
  setTimeout(() => reply(`Answer to: ${question}`, message.params?.meta?.message_id), question.includes('slowly') ? SLOW_MS : 0)
}

void server.stdout.pipeTo(new WritableStream({
  write(chunk) {
    state.buffer += new TextDecoder().decode(chunk)
    const lines = state.buffer.split('\n')
    state.buffer = lines.pop() ?? ''
    lines.filter(Boolean).forEach(line => handle(JSON.parse(line) as Rpc)) // one JSON-RPC object per line
  },
}))
request('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'sim-rig', version: '1' } })
send({ method: 'notifications/initialized' })

// ── Proxy between app and server ─────────────────────────────────────────────
interface Link { other?: Socket<Link>; waiting: Buffer[] }
const open = new Set<Socket<Link>>()

const pipe = {
  data(socket: Socket<Link>, data: Buffer): void {
    if (socket.data.other) socket.data.other.write(data)
    else socket.data.waiting.push(Buffer.from(data))
  },
  close(socket: Socket<Link>): void {
    open.delete(socket)
    socket.data.other?.end()
  },
  error(): void { /* a cut connection is the point of this proxy */ },
}

Bun.listen<Link>({
  hostname: LOCALHOST,
  port: APP_PORT,
  socket: {
    ...pipe,
    async open(app) {
      app.data = { waiting: [] }
      if (Date.now() < state.refuseUntil) {
        app.terminate()
        return
      }
      open.add(app)
      const upstream = await Bun.connect<Link>({ hostname: LOCALHOST, port: SERVER_PORT, data: { other: app, waiting: [] }, socket: pipe })
      app.data.other = upstream
      app.data.waiting.forEach(data => upstream.write(data))
    },
  },
})

// ── Control ──────────────────────────────────────────────────────────────────
type Body = Readonly<Record<string, unknown>>
const readText = (file: string): string => (existsSync(file) ? readFileSync(file, 'utf8') : '')

const CONTROL: Readonly<Record<string, (url: URL, body: Body) => unknown>> = {
  'GET /token': () => readText(join(stateDir, '.channel-token')).trim(),
  'GET /heard': () => heard,
  'GET /verdicts': () => verdicts,
  'GET /app-log': () => readText(join(stateDir, 'app-log.txt')),
  'POST /drop': url => {
    state.refuseUntil = Date.now() + Number(url.searchParams.get('ms'))
    open.forEach(socket => socket.terminate())
    return 'ok'
  },
  'POST /say': (_url, body) => {
    reply(String(body.text))
    return 'ok'
  },
  'POST /ask': (_url, body) => {
    send({ method: 'notifications/claude/channel/permission_request', params: { request_id: body.id, tool_name: 'Bash', description: body.text, input_preview: '' } })
    return 'ok'
  },
  'POST /settings': (_url, body) => {
    writeFileSync(configFile, JSON.stringify({ app: body }))
    return 'ok'
  },
}

Bun.serve({
  hostname: LOCALHOST,
  port: CONTROL_PORT,
  async fetch(req) {
    const url = new URL(req.url)
    const action = CONTROL[`${req.method} ${url.pathname}`]
    if (!action) return new Response('unknown', { status: 404 }) // eslint-disable-line ts-patterns/no-magic-numbers
    const body = req.method === 'POST' ? await req.json().catch(() => ({})) as Body : {}
    return Response.json(action(url, body))
  },
})

process.on('exit', () => {
  server.kill()
  rmSync(home, { recursive: true, force: true })
})
process.on('SIGINT', () => process.exit(0))
process.on('SIGTERM', () => process.exit(0))
console.log('rig ready')
