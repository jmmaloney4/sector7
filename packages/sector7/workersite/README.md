# WorkerSite

`WorkerSite` is a Pulumi `ComponentResource` for hosting static sites on Cloudflare Workers with R2 storage, optional Cloudflare Access protection, and custom-domain bindings. R2 asset uploads are available via the sibling `./r2` sub-path (ADR-014).

## Features

- R2-backed Worker serving static files with Cache API support
- Multiple domains via `WorkersCustomDomain`
- DNS managed automatically by Cloudflare custom-domain bindings
- Optional path-level Cloudflare Access policies
- Optional declarative R2 uploads via the sibling `./r2` sub-path during `pulumi up`
- Optional host redirects in the generated Worker script
- Optional custom Worker script with extra plain-text bindings
- Default Cloudflare Worker observability with configurable request/log sampling

## Prerequisites

1. Cloudflare account with a zone already managed by Cloudflare nameservers
2. Zone ID and account ID for the target site
3. A [Cloudflare API token](#cloudflare-api-token-permissions) with the required permissions
4. If you use `github-org` access, either:
   - Provide `githubOAuthConfig` to auto-create a GitHub Identity Provider, or
   - Provide `githubIdentityProviderId` to reference a pre-existing one
5. If you use `uploadAssets`, no additional dependencies are needed — S3 signing is implemented natively

## Usage

### Public site with redirect

```typescript
import { WorkerSite } from "@jmmaloney4/sector7/workersite";

const site = new WorkerSite("docs-site", {
  accountId: "your-cloudflare-account-id",
  zoneId: "your-cloudflare-zone-id",
  name: "docs-site",
  domains: ["docs.example.com", "www.docs.example.com"],
  r2Bucket: {
    bucketName: "docs-site-assets",
    create: true,
  },
  redirects: [
    {
      fromHost: "www.docs.example.com",
      toHost: "docs.example.com",
      statusCode: 301,
    },
  ],
});

export const workerName = site.workerName;
export const boundDomains = site.boundDomains;
```

### Public site with declarative uploads

```typescript
import { WorkerSite } from "@jmmaloney4/sector7/workersite";
import { uploadStaticAssets } from "@jmmaloney4/sector7/r2";

const site = new WorkerSite("docs-site", {
  accountId: "your-cloudflare-account-id",
  zoneId: "your-cloudflare-zone-id",
  name: "docs-site",
  domains: ["docs.example.com"],
  r2Bucket: {
    bucketName: "docs-site-assets",
    create: true,
  },
});

uploadStaticAssets("docs-site", {
  accountId: "your-cloudflare-account-id",
  // When r2Bucket.create is true, use site.bucket!.name.
  // When binding an existing bucket, pass the same bucketName string directly.
  bucketName: site.bucket!.name,
  basePath: "/absolute/path/to/dist",
  files: [
    { key: "index.html", contentType: "text/html; charset=utf-8" },
    { key: "styles.css", contentType: "text/css; charset=utf-8" },
  ],
  dependsOn: [site.worker],
}, { parent: site });
```

### Mixed public/private site with Cloudflare Access

Using `githubOAuthConfig` (auto-creates the GitHub Identity Provider):

```typescript
import { WorkerSite } from "@jmmaloney4/sector7/workersite";

const site = new WorkerSite("research-site", {
  accountId: "your-cloudflare-account-id",
  zoneId: "your-cloudflare-zone-id",
  name: "research-site",
  domains: ["research.example.com"],
  r2Bucket: {
    bucketName: "research-site-assets",
    create: true,
  },
  githubOAuthConfig: {
    clientId: "your-github-oauth-app-client-id",
    clientSecret: "your-github-oauth-app-client-secret",
  },
  githubOrganizations: ["your-org"],
  paths: [
    { pattern: "/public/*", access: "public" },
    { pattern: "/private/*", access: "github-org" },
  ],
});
```

Or using a pre-existing Identity Provider with `githubIdentityProviderId`:

```typescript
import { WorkerSite } from "@jmmaloney4/sector7/workersite";

const site = new WorkerSite("research-site", {
  accountId: "your-cloudflare-account-id",
  zoneId: "your-cloudflare-zone-id",
  name: "research-site",
  domains: ["research.example.com"],
  r2Bucket: {
    bucketName: "research-site-assets",
    create: true,
  },
  githubIdentityProviderId: "your-github-idp-id",
  githubOrganizations: ["your-org"],
  paths: [
    { pattern: "/public/*", access: "public" },
    { pattern: "/private/*", access: "github-org" },
  ],
});
```

`githubOAuthConfig` and `githubIdentityProviderId` are mutually exclusive.

### Custom Worker script

```typescript
import { WorkerSite } from "@jmmaloney4/sector7/workersite";

const site = new WorkerSite("custom-site", {
  accountId: "your-cloudflare-account-id",
  zoneId: "your-cloudflare-zone-id",
  name: "custom-site",
  domains: ["example.com", "www.example.com"],
  r2Bucket: {
    bucketName: "custom-site-assets",
  },
  workerScript: {
    content: builtWorkerSource,
    extraBindings: [
      { name: "APEX_DOMAIN", text: "example.com" },
      { name: "WWW_DOMAIN", text: "www.example.com" },
    ],
  },
});
```

When `workerScript` is provided, the generated script is skipped and `redirects` are ignored. `R2_BUCKET` and `CACHE_TTL_SECONDS` bindings are still injected automatically.

## Observability

`WorkerSite` enables Cloudflare Worker observability by default on the managed `cloudflare.WorkersScript`:

- request observability enabled
- request sampling defaulted to `0.1`
- Worker logs enabled
- invocation logs enabled
- Cloudflare log destination enabled
- log persistence enabled

You can override those defaults with `observability`:

```typescript
import * as pulumi from "@pulumi/pulumi";
import {
  WorkerSite,
  type WorkerObservabilityConfig,
} from "@jmmaloney4/sector7/workersite";

const config = new pulumi.Config();
const workerObservability =
  config.getObject<WorkerObservabilityConfig>("workerObservability") ?? undefined;

const site = new WorkerSite("docs-site", {
  accountId: "your-cloudflare-account-id",
  zoneId: "your-cloudflare-zone-id",
  name: "docs-site",
  domains: ["docs.example.com"],
  r2Bucket: {
    bucketName: "docs-site-assets",
  },
  observability: workerObservability,
});
```

Recommended stack config values:

```yaml
config:
  your-project:workerObservability:
    # Production baseline: 10% request and log sampling
    headSamplingRate: 0.1
    logs:
      headSamplingRate: 0.1
```

- Defaults you can omit: `enabled: true`, `logs.enabled: true`, `logs.invocationLogs: true`, `logs.destinations: ["cloudflare"]`, `logs.persist: true`
- Normal production baseline: keep sampling at `0.1`
- Incident response / active debugging: temporarily raise both sampling rates to `1.0`

After adding this config, `pulumi preview` should show an `observability` block on the `cloudflare:WorkersScript` resource.

## What the component creates

`WorkerSite` creates:

1. An optional `cloudflare.R2Bucket` when `r2Bucket.create` is `true`
2. A `cloudflare.WorkersScript`
3. One `cloudflare.WorkersCustomDomain` per hostname in `domains`
4. An optional `cloudflare.ZeroTrustAccessIdentityProvider` when `githubOAuthConfig` is provided
5. Zero or more `cloudflare.ZeroTrustAccessApplication` resources, one per `(domain, path)` combination when `paths` is provided

When using `uploadAssets` from the sibling `./r2` sub-path, an additional `cloudflare.AccountToken` and one `R2Object` per file are created.

## Access control model

- Omit `paths` for a fully public site
- Use `paths` with `access: "public"` or `access: "github-org"` to create Cloudflare Access applications
- When a path uses `github-org`, you must provide either `githubOAuthConfig` (auto-creates the IDP) or `githubIdentityProviderId` (references a pre-existing one)
- `githubOrganizations` is required when a path uses `github-org`

Cloudflare Access enforces authorization before requests reach the Worker. The Worker itself does not implement authentication.

## Asset uploads

R2 asset uploads are managed via `uploadAssets` or `uploadStaticAssets` from the sibling `./r2` sub-path, decoupled from `WorkerSite` (ADR-014). S3-compatible signing is implemented natively via `node:crypto` + `fetch` — no external SDK required (ADR-015).

```typescript
import { uploadAssets } from "@jmmaloney4/sector7/r2";

uploadAssets("my-site", {
  accountId: "your-account-id",
  bucketName: "my-site-assets",
  files: [
    { key: "index.html", filePath: "/dist/index.html", contentType: "text/html" },
  ],
  dependsOn: [site.worker],
}, { parent: site });
```

- Each file becomes a separate `R2Object` dynamic resource
- Change detection uses MD5/ETag comparison
- `uploadAssets` creates a scoped `AccountToken` for R2 object writes automatically
- The token scope is limited to the configured bucket
- No external dependencies — S3 signing uses `node:crypto` + `fetch` natively (ADR-015)

## Redirects

`redirects` injects host-based redirect logic into the generated Worker script before any cache lookup or R2 fetch. A common use case is `www -> apex`.

```typescript
redirects: [
  {
    fromHost: "www.example.com",
    toHost: "example.com",
    statusCode: 301,
  },
]
```

## DNS behavior

`WorkerSite` now uses `WorkersCustomDomain` and does not create explicit `cloudflare.Record` resources.

- `zoneId` is required
- Cloudflare manages the DNS record associated with each custom-domain binding
- This avoids the redundant-record `409 Conflict` problem tracked in issue `#113`
- Each custom domain states `enabled` and `previewsEnabled`. Under `@pulumi/cloudflare` 6.24 and later, a domain that leaves them unset shows an update on every preview, and no apply clears it.
- A custom domain is replaced delete-first. Its id is deterministic per hostname, so a create-before-delete replace would create the domain and then delete it.

## Configuration reference

### `WorkerSiteArgs`

| Field                         | Type                        | Required    | Description                                                                  |
| ----------------------------- | --------------------------- | ----------- | ---------------------------------------------------------------------------- |
| `accountId`                   | `string`                    | Yes         | Cloudflare account ID                                                        |
| `zoneId`                      | `string`                    | Yes         | Cloudflare zone ID required by `WorkersCustomDomain`                         |
| `name`                        | `string`                    | Yes         | Name for the Worker and related resources                                    |
| `domains`                     | `string[]`                  | Yes         | Hostnames to bind to the Worker                                              |
| `customDomainEnabled`         | `boolean`                   | No          | Whether each custom domain serves the Worker; defaults to `true`             |
| `customDomainPreviewsEnabled` | `boolean`                   | No          | Whether preview URLs answer on each custom domain; defaults to `false`       |
| `r2Bucket.bucketName`         | `string`                    | Yes         | R2 bucket name                                                               |
| `r2Bucket.create`             | `boolean`                   | No          | Create the bucket if it does not already exist                               |
| `r2Bucket.prefix`             | `string`                    | No          | Prefix prepended to generated-script object lookups                          |
| `githubIdentityProviderId`    | `string`                    | Conditional | Pre-existing GitHub IDP UUID; mutually exclusive with `githubOAuthConfig`    |
| `githubOAuthConfig`           | `GithubOAuthConfig`         | Conditional | Auto-create a GitHub IDP; mutually exclusive with `githubIdentityProviderId` |
| `githubOrganizations`         | `string[]`                  | Conditional | Required when a path uses `github-org`                                       |
| `paths`                       | `PathConfig[]`              | No          | Access-control rules; omit for fully public sites                            |
| `cacheTtlSeconds`             | `number`                    | No          | Cache TTL for generated Worker responses                                     |
| `redirects`                   | `RedirectRule[]`            | No          | Host redirects for the generated Worker                                      |
| `workerScript`                | `WorkerScriptConfig`        | No          | Custom Worker source and extra bindings                                      |
| `observability`               | `WorkerObservabilityConfig` | No          | Worker observability and log sampling settings                               |

### `GithubOAuthConfig`

| Field          | Type     | Required | Description                                                        |
| -------------- | -------- | -------- | ------------------------------------------------------------------ |
| `clientId`     | `string` | Yes      | GitHub OAuth App client ID                                         |
| `clientSecret` | `string` | Yes      | GitHub OAuth App client secret (use Pulumi secrets)                |
| `name`         | `string` | No       | Display name for the Identity Provider in Cloudflare Zero Trust UI |

When provided, WorkerSite auto-creates a `cloudflare.ZeroTrustAccessIdentityProvider` of type `github` and uses its ID for all Access applications that require `github-org` authentication. This is mutually exclusive with `githubIdentityProviderId`.

You must create a GitHub OAuth App at https://github.com/settings/developers with the callback URL set to `https://<your-team-name>.cloudflareaccess.com/cdn-cgi/access/callback`.

### `PathConfig`

| Field     | Type                       | Required | Description                    |
| --------- | -------------------------- | -------- | ------------------------------ |
| `pattern` | `string`                   | Yes      | Path pattern such as `/blog/*` |
| `access`  | `"public" \| "github-org"` | Yes      | Access mode for the path       |

### R2 upload config (via `./r2`)

See [Asset uploads](#asset-uploads) for usage. Available from `@jmmaloney4/sector7/r2`.

| Helper               | File type           | Description                                                                                          |
| -------------------- | ------------------- | ---------------------------------------------------------------------------------------------------- |
| `uploadAssets`       | `AssetFile[]`       | Upload files with explicit absolute `filePath`s                                                      |
| `uploadStaticAssets` | `StaticAssetFile[]` | Upload files from a common `basePath` directory; accepts either `key` or existing `name` descriptors |

### `WorkerScriptConfig`

| Field           | Type               | Required | Description                      |
| --------------- | ------------------ | -------- | -------------------------------- |
| `content`       | `Input<string>`    | Yes      | Pre-built Worker source          |
| `extraBindings` | `{ name, text }[]` | No       | Additional `plain_text` bindings |

### `WorkerObservabilityConfig`

| Field                   | Type       | Required | Description                                       |
| ----------------------- | ---------- | -------- | ------------------------------------------------- |
| `enabled`               | `boolean`  | No       | Enables Worker observability                      |
| `headSamplingRate`      | `number`   | No       | Request sampling rate; defaults to `0.1`          |
| `logs.enabled`          | `boolean`  | No       | Enables Worker logs                               |
| `logs.headSamplingRate` | `number`   | No       | Log sampling rate; defaults to `headSamplingRate` |
| `logs.invocationLogs`   | `boolean`  | No       | Enables invocation logs                           |
| `logs.destinations`     | `string[]` | No       | Log destinations; defaults to `["cloudflare"]`    |
| `logs.persist`          | `boolean`  | No       | Persists logs in Cloudflare                       |

## Cloudflare API token permissions

WorkerSite creates the following Cloudflare resources, and the API token must have permissions for all of them:

| Resource created by WorkerSite                                                 | Required token permission (Account) |
| ------------------------------------------------------------------------------ | ----------------------------------- |
| `cloudflare.R2Bucket` (when `r2Bucket.create` is true)                         | R2: Edit                            |
| `cloudflare.WorkersScript`                                                     | Workers Scripts: Edit               |
| `cloudflare.WorkersCustomDomain`                                               | Workers Routes: Edit                |
| `cloudflare.ZeroTrustAccessIdentityProvider` (when `githubOAuthConfig` is set) | Access: Identity Providers: Edit    |
| `cloudflare.ZeroTrustAccessApplication` (when `paths` is set)                  | Access: Apps and Policies: Edit     |

When using `uploadAssets` from the sibling `./r2` sub-path:

| Resource created by uploadAssets | Required token permission (Account) |
| -------------------------------- | ----------------------------------- |
| `cloudflare.AccountToken`        | Account Settings: Read              |

**Zone-level:**

| Required token permission (Zone) |
| -------------------------------- |
| Workers Routes: Edit             |

### Minimum token configuration

Create a **Custom Token** in the Cloudflare dashboard (My Profile > API Tokens > Create Token) with:

Account-level permissions (scoped to the target account):

- Workers Scripts: Edit
- Workers Routes: Edit
- R2: Edit
- Access: Apps and Policies: Edit
- Access: Identity Providers: Edit
- Account Settings: Read

Zone-level permissions (scoped to the target zone):

- Workers Routes: Edit

If you do not use `paths` (fully public site), you can omit the Access permissions. Account Settings: Read is only needed when using `uploadAssets` from the sibling `./r2` sub-path.

## Troubleshooting

### Assets return 404

- Verify the uploaded key matches the URL path the Worker will request
- Remember directory index handling: `/docs/` maps to `docs/index.html`
- If using `r2Bucket.prefix`, verify the generated Worker should be looking under that prefix

### Access does not prompt for login

- Verify the GitHub Identity Provider exists in Cloudflare Access
- Ensure at least one configured `paths` entry uses `github-org`
- Confirm the requested URL matches the configured hostname and path pattern

### Cache behavior looks wrong

- Cache behavior only applies on custom domains, not `*.workers.dev`
- Check the `X-Cache-Status` response header from the generated Worker
- The first request after deploy is normally a MISS

### Cloudflare Error 1101: Worker threw exception

1. Temporarily raise `observability.headSamplingRate` and `observability.logs.headSamplingRate` to `1.0`
2. Run `pulumi preview` or `pulumi up` and confirm the `WorkersScript` `observability` settings changed as expected
3. Reproduce the failing request and inspect Worker invocation logs in Cloudflare
4. Fix the exception, redeploy, and then return sampling to the normal `0.1` production baseline

### Domain binding fails

- Verify `zoneId` matches the zone that owns the hostname
- Ensure the zone is actually managed by Cloudflare
- Do not create a duplicate explicit DNS record for the same custom domain

## Related documentation

- `docs/internal/designs/005-cloudflare-workersite.md`
- `docs/internal/designs/011-workersite-extensions.md`
- Cloudflare Workers: https://developers.cloudflare.com/workers/
- Cloudflare R2: https://developers.cloudflare.com/r2/
- Cloudflare custom domains: https://developers.cloudflare.com/workers/platform/triggers/custom-domains/

## License

MPL-2.0
