/**
 * Settings for the AWS setup. deploy/setup.sh and deploy/deploy.sh pass them in from
 * deploy/settings.env, and the Deploy workflow from the repository's variables.
 */
export interface DeployConfig {
  /** AWS Region for everything. New AWS accounts from India are given Asia Pacific (Sydney). */
  region: string;
  /** The site's own address, like chat.example.com. Empty means only the amplifyapp.com address. */
  siteDomain: string;
  /** GitHub repository allowed to deploy, as owner/name. */
  githubRepo: string;
  /** The branch whose merges are deployed. */
  githubBranch: string;
  /** Set to "true" when the AWS account already has GitHub's sign-in provider (OIDC). */
  githubOidcProviderExists: boolean;
}

export function loadConfig(env: NodeJS.ProcessEnv = process.env): DeployConfig {
  let siteDomain = (env.SITE_DOMAIN ?? '').trim().toLowerCase();
  if (siteDomain === 'none') siteDomain = '';
  if (siteDomain && !/^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$/.test(siteDomain)) {
    throw new Error(`SITE_DOMAIN is "${siteDomain}". Use a name like chat.example.com, with no https:// or path.`);
  }
  return {
    region: env.AWS_REGION || env.CDK_DEFAULT_REGION || 'ap-southeast-2',
    siteDomain,
    githubRepo: env.GITHUB_REPO || 'nikhil-amin/Chat-Room',
    githubBranch: env.GITHUB_BRANCH || 'master',
    githubOidcProviderExists: env.GITHUB_OIDC_PROVIDER_EXISTS === 'true',
  };
}
