import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { cleanName, cleanText, handleFrame, LIMITS, MemoryStore, originAllowed, type Sender } from '../src/chat.js';

/** A Sender that records what each connection got, and treats some connections as gone. */
function recorder(gone: string[] = []) {
  const sent: Record<string, any[]> = {};
  const sender: Sender = {
    async send(id, payload) {
      if (gone.includes(id)) return 'gone';
      (sent[id] ??= []).push(payload);
      return 'ok';
    },
  };
  return { sent, sender };
}

async function room(...ids: string[]) {
  const store = new MemoryStore();
  for (const id of ids) await store.addConnection(id);
  return store;
}

const frame = (value: unknown) => JSON.stringify(value);

describe('cleaning names and messages', () => {
  it('keeps apostrophes, quotes, HTML and emoji as plain text', () => {
    assert.equal(cleanText("It's \"fine\" <b>really</b> 😀"), "It's \"fine\" <b>really</b> 😀");
  });
  it('trims and refuses empty values', () => {
    assert.equal(cleanName('  Nikhil  '), 'Nikhil');
    assert.equal(cleanName('   '), null);
    assert.equal(cleanText(''), null);
    assert.equal(cleanText(42), null);
  });
  it('puts a name on one line and drops control characters', () => {
    assert.equal(cleanName('Ni\nkhil\u0007'), 'Ni khil');
  });
  it('counts an emoji as one character', () => {
    assert.equal(cleanName('😀'.repeat(LIMITS.nameMax)), '😀'.repeat(LIMITS.nameMax));
    assert.equal(cleanName('a'.repeat(LIMITS.nameMax + 1)), null);
    assert.equal(cleanText('a'.repeat(LIMITS.textMax + 1)), null);
  });
  it('keeps line breaks in messages but squeezes long runs of them', () => {
    assert.equal(cleanText('one\r\ntwo\n\n\n\nthree'), 'one\ntwo\n\nthree');
  });
});

describe('handleFrame', () => {
  it('sends a message to everyone in the room, the sender included', async () => {
    const store = await room('a', 'b');
    const { sent, sender } = recorder();
    await handleFrame({ store, sender, now: () => 0, newId: () => 'm1' }, 'a', frame({ action: 'send', name: 'Asha', text: 'Hi' }));
    const expected = { type: 'message', message: { id: 'm1', name: 'Asha', text: 'Hi', sentAt: '1970-01-01T00:00:00.000Z' } };
    assert.deepEqual(sent.a, [expected]);
    assert.deepEqual(sent.b, [expected]);
  });

  it('answers history with the latest messages, oldest first', async () => {
    const store = await room('a');
    const { sent, sender } = recorder();
    let t = 0;
    for (const text of ['one', 'two', 'three']) {
      t += LIMITS.windowMs; // a new window each time, so the send limit doesn't get in the way
      await handleFrame({ store, sender, now: () => t }, 'a', frame({ action: 'send', name: 'A', text }));
    }
    await handleFrame({ store, sender }, 'a', frame({ action: 'history' }));
    const history = sent.a.at(-1);
    assert.equal(history.type, 'history');
    assert.deepEqual(history.messages.map((m: any) => m.text), ['one', 'two', 'three']);
  });

  it('keeps only the newest messages in history', async () => {
    const store = await room('a');
    for (let i = 0; i < LIMITS.historySize + 10; i++) {
      await store.saveMessage({ id: String(i), name: 'A', text: String(i), sentAt: '' });
    }
    const { sent, sender } = recorder();
    await handleFrame({ store, sender }, 'a', frame({ action: 'history' }));
    assert.equal(sent.a[0].messages.length, LIMITS.historySize);
    assert.equal(sent.a[0].messages.at(-1).text, String(LIMITS.historySize + 9));
  });

  it('refuses a bad name or message, only to the sender, and saves nothing', async () => {
    const store = await room('a', 'b');
    const { sent, sender } = recorder();
    await handleFrame({ store, sender }, 'a', frame({ action: 'send', name: '', text: 'hi' }));
    await handleFrame({ store, sender }, 'a', frame({ action: 'send', name: 'A', text: '' }));
    assert.deepEqual(sent.a.map((p) => p.code), ['bad-name', 'bad-text']);
    assert.equal(sent.b, undefined);
    assert.deepEqual(await store.recentMessages(10), []);
  });

  it('refuses anything that is not a JSON object, and unknown actions', async () => {
    const store = await room('a');
    const { sent, sender } = recorder();
    for (const body of ['not json', '[]', 'null', '', frame({ action: 'drop-table' })]) {
      await handleFrame({ store, sender }, 'a', body);
    }
    assert.deepEqual(sent.a.map((p) => p.code), ['bad-request', 'bad-request', 'bad-request', 'bad-request', 'unknown-action']);
  });

  it('answers nothing to a ping', async () => {
    const store = await room('a');
    const { sent, sender } = recorder();
    await handleFrame({ store, sender }, 'a', frame({ action: 'ping' }));
    assert.equal(sent.a, undefined);
  });

  it(`lets a connection send ${LIMITS.burst} messages per window, then asks it to slow down`, async () => {
    const store = await room('a');
    const { sent, sender } = recorder();
    const send = (now: number) =>
      handleFrame({ store, sender, now: () => now }, 'a', frame({ action: 'send', name: 'A', text: 'x' }));
    for (let i = 0; i < LIMITS.burst; i++) await send(1000 + i);
    await send(1000 + LIMITS.burst);
    assert.equal(sent.a.at(-1).code, 'too-fast');
    assert.equal((await store.recentMessages(100)).length, LIMITS.burst);
    await send(1000 + LIMITS.windowMs);
    assert.equal(sent.a.at(-1).type, 'message');
  });

  it('forgets connections that have gone', async () => {
    const store = await room('a', 'left');
    const { sender } = recorder(['left']);
    await handleFrame({ store, sender }, 'a', frame({ action: 'send', name: 'A', text: 'hi' }));
    assert.deepEqual(await store.listConnections(), ['a']);
  });
});

describe('originAllowed', () => {
  const allowed = ['https://main.d123.amplifyapp.com', 'https://chat.example.com'];
  it('lets the site in and keeps other sites out', () => {
    assert.equal(originAllowed('https://chat.example.com', allowed), true);
    assert.equal(originAllowed('https://CHAT.example.com/', allowed), true);
    assert.equal(originAllowed('https://evil.example.com', allowed), false);
    assert.equal(originAllowed(undefined, allowed), false);
  });
  it('lets everything in when no list is set', () => {
    assert.equal(originAllowed(undefined, []), true);
  });
});
