import * as path from 'node:path';
import { CfnOutput, Duration, RemovalPolicy, Stack, type StackProps } from 'aws-cdk-lib';
import { WebSocketApi, WebSocketStage } from 'aws-cdk-lib/aws-apigatewayv2';
import { WebSocketLambdaIntegration } from 'aws-cdk-lib/aws-apigatewayv2-integrations';
import { AttributeType, Billing, TableV2 } from 'aws-cdk-lib/aws-dynamodb';
import { Architecture, Runtime } from 'aws-cdk-lib/aws-lambda';
import { NodejsFunction, OutputFormat } from 'aws-cdk-lib/aws-lambda-nodejs';
import { LogGroup, RetentionDays } from 'aws-cdk-lib/aws-logs';
import type { Construct } from 'constructs';
import type { DeployConfig } from './config.js';

const backendDir = path.resolve(import.meta.dirname, '../../backend');

/** API Gateway turns away frames beyond this rate across the whole chat, which caps the bill. */
export const THROTTLE = { ratePerSecond: 20, burst: 50 } as const;

export interface ChatStackProps extends StackProps {
  config: DeployConfig;
  /** Website addresses allowed to connect from a browser, besides the site's own domain. */
  siteOrigins: string[];
}

/**
 * The chat itself: an API Gateway WebSocket API that keeps the browsers' connections open, one
 * Lambda function that handles every event, and two DynamoDB tables (connections and messages),
 * all billed per use, so a quiet room costs close to nothing.
 */
export class ChatStack extends Stack {
  constructor(scope: Construct, id: string, props: ChatStackProps) {
    super(scope, id, props);
    const { config } = props;
    const origins = [...(config.siteDomain ? [`https://${config.siteDomain}`] : []), ...props.siteOrigins];

    const connections = new TableV2(this, 'Connections', {
      partitionKey: { name: 'connectionId', type: AttributeType.STRING },
      billing: Billing.onDemand(),
      timeToLiveAttribute: 'expiresAt',
      // Only who is online right now.
      removalPolicy: RemovalPolicy.DESTROY,
    });

    const messages = new TableV2(this, 'Messages', {
      partitionKey: { name: 'room', type: AttributeType.STRING },
      sortKey: { name: 'sk', type: AttributeType.STRING },
      billing: Billing.onDemand(),
      timeToLiveAttribute: 'expiresAt',
      // Messages only live 30 days anyway, so they go with the stack (deploy/teardown.sh says so first).
      removalPolicy: RemovalPolicy.DESTROY,
    });

    const logGroup = new LogGroup(this, 'ChatLogs', {
      logGroupName: '/chat-room/chat',
      retention: RetentionDays.TWO_WEEKS,
      removalPolicy: RemovalPolicy.DESTROY,
    });

    const fn = new NodejsFunction(this, 'ChatFunction', {
      description: 'Chat-Room WebSocket events',
      entry: path.join(backendDir, 'src/lambda.ts'),
      handler: 'handler',
      projectRoot: backendDir,
      depsLockFilePath: path.join(backendDir, 'package-lock.json'),
      runtime: Runtime.NODEJS_22_X,
      architecture: Architecture.ARM_64,
      memorySize: 256,
      timeout: Duration.seconds(10),
      logGroup,
      environment: {
        NODE_OPTIONS: '--enable-source-maps',
        CONNECTIONS_TABLE: connections.tableName,
        MESSAGES_TABLE: messages.tableName,
        ALLOWED_ORIGINS: origins.join(','),
      },
      bundling: {
        format: OutputFormat.ESM,
        minify: true,
        sourceMap: true,
        target: 'node22',
        // The AWS SDK comes with the Lambda runtime, so it isn't bundled.
        externalModules: ['@aws-sdk/*'],
      },
    });
    connections.grantReadWriteData(fn);
    messages.grantReadWriteData(fn);

    const integration = new WebSocketLambdaIntegration('Chat', fn);
    const api = new WebSocketApi(this, 'ChatApi', {
      apiName: 'chat-room',
      description: 'Chat-Room WebSocket API',
      connectRouteOptions: { integration },
      disconnectRouteOptions: { integration },
      defaultRouteOptions: { integration },
    });

    const stage = new WebSocketStage(this, 'LiveStage', {
      webSocketApi: api,
      stageName: 'live',
      autoDeploy: true,
      throttle: { rateLimit: THROTTLE.ratePerSecond, burstLimit: THROTTLE.burst },
    });
    api.grantManageConnections(fn);

    new CfnOutput(this, 'SocketUrl', { description: 'The address the page connects to.', value: stage.url });
    new CfnOutput(this, 'FunctionName', { value: fn.functionName });
    new CfnOutput(this, 'MessagesTable', { value: messages.tableName });
  }
}
