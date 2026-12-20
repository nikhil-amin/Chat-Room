/**
 * The chat room's rules, kept apart from AWS so the same code runs on Lambda (lambda.ts) and in
 * the local dev server (dev-server.ts), and can be tested without either.
 *
 * Messages the browser sends, as JSON:
 *   { "action": "history" }                          ask for the latest messages
 *   { "action": "send", "name": "...", "text": "..." }  post a message to everyone
 *   { "action": "ping" }                             keep an idle connection open (no answer)
 *
 * Messages the server sends back:
 *   { "type": "history", "messages": [ChatMessage, ...] }   oldest first
 *   { "type": "message", "message": ChatMessage }          someone posted (the sender gets it too)
 *   { "type": "error", "code": "...", "error": "..." }      only to the connection that caused it
 */

export const LIMITS = {
  /** Longest name, in characters. */
  nameMax: 30,
  /** Longest message, in characters. */
  textMax: 1000,
  /** How many past messages a new visitor sees. */
  historySize: 50,
  /** Each connection may send this many messages in each window... */
  burst: 5,
  /** ...of this many milliseconds. */
  windowMs: 10_000,
  /** Messages are deleted after this many days (DynamoDB's TTL does it on AWS). */
  keepDays: 30,
} as const;

export interface ChatMessage {
  id: string;
  name: string;
  text: string;
  /** When the server got it, as an ISO 8601 time in UTC. */
  sentAt: string;
}

/** Where connections and messages are kept: DynamoDB on AWS, memory in the dev server. */
export interface Store {
  addConnection(connectionId: string, now: number): Promise<void>;
  removeConnection(connectionId: string): Promise<void>;
  listConnections(): Promise<string[]>;
  /** True when this connection may send one more message now, and counts it. */
  takeSendSlot(connectionId: string, now: number): Promise<boolean>;
  saveMessage(message: ChatMessage, now: number): Promise<void>;
  /** The newest messages, oldest first. */
  recentMessages(limit: number): Promise<ChatMessage[]>;
}

/** Sends to one connection. "gone" means the browser has left and the connection can be forgotten. */
export interface Sender {
  send(connectionId: string, payload: unknown): Promise<'ok' | 'gone'>;
}

export type ErrorCode = 'bad-request' | 'bad-name' | 'bad-text' | 'too-fast' | 'unknown-action';

const CONTROL_CHARS = /[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/g;

/** Trims, drops control characters, and refuses empty or too-long values. Returns null when refused. */
function clean(raw: unknown, max: number, singleLine: boolean): string | null {
  if (typeof raw !== 'string') return null;
  let value = raw.normalize('NFC').replace(CONTROL_CHARS, '');
  if (singleLine) value = value.replace(/[\r\n\t]+/g, ' ');
  else value = value.replace(/\r\n?/g, '\n').replace(/\n{3,}/g, '\n\n');
  value = value.trim();
  // Count characters as people see them (an emoji is one), not UTF-16 units.
  const length = [...value].length;
  if (length === 0 || length > max) return null;
  return value;
}

export const cleanName = (raw: unknown) => clean(raw, LIMITS.nameMax, true);
export const cleanText = (raw: unknown) => clean(raw, LIMITS.textMax, false);

function errorReply(code: ErrorCode, error: string) {
  return { type: 'error', code, error };
}

/** Sends one payload to every connection at once, and forgets the ones that have gone. */
export async function broadcast(store: Store, sender: Sender, payload: unknown): Promise<number> {
  const ids = await store.listConnections();
  const results = await Promise.allSettled(ids.map((id) => sender.send(id, payload)));
  let delivered = 0;
  await Promise.all(
    results.map(async (result, i) => {
      if (result.status === 'fulfilled' && result.value === 'ok') delivered++;
      else if (result.status === 'fulfilled' && result.value === 'gone') await store.removeConnection(ids[i]);
      else if (result.status === 'rejected') console.warn('send failed', ids[i], result.reason);
    }),
  );
  return delivered;
}

export interface Deps {
  store: Store;
  sender: Sender;
  now?: () => number;
  newId?: () => string;
}

/** Handles one frame from a browser. */
export async function handleFrame(deps: Deps, connectionId: string, body: string | null | undefined): Promise<void> {
  const { store, sender } = deps;
  const now = (deps.now ?? Date.now)();
  const reply = (payload: unknown) => sender.send(connectionId, payload);

  let frame: Record<string, unknown>;
  try {
    const parsed: unknown = JSON.parse(body ?? '');
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) throw new Error('not an object');
    frame = parsed as Record<string, unknown>;
  } catch {
    await reply(errorReply('bad-request', 'Messages must be JSON objects with an "action".'));
    return;
  }

  switch (frame.action) {
    case 'ping':
      return;
    case 'history': {
      const messages = await store.recentMessages(LIMITS.historySize);
      await reply({ type: 'history', messages });
      return;
    }
    case 'send': {
      const name = cleanName(frame.name);
      if (!name) {
        await reply(errorReply('bad-name', `Enter a name of up to ${LIMITS.nameMax} characters.`));
        return;
      }
      const text = cleanText(frame.text);
      if (!text) {
        await reply(errorReply('bad-text', `Messages can be 1 to ${LIMITS.textMax} characters.`));
        return;
      }
      if (!(await store.takeSendSlot(connectionId, now))) {
        await reply(errorReply('too-fast', 'Slow down a little, then send again.'));
        return;
      }
      const message: ChatMessage = {
        id: (deps.newId ?? (() => crypto.randomUUID()))(),
        name,
        text,
        sentAt: new Date(now).toISOString(),
      };
      await store.saveMessage(message, now);
      await broadcast(store, sender, { type: 'message', message });
      return;
    }
    default:
      await reply(errorReply('unknown-action', 'Unknown action.'));
  }
}

/**
 * Whether a browser on this page may connect. Browsers always send their page's Origin, so this
 * stops other websites from using the chat; it can't stop scripts that aren't browsers.
 */
export function originAllowed(origin: string | undefined, allowed: string[]): boolean {
  if (allowed.length === 0) return true;
  if (!origin) return false;
  return allowed.includes(origin.replace(/\/$/, '').toLowerCase());
}

/** A Store in memory, for the dev server and the tests. Everything is lost when it stops. */
export class MemoryStore implements Store {
  private connections = new Map<string, { windowStart: number; count: number }>();
  private messages: ChatMessage[] = [];

  async addConnection(id: string) {
    this.connections.set(id, { windowStart: 0, count: 0 });
  }
  async removeConnection(id: string) {
    this.connections.delete(id);
  }
  async listConnections() {
    return [...this.connections.keys()];
  }
  async takeSendSlot(id: string, now: number) {
    const c = this.connections.get(id);
    if (!c) return false;
    if (now - c.windowStart >= LIMITS.windowMs) {
      c.windowStart = now;
      c.count = 1;
      return true;
    }
    if (c.count >= LIMITS.burst) return false;
    c.count++;
    return true;
  }
  async saveMessage(message: ChatMessage) {
    this.messages.push(message);
    if (this.messages.length > 500) this.messages.splice(0, this.messages.length - 500);
  }
  async recentMessages(limit: number) {
    return this.messages.slice(-limit);
  }
}
