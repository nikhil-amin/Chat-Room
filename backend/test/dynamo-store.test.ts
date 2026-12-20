import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { ConditionalCheckFailedException } from '@aws-sdk/client-dynamodb';
import { DynamoStore, ROOM } from '../src/dynamo-store.js';
import { LIMITS } from '../src/chat.js';

/** A stand-in for DynamoDB that records each command and answers from a list. */
function fakeDb(answers: Array<unknown | Error>) {
  const calls: any[] = [];
  return {
    calls,
    db: {
      async send(command: any) {
        calls.push({ name: command.constructor.name, input: command.input });
        const answer = answers.shift();
        if (answer instanceof Error) throw answer;
        return answer ?? {};
      },
    } as any,
  };
}

const conditionFailed = () => new ConditionalCheckFailedException({ message: 'no', $metadata: {} });

describe('DynamoStore send limit', () => {
  it('counts one more inside the window', async () => {
    const { db, calls } = fakeDb([{}]);
    assert.equal(await new DynamoStore('C', 'M', db).takeSendSlot('a', 50_000), true);
    assert.equal(calls.length, 1);
    assert.match(calls[0].input.ConditionExpression, /#count < :burst/);
    assert.equal(calls[0].input.ExpressionAttributeValues[':cutoff'], 50_000 - LIMITS.windowMs);
  });
  it('starts a new window when the old one has run out', async () => {
    const { db, calls } = fakeDb([conditionFailed(), {}]);
    assert.equal(await new DynamoStore('C', 'M', db).takeSendSlot('a', 50_000), true);
    assert.equal(calls[1].input.ExpressionAttributeValues[':now'], 50_000);
  });
  it('says no when both conditions fail (over the limit, or the connection is gone)', async () => {
    const { db } = fakeDb([conditionFailed(), conditionFailed()]);
    assert.equal(await new DynamoStore('C', 'M', db).takeSendSlot('a', 50_000), false);
  });
  it('passes other errors on', async () => {
    const { db } = fakeDb([new Error('throttled')]);
    await assert.rejects(new DynamoStore('C', 'M', db).takeSendSlot('a', 1), /throttled/);
  });
});

describe('DynamoStore messages', () => {
  it(`saves with a key that sorts by time and a TTL of ${LIMITS.keepDays} days`, async () => {
    const { db, calls } = fakeDb([{}]);
    const message = { id: 'm1', name: 'A', text: 'hi', sentAt: '2026-12-20T10:00:00.000Z' };
    await new DynamoStore('C', 'M', db).saveMessage(message, 1_000_000);
    const item = calls[0].input.Item;
    assert.equal(item.room, ROOM);
    assert.equal(item.sk, '2026-12-20T10:00:00.000Z#m1');
    assert.equal(item.expiresAt, 1000 + LIMITS.keepDays * 86_400);
  });
  it('reads the newest first and hands them back oldest first, hiding expired ones', async () => {
    const future = Math.floor(Date.now() / 1000) + 3600;
    const { db, calls } = fakeDb([
      {
        Items: [
          { id: '3', name: 'A', text: 'three', sentAt: 't3', expiresAt: future },
          { id: '2', name: 'A', text: 'expired', sentAt: 't2', expiresAt: 1 },
          { id: '1', name: 'A', text: 'one', sentAt: 't1', expiresAt: future },
        ],
      },
    ]);
    const messages = await new DynamoStore('C', 'M', db).recentMessages(50);
    assert.equal(calls[0].input.ScanIndexForward, false);
    assert.equal(calls[0].input.Limit, 50);
    assert.deepEqual(messages.map((m) => m.text), ['one', 'three']);
  });
  it('lists every connection across pages', async () => {
    const { db } = fakeDb([
      { Items: [{ connectionId: 'a' }], LastEvaluatedKey: { connectionId: 'a' } },
      { Items: [{ connectionId: 'b' }] },
    ]);
    assert.deepEqual(await new DynamoStore('C', 'M', db).listConnections(), ['a', 'b']);
  });
});
