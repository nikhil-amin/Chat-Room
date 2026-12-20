#!/usr/bin/env node
import { App, Tags } from 'aws-cdk-lib';
import { ChatStack } from '../lib/chat-stack.js';
import { loadConfig } from '../lib/config.js';
import { GitHubDeployStack } from '../lib/github-deploy-stack.js';
import { SiteStack } from '../lib/site-stack.js';

const app = new App();
const config = loadConfig();
const env = { account: process.env.CDK_DEFAULT_ACCOUNT, region: config.region };

const site = new SiteStack(app, 'ChatRoom-Site', { env });
new ChatStack(app, 'ChatRoom-Chat', { env, config, siteOrigins: [site.defaultOrigin] });
new GitHubDeployStack(app, 'ChatRoom-GitHubDeploy', { env, config });

Tags.of(app).add('app', 'chat-room');
