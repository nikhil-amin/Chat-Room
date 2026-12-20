import {
  ApiGatewayManagementApiClient,
  GoneException,
  PostToConnectionCommand,
} from '@aws-sdk/client-apigatewaymanagementapi';
import type { APIGatewayProxyResult, APIGatewayProxyWebsocketEventV2 } from 'aws-lambda';
import { handleFrame, originAllowed, type Sender } from './chat.js';
import { DynamoStore } from './dynamo-store.js';

/**
 * The one Lambda function behind the API Gateway WebSocket API. API Gateway keeps the browsers'
 * connections open and calls this for each event: $connect, $disconnect, and $default for every
 * frame a browser sends.
 */

const store = new DynamoStore(requiredEnv('CONNECTIONS_TABLE'), requiredEnv('MESSAGES_TABLE'));
const allowedOrigins = (process.env.ALLOWED_ORIGINS ?? '')
  .split(',')
  .map((o) => o.trim().replace(/\/$/, '').toLowerCase())
  .filter(Boolean);

function requiredEnv(name: string): string {
  const value = process.env[name];
  if (!value) throw new Error(`${name} isn't set`);
  return value;
}

const clients = new Map<string, ApiGatewayManagementApiClient>();
function senderFor(event: APIGatewayProxyWebsocketEventV2): Sender {
  const endpoint = `https://${event.requestContext.domainName}/${event.requestContext.stage}`;
  let client = clients.get(endpoint);
  if (!client) {
    client = new ApiGatewayManagementApiClient({ endpoint });
    clients.set(endpoint, client);
  }
  const api = client;
  return {
    async send(connectionId, payload) {
      try {
        await api.send(
          new PostToConnectionCommand({ ConnectionId: connectionId, Data: Buffer.from(JSON.stringify(payload)) }),
        );
        return 'ok';
      } catch (err) {
        if (err instanceof GoneException) return 'gone';
        throw err;
      }
    },
  };
}

const done = (statusCode = 200): APIGatewayProxyResult => ({ statusCode, body: '' });

// $connect events carry headers, which the WebSocket event type leaves out.
type Event = APIGatewayProxyWebsocketEventV2 & { headers?: Record<string, string | undefined> };

export async function handler(event: Event): Promise<APIGatewayProxyResult> {
  const { routeKey, connectionId } = event.requestContext;
  switch (routeKey) {
    case '$connect': {
      const origin = event.headers?.origin ?? event.headers?.Origin;
      if (!originAllowed(origin, allowedOrigins)) {
        console.warn('refused a connection from origin', origin ?? '(none)');
        return done(403);
      }
      await store.addConnection(connectionId, Date.now());
      return done();
    }
    case '$disconnect':
      await store.removeConnection(connectionId);
      return done();
    default:
      await handleFrame({ store, sender: senderFor(event) }, connectionId, event.body);
      return done();
  }
}
