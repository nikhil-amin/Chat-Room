/**
 * Runs Chat-Room on your own computer with no AWS: the page from ../web and the same chat code
 * as on Lambda, with messages kept in memory (lost when it stops).
 *
 *   npm run dev            then open http://localhost:8080
 *   PORT=3000 npm run dev  another port
 */
import { createReadStream, existsSync, statSync } from 'node:fs';
import { createServer } from 'node:http';
import { extname, join, normalize, resolve } from 'node:path';
import { randomUUID } from 'node:crypto';
import { WebSocketServer, type WebSocket } from 'ws';
import { handleFrame, MemoryStore, type Sender } from './chat.js';

const port = Number(process.env.PORT ?? 8080);
const webDir = resolve(import.meta.dirname, '../../web');
const types: Record<string, string> = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.png': 'image/png',
  '.svg': 'image/svg+xml',
  '.mp3': 'audio/mpeg',
  '.ico': 'image/x-icon',
  '.webmanifest': 'application/manifest+json',
};

const server = createServer((req, res) => {
  const path = decodeURIComponent(new URL(req.url ?? '/', 'http://localhost').pathname);
  if (path === '/config.js') {
    // The deployed site gets this file from deploy.sh, with the AWS address in it.
    res.writeHead(200, { 'content-type': types['.js'], 'cache-control': 'no-store' });
    res.end(`window.CHAT_CONFIG = { socketUrl: "ws://" + location.host + "/ws" };\n`);
    return;
  }
  const file = normalize(join(webDir, path === '/' ? 'index.html' : path));
  if (!file.startsWith(webDir) || !existsSync(file) || !statSync(file).isFile()) {
    res.writeHead(404, { 'content-type': 'text/plain' }).end('Not found');
    return;
  }
  res.writeHead(200, { 'content-type': types[extname(file)] ?? 'application/octet-stream' });
  createReadStream(file).pipe(res);
});

const store = new MemoryStore();
const sockets = new Map<string, WebSocket>();
const sender: Sender = {
  async send(id, payload) {
    const socket = sockets.get(id);
    if (!socket || socket.readyState !== socket.OPEN) return 'gone';
    socket.send(JSON.stringify(payload));
    return 'ok';
  },
};

const wss = new WebSocketServer({ server, path: '/ws' });
wss.on('connection', async (socket) => {
  const id = randomUUID();
  sockets.set(id, socket);
  await store.addConnection(id);
  socket.on('message', (data) => {
    handleFrame({ store, sender }, id, data.toString()).catch((err) => console.error(err));
  });
  socket.on('close', () => {
    sockets.delete(id);
    store.removeConnection(id).catch(() => {});
  });
});

server.listen(port, () => console.log(`Chat-Room is running at http://localhost:${port}`));
