import { CfnOutput, Stack, type StackProps } from 'aws-cdk-lib';
import { CfnApp, CfnBranch } from 'aws-cdk-lib/aws-amplify';
import type { Construct } from 'constructs';

/** The Amplify branch that serves the live site. */
export const SITE_BRANCH = 'main';

/**
 * The chat page on AWS Amplify Hosting. The app isn't connected to GitHub: deploy/deploy.sh
 * uploads the web folder with the chat's WebSocket address written into config.js, so the page
 * and the chat always go out together.
 */
export class SiteStack extends Stack {
  /** The site's amplifyapp.com address, like https://main.d1abc.amplifyapp.com */
  readonly defaultOrigin: string;

  constructor(scope: Construct, id: string, props?: StackProps) {
    super(scope, id, props);

    const app = new CfnApp(this, 'App', {
      name: 'chat-room',
      description: 'Chat-Room web page (static HTML, CSS and JavaScript)',
      platform: 'WEB',
    });

    new CfnBranch(this, 'Branch', {
      appId: app.attrAppId,
      branchName: SITE_BRANCH,
      stage: 'PRODUCTION',
      enableAutoBuild: false,
    });

    this.defaultOrigin = `https://${SITE_BRANCH}.${app.attrDefaultDomain}`;

    new CfnOutput(this, 'AppId', { value: app.attrAppId });
    new CfnOutput(this, 'SiteUrl', { description: "The site's amplifyapp.com address.", value: this.defaultOrigin });
  }
}
