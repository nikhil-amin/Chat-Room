import assert from 'node:assert/strict';
import { test } from 'node:test';
import { App } from 'aws-cdk-lib';
import { Match, Template } from 'aws-cdk-lib/assertions';
import { ChatStack, THROTTLE } from '../lib/chat-stack.js';
import { loadConfig } from '../lib/config.js';
import { GitHubDeployStack } from '../lib/github-deploy-stack.js';
import { SiteStack } from '../lib/site-stack.js';

const config = loadConfig({ SITE_DOMAIN: 'chat.example.com' });
const app = new App();
const siteStack = new SiteStack(app, 'Site');
const chatStack = new ChatStack(app, 'Chat', { config, siteOrigins: ['https://main.abc.amplifyapp.com'] });
const deployStack = new GitHubDeployStack(app, 'Deploy', { config });
const site = Template.fromStack(siteStack);
const chat = Template.fromStack(chatStack);
const deploy = Template.fromStack(deployStack);

test('the chat runs on Node 22 Lambda with both tables and the allowed site addresses', () => {
  chat.hasResourceProperties('AWS::Lambda::Function', {
    Runtime: 'nodejs22.x',
    Architectures: ['arm64'],
    Handler: 'index.handler',
    Environment: {
      Variables: Match.objectLike({
        CONNECTIONS_TABLE: Match.anyValue(),
        MESSAGES_TABLE: Match.anyValue(),
        ALLOWED_ORIGINS: 'https://chat.example.com,https://main.abc.amplifyapp.com',
      }),
    },
  });
});

test('one WebSocket API sends connect, disconnect and every frame to the function', () => {
  chat.hasResourceProperties('AWS::ApiGatewayV2::Api', { ProtocolType: 'WEBSOCKET' });
  for (const route of ['$connect', '$disconnect', '$default']) {
    chat.hasResourceProperties('AWS::ApiGatewayV2::Route', { RouteKey: route });
  }
});

test('the stage is throttled so a flood of messages can not run up the bill', () => {
  chat.hasResourceProperties('AWS::ApiGatewayV2::Stage', {
    StageName: 'live',
    DefaultRouteSettings: { ThrottlingRateLimit: THROTTLE.ratePerSecond, ThrottlingBurstLimit: THROTTLE.burst },
  });
});

test('both tables are on-demand, delete old rows with TTL, and go with the stack', () => {
  const tables = chat.findResources('AWS::DynamoDB::GlobalTable');
  assert.equal(Object.keys(tables).length, 2);
  for (const table of Object.values(tables)) {
    assert.equal(table.Properties.BillingMode, 'PAY_PER_REQUEST');
    assert.deepEqual(table.Properties.TimeToLiveSpecification, { AttributeName: 'expiresAt', Enabled: true });
  }
  for (const table of Object.values(tables)) assert.equal(table.DeletionPolicy, 'Delete');
  const keys = Object.values(tables).map((t) =>
    t.Properties.KeySchema.map((k: { AttributeName: string }) => k.AttributeName).join(','),
  );
  assert.deepEqual(keys.sort(), ['connectionId', 'room,sk']);
});

test('the function may post to connections, and logs are kept two weeks', () => {
  chat.hasResourceProperties('AWS::IAM::Policy', {
    PolicyDocument: {
      Statement: Match.arrayWith([Match.objectLike({ Action: 'execute-api:ManageConnections' })]),
    },
  });
  chat.hasResourceProperties('AWS::Logs::LogGroup', { LogGroupName: '/chat-room/chat', RetentionInDays: 14 });
});

test('the page is an Amplify app not tied to GitHub', () => {
  site.hasResourceProperties('AWS::Amplify::App', { Name: 'chat-room', Platform: 'WEB', Repository: Match.absent() });
  site.hasResourceProperties('AWS::Amplify::Branch', { BranchName: 'main', Stage: 'PRODUCTION', EnableAutoBuild: false });
});

test('only the master branch of the repository can use the deploy role', () => {
  deploy.hasResourceProperties('AWS::IAM::Role', {
    RoleName: 'chat-room-github-deploy',
    AssumeRolePolicyDocument: {
      Statement: [
        Match.objectLike({
          Condition: {
            StringEquals: {
              'token.actions.githubusercontent.com:aud': 'sts.amazonaws.com',
              'token.actions.githubusercontent.com:sub': 'repo:nikhil-amin/Chat-Room:ref:refs/heads/master',
            },
          },
        }),
      ],
    },
  });
});

test('settings: no domain by default, and a bad domain is refused', () => {
  assert.equal(loadConfig({}).siteDomain, '');
  assert.equal(loadConfig({ SITE_DOMAIN: 'none' }).siteDomain, '');
  assert.equal(loadConfig({}).region, 'ap-southeast-2');
  assert.throws(() => loadConfig({ SITE_DOMAIN: 'https://chat.example.com/' }), /SITE_DOMAIN/);
});
