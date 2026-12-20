import { ConditionalCheckFailedException, DynamoDBClient } from '@aws-sdk/client-dynamodb';
import {
  DeleteCommand,
  DynamoDBDocumentClient,
  PutCommand,
  QueryCommand,
  ScanCommand,
  UpdateCommand,
} from '@aws-sdk/lib-dynamodb';
import { LIMITS, type ChatMessage, type Store } from './chat.js';

/** The one room. The key leaves space for more rooms later. */
export const ROOM = 'main';

/** API Gateway closes every connection within 2 hours, so a connection row older than that is a leftover. */
const CONNECTION_TTL_SECONDS = 3 * 60 * 60;

/**
 * Connections and messages in DynamoDB (on-demand, so an idle room costs nothing).
 *
 * Connections table: connectionId (key), windowStart and count for the send limit, expiresAt (TTL).
 * Messages table: room (partition key), sk = "<sentAt>#<id>" (sort key), name, text, sentAt, id,
 * expiresAt (TTL, LIMITS.keepDays after it was sent).
 */
export class DynamoStore implements Store {
  private db: Pick<DynamoDBDocumentClient, 'send'>;

  constructor(
    private connectionsTable: string,
    private messagesTable: string,
    /** The tests pass a stand-in here. */
    db?: Pick<DynamoDBDocumentClient, 'send'>,
  ) {
    this.db = db ?? DynamoDBDocumentClient.from(new DynamoDBClient({}));
  }

  async addConnection(connectionId: string, now: number) {
    await this.db.send(
      new PutCommand({
        TableName: this.connectionsTable,
        Item: { connectionId, windowStart: 0, count: 0, expiresAt: Math.floor(now / 1000) + CONNECTION_TTL_SECONDS },
      }),
    );
  }

  async removeConnection(connectionId: string) {
    await this.db.send(new DeleteCommand({ TableName: this.connectionsTable, Key: { connectionId } }));
  }

  async listConnections() {
    const ids: string[] = [];
    let start: Record<string, unknown> | undefined;
    do {
      const page = await this.db.send(
        new ScanCommand({
          TableName: this.connectionsTable,
          ProjectionExpression: 'connectionId',
          ExclusiveStartKey: start,
        }),
      );
      for (const item of page.Items ?? []) ids.push(String(item.connectionId));
      start = page.LastEvaluatedKey;
    } while (start);
    return ids;
  }

  /** Two conditional updates, so two Lambda runs at once can't both slip past the limit. */
  async takeSendSlot(connectionId: string, now: number) {
    const cutoff = now - LIMITS.windowMs;
    try {
      // Still inside the current window and under the limit: count one more.
      await this.db.send(
        new UpdateCommand({
          TableName: this.connectionsTable,
          Key: { connectionId },
          UpdateExpression: 'SET #count = #count + :one',
          ConditionExpression: 'attribute_exists(connectionId) AND windowStart > :cutoff AND #count < :burst',
          ExpressionAttributeNames: { '#count': 'count' },
          ExpressionAttributeValues: { ':one': 1, ':cutoff': cutoff, ':burst': LIMITS.burst },
        }),
      );
      return true;
    } catch (err) {
      if (!(err instanceof ConditionalCheckFailedException)) throw err;
    }
    try {
      // The window has run out: start a new one with this message.
      await this.db.send(
        new UpdateCommand({
          TableName: this.connectionsTable,
          Key: { connectionId },
          UpdateExpression: 'SET windowStart = :now, #count = :one',
          ConditionExpression: 'attribute_exists(connectionId) AND windowStart <= :cutoff',
          ExpressionAttributeNames: { '#count': 'count' },
          ExpressionAttributeValues: { ':now': now, ':one': 1, ':cutoff': cutoff },
        }),
      );
      return true;
    } catch (err) {
      if (err instanceof ConditionalCheckFailedException) return false;
      throw err;
    }
  }

  async saveMessage(message: ChatMessage, now: number) {
    await this.db.send(
      new PutCommand({
        TableName: this.messagesTable,
        Item: {
          room: ROOM,
          sk: `${message.sentAt}#${message.id}`,
          ...message,
          expiresAt: Math.floor(now / 1000) + LIMITS.keepDays * 24 * 60 * 60,
        },
      }),
    );
  }

  async recentMessages(limit: number) {
    const page = await this.db.send(
      new QueryCommand({
        TableName: this.messagesTable,
        KeyConditionExpression: 'room = :room',
        ExpressionAttributeValues: { ':room': ROOM },
        ScanIndexForward: false,
        Limit: limit,
      }),
    );
    // DynamoDB deletes expired rows within a day or two, so hide any it hasn't got to yet.
    const nowSeconds = Math.floor(Date.now() / 1000);
    return (page.Items ?? [])
      .filter((item) => typeof item.expiresAt !== 'number' || item.expiresAt > nowSeconds)
      .map((item) => ({ id: item.id, name: item.name, text: item.text, sentAt: item.sentAt }) as ChatMessage)
      .reverse();
  }
}
