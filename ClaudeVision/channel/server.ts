#!/usr/bin/env bun
/**
 * VisionClaude Channel for Claude Code.
 *
 * Bridges an iOS app (camera + voice + Meta Ray-Ban glasses) into a running
 * Claude Code session via the MCP channel contract. Messages from the phone
 * arrive over WebSocket/HTTP and are pushed as channel notifications. Claude
 * replies via the reply tool, which forwards back to the iOS app.
 *
 * Supports:
 *  - Text messages (voice transcriptions)
 *  - Image uploads (camera frames, glasses frames)
 *  - Voice + image combo (describe what I see)
 *  - File attachments
 *  - ElevenLabs TTS for voice responses
 */

import { Server } from '@modelcontextprotocol/sdk/server/index.js'
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js'
import {
  ListToolsRequestSchema,
  CallToolRequestSchema,
} from '@modelcontextprotocol/sdk/types.js'
import { readFileSync, writeFileSync, mkdirSync, statSync, copyFileSync, existsSync } from 'fs'
import { homedir, networkInterfaces } from 'os'
import { join, extname, basename } from 'path'
import type { ServerWebSocket } from 'bun'

// ── Config ──────────────────────────────────────────────────────────────────
const PORT = Number(process.env.VISIONCLAUDE_PORT ?? 18790)
// Address to listen on. Default: all interfaces (LAN). On an always-on server,
// set it to the machine's Tailscale IP so only your tailnet can reach it.
const BIND_HOST = process.env.VISIONCLAUDE_HOST || '0.0.0.0'
const STATE_DIR = join(homedir(), '.claude', 'channels', 'visionclaude')
const INBOX_DIR = join(STATE_DIR, 'inbox')    // images from phone
const OUTBOX_DIR = join(STATE_DIR, 'outbox')  // files from Claude
const ENV_FILE = join(STATE_DIR, '.env')
// Optional: folder where save_reference keeps labeled photos ("this is the floor lamp").
// The tool only exists when this is set.
const REFERENCE_DIR = process.env.VISIONCLAUDE_REFERENCE_DIR || ''
let lastImagePath = ''
let lastImageAt = 0

// Optional: "save this" / "content idea" captures into a notes folder (e.g. an Obsidian vault).
// save_capture exists when either target is set. Photos go to CAPTURE_PHOTO_DIR.
const CAPTURE_INBOX_DIR = process.env.VISIONCLAUDE_CAPTURE_INBOX_DIR || ''   // one note per capture
const CAPTURE_IDEAS_FILE = process.env.VISIONCLAUDE_CAPTURE_IDEAS_FILE || '' // content ideas, one bullet each
const CAPTURE_PHOTO_DIR = process.env.VISIONCLAUDE_CAPTURE_PHOTO_DIR || CAPTURE_INBOX_DIR
const LOCAL_TZ = process.env.VISIONCLAUDE_TZ || Intl.DateTimeFormat().resolvedOptions().timeZone

// Optional: record each exchange (what was heard, what was said) in a SQLite activity log
// shared with other assistants. Table `interactions` is created if missing.
const ACTIVITY_DB = process.env.VISIONCLAUDE_ACTIVITY_DB || ''
const ACTIVITY_WHERE = process.env.VISIONCLAUDE_ACTIVITY_WHERE || 'Glasses'

// Load .env for ElevenLabs key
try {
  for (const line of readFileSync(ENV_FILE, 'utf8').split('\n')) {
    const m = line.match(/^(\w+)=(.*)$/)
    if (m && process.env[m[1]] === undefined) process.env[m[1]] = m[2]
  }
} catch {}

let ELEVENLABS_KEY = process.env.ELEVENLABS_API_KEY ?? ''
const ELEVENLABS_VOICE = process.env.ELEVENLABS_VOICE_ID ?? 'XB0fDUnXU5powFXDhCwa' // Charlotte
const ELEVENLABS_MODEL = 'eleven_flash_v2_5'

// ── Local time helpers ───────────────────────────────────────────────────
function localParts(d = new Date()) {
  const f = new Intl.DateTimeFormat('en-CA', {
    timeZone: LOCAL_TZ, year: 'numeric', month: '2-digit', day: '2-digit',
    hour: '2-digit', minute: '2-digit', hour12: false,
  })
  const p = Object.fromEntries(f.formatToParts(d).map(x => [x.type, x.value]))
  return { date: `${p.year}-${p.month}-${p.day}`, time: `${p.hour === '24' ? '00' : p.hour}${p.minute}` }
}

// ── Shared activity log ──────────────────────────────────────────────────
import { Database } from 'bun:sqlite'
let activityDb: Database | null = null
function activity(): Database | null {
  if (!ACTIVITY_DB) return null
  if (activityDb) return activityDb
  try {
    activityDb = new Database(ACTIVITY_DB)
    activityDb.exec('PRAGMA busy_timeout = 3000')
    activityDb.exec(`CREATE TABLE IF NOT EXISTS interactions (
      id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, source TEXT NOT NULL, kind TEXT NOT NULL,
      where_ TEXT NOT NULL, heard TEXT, said TEXT, actions TEXT NOT NULL DEFAULT '[]',
      meta TEXT NOT NULL DEFAULT '{}', run_id TEXT UNIQUE)`)
  } catch (e) { log(`activity log unavailable: ${e}`); activityDb = null }
  return activityDb
}
// The last message heard from the glasses, waiting for Claude's reply.
let pendingHeard: { id: string; ts: number; text: string; image: boolean } | null = null
let lastLogged: { row: number; at: number } | null = null
function recordExchange(heard: string, said: string, ts: number, runId: string, meta: Record<string, unknown>) {
  const db = activity(); if (!db) return
  try {
    const res = db.query('INSERT INTO interactions (ts,source,kind,where_,heard,said,actions,meta,run_id) VALUES (?,?,?,?,?,?,?,?,?)')
      .run(ts, 'you', 'voice', ACTIVITY_WHERE, heard, said, '[]', JSON.stringify(meta), runId)
    lastLogged = { row: Number(res.lastInsertRowid), at: Date.now() }
  } catch (e) { log(`activity log write failed: ${e}`) }
}
function recordReply(text: string) {
  const db = activity(); if (!db) return
  if (pendingHeard) {
    const p = pendingHeard; pendingHeard = null
    recordExchange(p.text, text, p.ts / 1000, `glasses-${p.id}`, { via: 'claude', image: p.image })
  } else if (lastLogged && Date.now() - lastLogged.at < 120_000) {
    // A second reply to the same request: add it to that row.
    try { db.query("UPDATE interactions SET said = COALESCE(said,'') || ' ' || ? WHERE id = ?").run(text, lastLogged.row) } catch {}
  }
}

// ── Auth ──────────────────────────────────────────────────────────────────
// Generate a random token on first run, save it, reuse on restarts
function loadOrCreateToken(): string {
  const tokenFile = join(STATE_DIR, '.channel-token')
  try {
    const existing = readFileSync(tokenFile, 'utf8').trim()
    if (existing.length >= 16) return existing
  } catch {}
  // Generate a 32-char hex token
  const token = Array.from(crypto.getRandomValues(new Uint8Array(16)))
    .map(b => b.toString(16).padStart(2, '0'))
    .join('')
  mkdirSync(STATE_DIR, { recursive: true })
  writeFileSync(tokenFile, token, { mode: 0o600 })
  return token
}
const CHANNEL_TOKEN = process.env.VISIONCLAUDE_TOKEN ?? loadOrCreateToken()

function checkAuth(req: Request): boolean {
  // Check Authorization header: "Bearer <token>"
  const authHeader = req.headers.get('authorization')
  if (authHeader === `Bearer ${CHANNEL_TOKEN}`) return true
  // Check query param: ?token=<token>
  const url = new URL(req.url)
  if (url.searchParams.get('token') === CHANNEL_TOKEN) return true
  return false
}

function unauthorized(): Response {
  return Response.json(
    { error: 'unauthorized', hint: 'Set the channel token in iOS app Settings → Channel Token' },
    { status: 401 }
  )
}

// ── Types ───────────────────────────────────────────────────────────────────
type WireOut =
  | { type: 'reply'; id: string; text: string; audio_url?: string }
  | { type: 'status'; status: string }
  | { type: 'thinking'; text: string }

const clients = new Set<ServerWebSocket<unknown>>()
let seq = 0

// Activity log (last 50 messages)
type ActivityEntry = { ts: string; direction: 'in' | 'out'; source: string; text: string; hasImage?: boolean }
const activityLog: ActivityEntry[] = []
function logActivity(entry: ActivityEntry) {
  activityLog.unshift(entry)
  if (activityLog.length > 50) activityLog.length = 50
}

function nextId() { return `vc${Date.now()}-${++seq}` }

function broadcast(m: WireOut) {
  const data = JSON.stringify(m)
  for (const ws of clients) if (ws.readyState === 1) ws.send(data)
}

function log(msg: string) {
  process.stderr.write(`[visionclaude] ${msg}\n`)
}

// ── ElevenLabs TTS ──────────────────────────────────────────────────────────
async function generateTTS(text: string): Promise<string | undefined> {
  if (!ELEVENLABS_KEY) return undefined
  try {
    const resp = await fetch(
      `https://api.elevenlabs.io/v1/text-to-speech/${ELEVENLABS_VOICE}`,
      {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'xi-api-key': ELEVENLABS_KEY,
        },
        body: JSON.stringify({
          text: text.slice(0, 2000),
          model_id: ELEVENLABS_MODEL,
          voice_settings: { stability: 0.5, similarity_boost: 0.75 },
        }),
      }
    )
    if (!resp.ok) {
      log(`TTS error: ${resp.status}`)
      return undefined
    }
    mkdirSync(OUTBOX_DIR, { recursive: true })
    const buf = Buffer.from(await resp.arrayBuffer())
    const name = `tts-${Date.now()}.mp3`
    writeFileSync(join(OUTBOX_DIR, name), buf)
    return `/files/${name}`
  } catch (e) {
    log(`TTS error: ${e}`)
    return undefined
  }
}

// ── MCP Channel Server ──────────────────────────────────────────────────────
const mcp = new Server(
  { name: 'visionclaude', version: '1.0.0' },
  {
    capabilities: {
      tools: {},
      experimental: { 'claude/channel': {} },
    },
    instructions: [
      'VisionClaude bridges an iOS app with camera, voice, and Meta Ray-Ban glasses.',
      '',
      'Messages arrive as <channel source="visionclaude" ...>.',
      'If the tag has a file_path attribute, Read that file — it is an image from the phone camera or glasses.',
      'If the tag has a video_path attribute (kind="clip"), it is a short silent video from the glasses camera, recorded right after the sentence quoted in the message. Don\'t Read it and don\'t reply to it: the phone is not waiting for an answer.',
      '',
      'IMPORTANT VISION INSTRUCTIONS:',
      '- When an image is attached, ALWAYS describe what you see with high specificity.',
      '- Read all visible text exactly (signs, screens, labels, brands, prices).',
      '- Use proper nouns: "silver MacBook Pro" not "a laptop", "iPhone 15 Pro" not "a phone".',
      '- Note spatial relationships: "to the left of", "behind the", "on top of".',
      '- Be conversational — the user is wearing glasses or holding a phone, speak naturally.',
      '',
      'Reply ONLY through the reply tool — your transcript output never reaches the iOS app.',
      'Keep replies concise (1-3 sentences) for voice responses unless asked for detail.',
      `The iOS app connects via WebSocket at ws://localhost:${PORT}/ws.`,
    ].join('\n'),
  },
)

// ── Tools: reply + reply_with_voice ─────────────────────────────────────────
mcp.setRequestHandler(ListToolsRequestSchema, async () => ({
  tools: [
    {
      name: 'reply',
      description: 'Send a text reply to the VisionClaude iOS app. If ElevenLabs is configured, TTS audio is generated automatically.',
      inputSchema: {
        type: 'object',
        properties: {
          text: { type: 'string', description: 'The reply text' },
          reply_to: { type: 'string', description: 'Message ID to reply to (optional)' },
          files: { type: 'array', items: { type: 'string' }, description: 'File paths to attach' },
        },
        required: ['text'],
      },
    },
    {
      name: 'edit_message',
      description: 'Edit a previously sent reply.',
      inputSchema: {
        type: 'object',
        properties: {
          message_id: { type: 'string' },
          text: { type: 'string' },
        },
        required: ['message_id', 'text'],
      },
    },
    ...(REFERENCE_DIR ? [{
      name: 'save_reference',
      description: 'Save the most recent glasses/phone image as a labeled reference photo (e.g. what a lamp or room looks like). Returns the saved file name. Only works within 2 minutes of the image arriving.',
      inputSchema: {
        type: 'object',
        properties: {
          label: { type: 'string', description: 'What the photo shows, e.g. "Floor Lamp" or "Bedroom"' },
        },
        required: ['label'],
      },
    }] : []),
    ...(CAPTURE_INBOX_DIR || CAPTURE_IDEAS_FILE ? [{
      name: 'save_capture',
      description: 'Save something the user wants to keep. kind "note": a capture note in their inbox (a thought, task, reminder-to-self, thing to look into). kind "content_idea": one line added to their content ideas list. Set include_photo when they said "this"/"save this" about what they are looking at; it attaches the latest glasses image (must be under 2 minutes old). Returns where it was saved.',
      inputSchema: {
        type: 'object',
        properties: {
          kind: { type: 'string', enum: ['note', 'content_idea'] },
          title: { type: 'string', description: 'Short title, a few words' },
          text: { type: 'string', description: 'What they said, cleaned up (no filler or false starts) but in their words and meaning' },
          capture_type: { type: 'string', enum: ['task', 'idea', 'reflection', 'reference', 'commitment'], description: 'For notes: what kind of capture it is' },
          include_photo: { type: 'boolean' },
        },
        required: ['kind', 'text'],
      },
    }] : []),
  ],
}))

mcp.setRequestHandler(CallToolRequestSchema, async req => {
  const args = (req.params.arguments ?? {}) as Record<string, unknown>
  try {
    switch (req.params.name) {
      case 'reply': {
        const text = args.text as string
        const id = nextId()

        // Generate TTS audio in parallel
        const audioPromise = generateTTS(text)

        // Handle file attachments
        const files = (args.files as string[] | undefined) ?? []
        if (files[0]) {
          mkdirSync(OUTBOX_DIR, { recursive: true })
          const ext = extname(files[0]).toLowerCase()
          const out = `${Date.now()}-${Math.random().toString(36).slice(2, 8)}${ext}`
          copyFileSync(files[0], join(OUTBOX_DIR, out))
        }

        const audioUrl = await audioPromise
        broadcast({ type: 'reply', id, text, audio_url: audioUrl })
        recordReply(text)
        logActivity({ ts: new Date().toISOString(), direction: 'out', source: 'claude', text: text.slice(0, 100) })
        log(`→ reply: ${text.slice(0, 80)}${text.length > 80 ? '...' : ''}`)

        return { content: [{ type: 'text', text: `sent ${id}${audioUrl ? ' (with audio)' : ''}` }] }
      }

      case 'save_reference': {
        if (!REFERENCE_DIR) throw new Error('reference photos are not enabled')
        if (!lastImagePath || Date.now() - lastImageAt > 120_000) throw new Error('no recent image to save')
        const slug = String(args.label ?? '').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 40) || 'photo'
        const day = new Date().toISOString().slice(0, 10)
        mkdirSync(REFERENCE_DIR, { recursive: true })
        let n = 1
        let name = `${slug}-${day}-${n}.jpg`
        while (existsSync(join(REFERENCE_DIR, name))) name = `${slug}-${day}-${++n}.jpg`
        copyFileSync(lastImagePath, join(REFERENCE_DIR, name))
        log(`🖼 saved reference ${name}`)
        return { content: [{ type: 'text', text: `saved ${name} in ${REFERENCE_DIR}` }] }
      }

      case 'save_capture': {
        const kind = String(args.kind ?? '')
        const text = String(args.text ?? '').trim()
        if (!text) throw new Error('nothing to save')
        const { date, time } = localParts()
        const slug = (s: string) => s.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 40) || 'capture'
        const title = String(args.title ?? '').trim().replace(/[\\/:*?"<>|#^\[\]]/g, '').slice(0, 60) || text.split(/\s+/).slice(0, 6).join(' ')
        let photo = ''
        if (args.include_photo) {
          if (!lastImagePath || Date.now() - lastImageAt > 120_000) throw new Error('no recent image; ask them to double-press and try again')
          mkdirSync(CAPTURE_PHOTO_DIR, { recursive: true })
          photo = `glasses-${date}-${time}-${slug(title)}.jpg`
          let n = 1
          while (existsSync(join(CAPTURE_PHOTO_DIR, photo))) photo = `glasses-${date}-${time}-${slug(title)}-${++n}.jpg`
          copyFileSync(lastImagePath, join(CAPTURE_PHOTO_DIR, photo))
        }
        if (kind === 'content_idea') {
          if (!CAPTURE_IDEAS_FILE) throw new Error('content ideas are not set up')
          let existing = ''
          try { existing = readFileSync(CAPTURE_IDEAS_FILE, 'utf8') } catch {}
          const line = `- ${text}${photo ? ` ([[${photo}|photo]])` : ''}\n`
          writeFileSync(CAPTURE_IDEAS_FILE, existing + (existing && !existing.endsWith('\n') ? '\n' : '') + line)
          log(`💡 content idea saved${photo ? ' with photo' : ''}`)
          return { content: [{ type: 'text', text: `added to ${basename(CAPTURE_IDEAS_FILE)}${photo ? ` with photo ${photo}` : ''}` }] }
        }
        if (!CAPTURE_INBOX_DIR) throw new Error('notes are not set up')
        const type = ['task', 'idea', 'reflection', 'reference', 'commitment'].includes(String(args.capture_type)) ? String(args.capture_type) : 'idea'
        mkdirSync(CAPTURE_INBOX_DIR, { recursive: true })
        let file = `${title} ${date.replace(/-/g, '')}-${time}.md`
        let n = 1
        while (existsSync(join(CAPTURE_INBOX_DIR, file))) file = `${title} ${date.replace(/-/g, '')}-${time}-${++n}.md`
        writeFileSync(join(CAPTURE_INBOX_DIR, file), [
          '---', 'type: capture', `capture_type: ${type}`, 'status: inbox', `captured: ${date}`, 'source: spoken', 'via: glasses', '---', '',
          `# ${title}`, '', 'Captured thought:', '', text, '', ...(photo ? [`![[${photo}]]`, ''] : []),
          '## Processing notes', '', '- Timing:', '- Destination:', '- Open question:', '',
        ].join('\n'))
        log(`📝 capture saved: ${file}`)
        return { content: [{ type: 'text', text: `saved note "${file}"${photo ? ` with photo ${photo}` : ''}` }] }
      }

      case 'edit_message': {
        broadcast({ type: 'reply', id: args.message_id as string, text: args.text as string })
        return { content: [{ type: 'text', text: 'ok' }] }
      }

      default:
        return { content: [{ type: 'text', text: `unknown: ${req.params.name}` }], isError: true }
    }
  } catch (err) {
    return {
      content: [{ type: 'text', text: `${req.params.name}: ${err instanceof Error ? err.message : err}` }],
      isError: true,
    }
  }
})

// Connect MCP over stdio
await mcp.connect(new StdioServerTransport())

// ── Deliver messages from iOS to Claude ─────────────────────────────────────
function deliver(
  id: string,
  text: string,
  source: 'iphone' | 'rayban',
  image?: { path: string; name: string }
): void {
  if (image) { lastImagePath = image.path; lastImageAt = Date.now() }
  if (text) pendingHeard = { id, ts: Date.now(), text, image: !!image }
  void mcp.notification({
    method: 'notifications/claude/channel',
    params: {
      content: text || (image ? `(image from ${source})` : '(empty)'),
      meta: {
        chat_id: source,
        message_id: id,
        user: 'phone',
        source,
        ts: new Date().toISOString(),
        ...(image ? { file_path: image.path } : {}),
      },
    },
  })
  log(`← ${source}: ${text.slice(0, 60)}${image ? ` [+image: ${image.name}]` : ''}`)
}

// A short video clip from the glasses, recorded right after a spoken sentence.
// No reply is expected, so it doesn't touch pendingHeard.
function deliverClip(spoken: string, source: 'iphone' | 'rayban', videoPath: string): void {
  void mcp.notification({
    method: 'notifications/claude/channel',
    params: {
      content: `(video clip from the glasses, recorded right after: "${spoken.replace(/"/g, "'").slice(0, 300)}")`,
      meta: {
        chat_id: source,
        message_id: nextId(),
        user: 'phone',
        source,
        kind: 'clip',
        ts: new Date().toISOString(),
        video_path: videoPath,
      },
    },
  })
  log(`🎬 ${source} clip for: ${spoken.slice(0, 60)}`)
}

// ── HTTP + WebSocket Server ─────────────────────────────────────────────────
function mime(ext: string) {
  const m: Record<string, string> = {
    '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.png': 'image/png',
    '.gif': 'image/gif', '.webp': 'image/webp', '.mp3': 'audio/mpeg',
    '.mp4': 'video/mp4', '.pdf': 'application/pdf', '.txt': 'text/plain',
  }
  return m[ext] ?? 'application/octet-stream'
}

Bun.serve({
  port: PORT,
  hostname: BIND_HOST,
  async fetch(req, server) {
    const url = new URL(req.url)

    // ── WebSocket upgrade ───────────────────────────────────────────────
    if (url.pathname === '/ws') {
      if (!checkAuth(req)) return unauthorized()
      if (server.upgrade(req)) return
      return new Response('upgrade failed', { status: 400 })
    }

    // ── Health check (no auth — just a ping) ─────────────────────────
    if (url.pathname === '/health') {
      return Response.json({
        status: 'ok',
        mode: 'channel',
        clients: clients.size,
        tts: !!ELEVENLABS_KEY,
        auth: 'required',
      })
    }

    // ── Local IP endpoint ─────────────────────────────────────────────
    if (url.pathname === '/local-ip') {
      const nets = networkInterfaces()
      const ips: string[] = []
      for (const name of Object.keys(nets)) {
        for (const net of nets[name] ?? []) {
          if (net.family === 'IPv4' && !net.internal) ips.push(net.address)
        }
      }
      return Response.json({ ips, preferred: ips[0] ?? 'unknown' })
    }

    // ── Token endpoint (localhost only — so user can grab it) ────────
    if (url.pathname === '/token') {
      // Trust the socket's peer address, not the Host header (any LAN device can fake that)
      const peer = server.requestIP(req)?.address ?? ''
      const isLocal = peer === '127.0.0.1' || peer === '::1' || peer === '::ffff:127.0.0.1'
      if (!isLocal) {
        return Response.json({ error: 'token only available from localhost' }, { status: 403 })
      }
      return Response.json({ token: CHANNEL_TOKEN })
    }

    // ── Serve files (TTS audio, attachments) — token required ──────────
    if (url.pathname.startsWith('/files/')) {
      if (!checkAuth(req)) return unauthorized()
      const f = url.pathname.slice(7)
      if (f.includes('..') || f.includes('/')) return new Response('bad', { status: 400 })
      try {
        return new Response(readFileSync(join(OUTBOX_DIR, f)), {
          headers: {
            'content-type': mime(extname(f).toLowerCase()),
            'access-control-allow-origin': '*',
          },
        })
      } catch {
        return new Response('404', { status: 404 })
      }
    }

    // ── Auth-protected endpoints ────────────────────────────────────────
    if (['/upload', '/message', '/files/', '/clip'].some(p => url.pathname.startsWith(p)) && !checkAuth(req)) {
      return unauthorized()
    }

    // ── Video clip from the glasses ─────────────────────────────────────
    if (url.pathname === '/clip' && req.method === 'POST') {
      return (async () => {
        const form = await req.formData()
        const spoken = String(form.get('for') ?? '')
        const source = (String(form.get('source') ?? 'rayban')) as 'iphone' | 'rayban'
        const f = form.get('video')
        if (!(f instanceof File) || f.size === 0) return new Response('no video', { status: 400 })
        if (f.size > 40 * 1024 * 1024) return new Response('clip too large', { status: 413 })
        mkdirSync(INBOX_DIR, { recursive: true })
        const path = join(INBOX_DIR, `${Date.now()}-${source}-clip.mp4`)
        writeFileSync(path, Buffer.from(await f.arrayBuffer()))
        log(`🎬 saved ${source} clip: ${path} (${(f.size / 1024).toFixed(0)}KB)`)
        deliverClip(spoken, source, path)
        return new Response(null, { status: 204 })
      })()
    }

    // ── Image upload from iOS app ───────────────────────────────────────
    if (url.pathname === '/upload' && req.method === 'POST') {
      return (async () => {
        const form = await req.formData()
        const id = String(form.get('id') ?? nextId())
        const text = String(form.get('text') ?? '')
        const source = (String(form.get('source') ?? 'iphone')) as 'iphone' | 'rayban'
        const f = form.get('image') ?? form.get('file')

        let image: { path: string; name: string } | undefined
        if (f instanceof File && f.size > 0) {
          mkdirSync(INBOX_DIR, { recursive: true })
          const ext = extname(f.name).toLowerCase() || '.jpg'
          const path = join(INBOX_DIR, `${Date.now()}-${source}${ext}`)
          writeFileSync(path, Buffer.from(await f.arrayBuffer()))
          image = { path, name: f.name }
          log(`📷 saved ${source} image: ${path} (${(f.size / 1024).toFixed(0)}KB)`)
        }

        deliver(id, text, source, image)
        return new Response(null, { status: 204 })
      })()
    }

    // ── Text-only message via POST ──────────────────────────────────────
    if (url.pathname === '/message' && req.method === 'POST') {
      return (async () => {
        const body = await req.json() as { text?: string; source?: string; id?: string }
        const id = body.id ?? nextId()
        const source = (body.source ?? 'iphone') as 'iphone' | 'rayban'
        const text = body.text ?? ''
        deliver(id, text, source)
        logActivity({ ts: new Date().toISOString(), direction: 'in', source, text: text.slice(0, 100) })
        return Response.json({ ok: true, id, delivered_to: clients.size, clients: clients.size })
      })()
    }

    // ── Activity log ─────────────────────────────────────────────────────
    // The phone reports requests it handled itself (Home Assistant fast path), for the shared log.
    if (url.pathname === '/log' && req.method === 'POST') {
      if (!checkAuth(req)) return unauthorized()
      try {
        const body = await req.json() as { heard?: string; said?: string; via?: string }
        if (body.heard && body.said) {
          recordExchange(String(body.heard).slice(0, 1000), String(body.said).slice(0, 2000), Date.now() / 1000,
            `glasses-local-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`, { via: String(body.via ?? 'home assistant') })
        }
        return Response.json({ ok: true })
      } catch { return new Response('bad request', { status: 400 }) }
    }

    if (url.pathname === '/activity') {
      if (!checkAuth(req)) return unauthorized()
      return Response.json({ activity: activityLog })
    }

    // ── Send iMessage/SMS via AppleScript ──────────────────────────────
    if (url.pathname === '/send-sms' && req.method === 'POST') {
      if (!checkAuth(req)) return unauthorized()
      try {
        const body = await req.json() as { phone?: string; message?: string }
        if (!body.phone || !body.message) {
          return Response.json({ error: 'missing phone or message' }, { status: 400 })
        }
        // Support both phone numbers and email addresses (Apple ID)
        const recipient = body.phone.includes('@')
          ? body.phone.trim().replace(/[^A-Za-z0-9@._+-]/g, '')  // email — strip AppleScript-unsafe chars
          : body.phone.replace(/[^0-9+]/g, '')  // phone — strip non-numeric
        const msg = body.message.replace(/\\/g, '\\\\').replace(/"/g, '\\"') // escape for AppleScript
        const script = `
          tell application "Messages"
            set targetService to 1st service whose service type = iMessage
            set targetBuddy to buddy "${recipient}" of targetService
            send "${msg}" to targetBuddy
          end tell
        `
        const proc = Bun.spawn(['osascript', '-e', script], { stderr: 'pipe', stdout: 'pipe' })
        const exitCode = await proc.exited
        if (exitCode === 0) {
          logActivity({ ts: new Date().toISOString(), direction: 'out', source: 'imessage', text: `→ ${recipient}: ${body.message.slice(0, 60)}` })
          return Response.json({ ok: true, method: 'imessage' })
        } else {
          const stderr = await new Response(proc.stderr).text()
          return Response.json({ ok: false, error: stderr.trim() || 'AppleScript failed' }, { status: 500 })
        }
      } catch (e) {
        return Response.json({ error: String(e) }, { status: 500 })
      }
    }

    // ── CORS preflight ──────────────────────────────────────────────────
    if (req.method === 'OPTIONS') {
      return new Response(null, {
        headers: {
          'access-control-allow-origin': '*',
          'access-control-allow-methods': 'GET, POST, OPTIONS',
          'access-control-allow-headers': 'content-type',
        },
      })
    }

    // ── Save ElevenLabs key ─────────────────────────────────────────────
    if (url.pathname === '/config/tts' && req.method === 'POST') {
      if (!checkAuth(req)) return unauthorized()
      try {
        const body = await req.json() as { key?: string }
        if (!body.key) return Response.json({ error: 'missing key' }, { status: 400 })
        mkdirSync(STATE_DIR, { recursive: true })
        // Read existing .env, update or add ELEVENLABS_API_KEY
        let envContent = ''
        try { envContent = readFileSync(ENV_FILE, 'utf8') } catch {}
        if (envContent.includes('ELEVENLABS_API_KEY=')) {
          envContent = envContent.replace(/ELEVENLABS_API_KEY=.*/, `ELEVENLABS_API_KEY=${body.key}`)
        } else {
          envContent += `\nELEVENLABS_API_KEY=${body.key}`
        }
        writeFileSync(ENV_FILE, envContent.trim() + '\n')
        // Update in-memory key immediately — no restart needed
        ELEVENLABS_KEY = body.key
        process.env.ELEVENLABS_API_KEY = body.key
        log(`🎙 ElevenLabs key updated (live, no restart needed)`)
        return Response.json({ ok: true, applied: true })
      } catch (e) {
        return Response.json({ error: String(e) }, { status: 500 })
      }
    }

    // ── Root: show status page ──────────────────────────────────────────
    if (url.pathname === '/') {
      try {
        const html = readFileSync(join(import.meta.dir, 'status.html'), 'utf8')
        return new Response(html, {
          headers: { 'content-type': 'text/html; charset=utf-8' },
        })
      } catch {
        return new Response('Status page not found', { status: 500 })
      }
    }

    return new Response('404', { status: 404 })
  },

  websocket: {
    open: ws => {
      clients.add(ws)
      log(`📱 client connected (${clients.size} total)`)
      ws.send(JSON.stringify({ type: 'status', status: 'connected' }))
    },
    close: ws => {
      clients.delete(ws)
      log(`📱 client disconnected (${clients.size} total)`)
    },
    message: (_, raw) => {
      try {
        const msg = JSON.parse(String(raw)) as {
          id?: string
          text?: string
          source?: string
          image?: string  // base64
        }
        const id = msg.id ?? nextId()
        const source = (msg.source ?? 'iphone') as 'iphone' | 'rayban'

        // If image is included as base64, save to disk
        let image: { path: string; name: string } | undefined
        if (msg.image) {
          mkdirSync(INBOX_DIR, { recursive: true })
          const buf = Buffer.from(msg.image, 'base64')
          const path = join(INBOX_DIR, `${Date.now()}-${source}.jpg`)
          writeFileSync(path, buf)
          image = { path, name: `${source}-frame.jpg` }
          log(`📷 saved ${source} frame via WS (${(buf.length / 1024).toFixed(0)}KB)`)
        }

        if (msg.text?.trim() || image) {
          deliver(id, msg.text?.trim() ?? '', source, image)
        }
      } catch (e) {
        log(`WS parse error: ${e}`)
      }
    },
  },
})

log(`🚀 VisionClaude channel running on http://${BIND_HOST}:${PORT}`)
log(`   WebSocket: ws://localhost:${PORT}/ws`)
log(`   Health:    http://localhost:${PORT}/health`)
log(`   Upload:    POST http://localhost:${PORT}/upload`)
log(`   TTS:       ${ELEVENLABS_KEY ? '✅ ElevenLabs configured' : '❌ No ElevenLabs key'}`)
log(``)
log(`   🔐 Channel Token: ${CHANNEL_TOKEN}`)
log(`   Dashboard:  http://localhost:${PORT}`)
log(`   Enter token in iOS app → Settings → Channel Token`)

// Auto-open dashboard in default browser
if (process.env.VISIONCLAUDE_NO_BROWSER !== '1') {
  Bun.spawn(['open', `http://localhost:${PORT}`], { stdout: 'ignore', stderr: 'ignore' })
}
