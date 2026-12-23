#!/usr/bin/env bun
// A Claude Code channel for the AI Glasses app. Claude Code starts it (see claude-meta); the iPhone sends
// what you said over the local network, it goes into the running session, and Claude's replies go back.
//
// MCP over stdio is written by hand (newline-delimited JSON-RPC) so there is nothing to install.

import { mkdirSync, readdirSync, statSync, unlinkSync, writeFileSync, readFileSync, existsSync } from "node:fs"
import { homedir } from "node:os"
import { join } from "node:path"
import { randomBytes } from "node:crypto"

const PORT = Number(process.env.META_PORT ?? 8787)
const DIR = join(homedir(), ".claude", "channels", "meta")
const INBOX = join(DIR, "inbox")
const TOKEN_FILE = join(DIR, "token")

mkdirSync(INBOX, { recursive: true })
if (!existsSync(TOKEN_FILE)) writeFileSync(TOKEN_FILE, randomBytes(16).toString("hex") + "\n", { mode: 0o600 })
const TOKEN = readFileSync(TOKEN_FILE, "utf8").trim()

// Photos older than a day go.
for (const f of readdirSync(INBOX)) {
  const p = join(INBOX, f)
  if (Date.now() - statSync(p).mtimeMs > 86_400_000) unlinkSync(p)
}

const log = (...a: unknown[]) => console.error("[meta]", ...a) // stdout belongs to MCP

// ---------- MCP (stdio) ----------

const INSTRUCTIONS = `Messages from the user's AI glasses (Ray-Ban Meta) arrive as <channel source="meta" chat_id="..." language="...">. \
The user spoke them; speech recognition can get words wrong, so work out what they meant. \
They HEAR your answer through the glasses speakers and cannot see the terminal.

Answer every message with the reply tool, passing its chat_id:
- Reply in the message's language (el = Greek, en = English).
- Spoken style: one or two short sentences. No markdown, lists, code, file paths, URLs or emoji. Say numbers the way they're spoken.
- If the work will take more than a few seconds, first call reply with done=false and a few words ("On it."), do the work, then reply with done=true and a one or two sentence outcome.
- Every message must end with exactly one reply with done=true.
- If a photo path is given, it is what the user sees right now through the glasses camera: read it.`

type Json = Record<string, any>

function send(msg: Json) {
  process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...msg }) + "\n")
}

const tools = [{
  name: "reply",
  description: "Speak a reply to the user through their glasses. Call with done=false for a short interim note, and once with done=true (the default) to finish.",
  inputSchema: {
    type: "object",
    properties: {
      chat_id: { type: "string", description: "The chat_id of the message you are answering." },
      text: { type: "string", description: "What to say: plain spoken sentences." },
      done: { type: "boolean", description: "true (default) ends this answer; false for an interim note." },
    },
    required: ["chat_id", "text"],
  },
}]

function handle(msg: Json) {
  const { id, method, params } = msg
  if (id === undefined) return // a notification from Claude Code; nothing to do
  switch (method) {
    case "initialize":
      return send({ id, result: {
        protocolVersion: params?.protocolVersion ?? "2025-06-18",
        capabilities: { experimental: { "claude/channel": {} }, tools: {} },
        serverInfo: { name: "meta", version: "0.1.0" },
        instructions: INSTRUCTIONS,
      } })
    case "ping":
      return send({ id, result: {} })
    case "tools/list":
      return send({ id, result: { tools } })
    case "tools/call": {
      if (params?.name !== "reply") return send({ id, error: { code: -32602, message: `unknown tool ${params?.name}` } })
      const { chat_id, text, done = true } = params.arguments ?? {}
      const result = deliver(String(chat_id), String(text ?? ""), done !== false)
      return send({ id, result: { content: [{ type: "text", text: result }] } })
    }
    default:
      return send({ id, error: { code: -32601, message: `no method ${method}` } })
  }
}

let buffer = ""
process.stdin.setEncoding("utf8")
process.stdin.on("data", (chunk: string) => {
  buffer += chunk
  let nl: number
  while ((nl = buffer.indexOf("\n")) >= 0) {
    const line = buffer.slice(0, nl).trim()
    buffer = buffer.slice(nl + 1)
    if (!line) continue
    try { handle(JSON.parse(line)) } catch (e) { log("bad message", e) }
  }
})
process.stdin.on("end", () => process.exit(0)) // Claude Code closed

function push(content: string, meta: Record<string, string>) {
  send({ method: "notifications/claude/channel", params: { content, meta } })
}

// ---------- HTTP for the phone ----------

/** Open answers by chat_id: the phone's request stays open and gets one JSON line per reply. */
const open = new Map<string, { write: (o: Json) => void; close: () => void }>()
let counter = 0

function deliver(chatId: string, text: string, done: boolean): string {
  const o = open.get(chatId)
  if (!o) return "Not delivered: the user is no longer listening (they asked something else or closed the app)."
  o.write({ text })
  if (done) { o.write({ done: true }); o.close() }
  return done ? "Spoken to the user." : "Spoken. Remember to finish with done=true."
}

/** Local network only: loopback, private IPv4 ranges, link-local and private IPv6. */
function isLocal(ip: string): boolean {
  ip = ip.replace(/^::ffff:/, "")
  if (ip === "::1" || /^127\./.test(ip) || /^10\./.test(ip) || /^192\.168\./.test(ip) || /^169\.254\./.test(ip)) return true
  const m = ip.match(/^172\.(\d+)\./)
  if (m && +m[1] >= 16 && +m[1] <= 31) return true
  return /^(fe80|fc|fd)/i.test(ip)
}

function authorized(req: Request): boolean {
  const given = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "")
  if (given.length !== TOKEN.length) return false
  let diff = 0
  for (let i = 0; i < given.length; i++) diff |= given.charCodeAt(i) ^ TOKEN.charCodeAt(i)
  return diff === 0
}

try {
  Bun.serve({
    port: PORT,
    hostname: "0.0.0.0",
    idleTimeout: 0, // answers can take minutes; keep-alive lines go out meanwhile
    async fetch(req, server) {
      const ip = server.requestIP(req)?.address ?? ""
      // Browsers send Origin, so a web page can't drive the session either.
      if (!isLocal(ip) || req.headers.has("origin")) return new Response("forbidden", { status: 403 })
      const path = new URL(req.url).pathname
      if (!authorized(req)) return new Response("unauthorized", { status: 401 })
      if (path === "/health") return Response.json({ ok: true })
      if (path !== "/message" || req.method !== "POST") return new Response("not found", { status: 404 })

      let body: Json
      try { body = await req.json() } catch { return new Response("bad json", { status: 400 }) }
      const text = String(body.text ?? "").trim()
      if (!text) return new Response("empty", { status: 400 })
      const language = body.language === "el" ? "el" : "en"
      const chatId = `${Date.now().toString(36)}${(counter++).toString(36)}`

      let content = text
      if (typeof body.image === "string" && body.image) {
        const photo = join(INBOX, `${chatId}.jpg`)
        writeFileSync(photo, Buffer.from(body.image, "base64"))
        content += `\n\n(Photo from the glasses camera: ${photo})`
      }

      // A new question means the user stopped listening to the previous answer.
      for (const [id, o] of open) { o.close(); open.delete(id) }

      const enc = new TextEncoder()
      let keepAlive: ReturnType<typeof setInterval>
      const stream = new ReadableStream({
        start(controller) {
          let closed = false
          const close = () => {
            if (closed) return
            closed = true
            clearInterval(keepAlive)
            open.delete(chatId)
            try { controller.close() } catch {}
          }
          const write = (o: Json) => { if (!closed) controller.enqueue(enc.encode(JSON.stringify(o) + "\n")) }
          open.set(chatId, { write, close })
          keepAlive = setInterval(() => { if (!closed) controller.enqueue(enc.encode("\n")) }, 10_000)
          req.signal.addEventListener("abort", close)
        },
        cancel() { clearInterval(keepAlive); open.delete(chatId) },
      })

      log(`«${text}»`)
      push(content, { chat_id: chatId, language })
      return new Response(stream, { headers: { "content-type": "application/x-ndjson", "cache-control": "no-store" } })
    },
  })
  log(`listening on port ${PORT}`)
} catch (e) {
  log(`could not listen on port ${PORT} (is another claude-meta session open?):`, e)
}
