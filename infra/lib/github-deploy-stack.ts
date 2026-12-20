import { CfnOutput, Duration, Stack, type StackProps } from 'aws-cdk-lib';
import {
  OpenIdConnectProvider,
  PolicyStatement,
  Role,
  WebIdentityPrincipal,
  type IOpenIdConnectProvider,
} from 'aws-cdk-lib/aws-iam';
import type { Construct } from 'constructs';
import type { DeployConfig } from './config.js';

export interface GitHubDeployStackProps extends StackProps {
  config: DeployConfig;
}

/**
 * Lets GitHub Actions deploy the page and the chat after a merge, without storing any AWS keys
 * in GitHub. GitHub proves which repository and branch is asking (OIDC), and AWS hands that
 * run short-lived credentials for this role only.
 */
export class GitHubDeployStack extends Stack {
  constructor(scope: Construct, id: string, props: GitHubDeployStackProps) {
    super(scope, id, props);
    const { config } = props;

    const issuer = 'token.actions.githubusercontent.com';
    const provider: IOpenIdConnectProvider = config.githubOidcProviderExists
      ? OpenIdConnectProvider.fromOpenIdConnectProviderArn(
          this,
          'GitHubProvider',
          `arn:${this.partition}:iam::${this.account}:oidc-provider/${issuer}`,
        )
      : new OpenIdConnectProvider(this, 'GitHubProvider', {
          url: `https://${issuer}`,
          clientIds: ['sts.amazonaws.com'],
        });

    const role = new Role(this, 'DeployRole', {
      roleName: 'chat-room-github-deploy',
      description: `GitHub Actions deploys of ${config.githubRepo} from ${config.githubBranch}`,
      maxSessionDuration: Duration.hours(1),
      assumedBy: new WebIdentityPrincipal(provider.openIdConnectProviderArn, {
        StringEquals: {
          [`${issuer}:aud`]: 'sts.amazonaws.com',
          [`${issuer}:sub`]: `repo:${config.githubRepo}:ref:refs/heads/${config.githubBranch}`,
        },
      }),
    });

    // `cdk deploy` does its work through the roles that `cdk bootstrap` made, so this role
    // only needs to be allowed to use those.
    role.addToPolicy(
      new PolicyStatement({
        actions: ['sts:AssumeRole'],
        resources: [`arn:${this.partition}:iam::${this.account}:role/cdk-*`],
      }),
    );
    // deploy.sh reads the stacks' outputs and uploads the page to Amplify.
    role.addToPolicy(
      new PolicyStatement({
        actions: ['cloudformation:DescribeStacks'],
        resources: [this.formatArn({ service: 'cloudformation', resource: 'stack', resourceName: 'ChatRoom-*' })],
      }),
    );
    role.addToPolicy(
      new PolicyStatement({
        actions: ['amplify:GetApp', 'amplify:CreateDeployment', 'amplify:StartDeployment', 'amplify:GetJob'],
        resources: [this.formatArn({ service: 'amplify', resource: 'apps', resourceName: '*' })],
      }),
    );

    new CfnOutput(this, 'DeployRoleArn', {
      description: 'Set this as the AWS_DEPLOY_ROLE_ARN variable in the GitHub repository.',
      value: role.roleArn,
    });
  }
}
