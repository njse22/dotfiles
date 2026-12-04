---
name: n8n-workflows
description: "Use when building, debugging or self-hosting n8n workflows — triggers and webhooks, expressions and item lists, credentials, Code node (JavaScript or native Python), error workflows and retries, sub-workflows, AI Agent nodes with $fromAI(), JSON export and source control, and queue mode with Redis workers for scale on n8n 2.x."
license: MIT
---

# n8n Workflows

Design n8n workflows that are readable, fail loudly, keep secrets in credentials, and scale from one Docker container to queue mode. Targets n8n 2.x; flag anything that only applies to 1.x.

## When to Use This Skill
- Building an automation in n8n (webhook → transform → API calls → notify)
- Writing expressions or Code node logic that handles multiple items correctly
- Adding error workflows, retries and alerting to production workflows
- Self-hosting n8n with Docker, Postgres, a reverse proxy, or queue mode workers
- Wiring an AI Agent with tools, memory and a chat trigger
- Exporting, importing or versioning workflows across environments

For generic webhook security (HMAC, idempotency, retries on the sender side) see `webhook-patterns`; for agent tool-calling through a managed auth layer instead of n8n see `composio-tools`.

## Hosting decision

| Option | Choose when | Watch out for |
|---|---|---|
| n8n Cloud | You want zero ops and standard nodes | Code node: only `crypto` and `moment` in JS, no Python imports |
| Self-host, single instance (Docker) | Low/medium volume, need custom npm or Python modules | Back up the `/home/node/.n8n` volume — it holds the encryption key |
| Self-host, queue mode | Many concurrent executions or long jobs | Requires Postgres + Redis; same `N8N_ENCRYPTION_KEY` everywhere |

Never use SQLite with queue mode, and note MySQL/MariaDB are no longer supported as the n8n database in 2.x — use Postgres.

## Workflow
1. Start with the trigger: Webhook, Schedule, app trigger, Chat Trigger, or Execute Workflow Trigger (sub-workflows). The old Start node is gone in 2.x — use Manual Trigger for ad-hoc runs.
2. Remember the data model: every node receives and emits an **array of items**, each `{ json: {...}, binary?: {...} }`. Most nodes run once per item automatically; don't loop manually unless you need batching (use Loop Over Items for rate-limited APIs).
3. Use expressions for field mapping: `{{ $json.email }}` (current item), `{{ $('Webhook').item.json.body.orderId }}` (paired item from an earlier node), `{{ $now.toISO() }}` (Luxon). Prefer the Edit Fields (Set) node over Code for simple reshaping.
4. Put every secret in a **credential**, never in node parameters, expressions or Code. In 2.x, `N8N_BLOCK_ENV_ACCESS_IN_NODE` defaults to `true`, so Code nodes cannot read environment variables.
5. Test with the Webhook node's **test URL** ("Listen for test event"), then **Publish** the workflow — in 2.x saving no longer makes changes live; the production URL is only registered once published.
6. Set an error workflow (Workflow Settings → Error workflow) before going live, and configure per-node retry/On Error settings (below).
7. Export to JSON and commit it (see Version control).

## Code node
Modes: **Run Once for All Items** (default) and **Run Once for Each Item**. Return items in the n8n shape.

```js
// Run Once for All Items — normalise and drop invalid rows
const out = [];
for (const item of $input.all()) {
  const { email, plan } = item.json;
  if (!email) continue;
  out.push({ json: { email: email.trim().toLowerCase(), plan: plan ?? 'free' } });
}
return out;
```

```python
# Python (native, task runners) — bracket access only, no dot notation
out = []
for item in _items:
    email = item["json"].get("email")
    if email:
        out.append({"json": {"email": email.strip().lower()}})
return out
```

- The Code node cannot make HTTP requests or touch the file system — use the HTTP Request and Read/Write Files from Disk nodes.
- 2.x runs all Code on task runners. Pyodide Python is removed; native Python needs the separate `n8nio/runners` image in external mode, and `_input` / dot access no longer exist. `$evaluateExpression()` no longer works inside Code.
- External npm modules (self-hosted only) must be explicitly allowed; Cloud allows only `crypto` and `moment`.

## Errors, retries and sub-workflows
- **Node settings → Retry On Fail** for flaky APIs; **On Error** = Stop Workflow (default), Continue, or **Continue (using error output)** to route failures to a branch.
- **Error workflow**: a separate workflow starting with **Error Trigger**; it receives `execution.id`, `execution.url`, `execution.error.message`, `execution.lastNodeExecuted`, and `workflow.name`. Send these to Slack/email. One error workflow can serve many workflows.
- Use **Stop and Error** to fail deliberately on business-rule violations so the error workflow fires.
- **Sub-workflows**: Execute Workflow node in the parent, Execute Workflow Trigger ("When Executed by Another Workflow") in the child, with typed inputs ("Define using fields below"). The child's last node output returns to the parent. In 2.x, if the child waits (Wait > 65s, form, human-in-the-loop), the parent receives the child's final output.

## Webhooks
- Respond modes: Immediately, When Last Node Finishes, Using 'Respond to Webhook' node, or Streaming (AI Agent).
- Authenticate the Webhook node (Header auth, Basic, or JWT) or verify the sender's HMAC signature in the first nodes; never leave a production webhook open.
- Default max payload is 16 MB (`N8N_PAYLOAD_SIZE_MAX` on self-host).
- Behind a reverse proxy set `N8N_WEBHOOK_URL=https://n8n.example.com/` (replaces deprecated `WEBHOOK_URL`) and `N8N_PROXY_HOPS=1`, and forward `X-Forwarded-For/Host/Proto`.

## AI Agent nodes
Connect an **AI Agent** to a chat model sub-node, optional memory sub-node, and tool sub-nodes; trigger with **Chat Trigger** or a webhook. In tool parameters, let the model fill values with `{{ $fromAI('customerId', 'The customer ID to look up', 'string') }}` — `$fromAI()` only works in tools attached to the AI Agent. Wrap risky actions (refunds, deletes) in a sub-workflow tool that validates input.

## Self-hosting and queue mode
```bash
# Shared by main, workers and webhook processors
export DB_TYPE=postgresdb DB_POSTGRESDB_HOST=db DB_POSTGRESDB_DATABASE=n8n \
       DB_POSTGRESDB_USER=n8n DB_POSTGRESDB_PASSWORD="$PG_PASSWORD"
export N8N_ENCRYPTION_KEY="$N8N_ENCRYPTION_KEY"   # identical everywhere
export EXECUTIONS_MODE=queue QUEUE_BULL_REDIS_HOST=redis QUEUE_BULL_REDIS_PORT=6379

n8n start                      # main: UI, triggers, enqueues executions
n8n worker --concurrency=10    # scale horizontally
n8n webhook                    # optional dedicated webhook processors
```
- Queue mode does not support filesystem binary data; use S3 external storage (`N8N_DEFAULT_BINARY_DATA_MODE`).
- Pin the image version (e.g. `n8nio/n8n:2.x.y`); release tags are now `stable` / `beta`.
- `ExecuteCommand` and `LocalFileTrigger` are disabled by default in 2.x (re-enable via `NODES_EXCLUDE` only if you must).

## Version control
```bash
n8n export:workflow --backup --output=backups/workflows/   # one pretty file per workflow
n8n export:credentials --backup --output=backups/creds/     # encrypted; needs same key to import
n8n import:workflow --separate --input=backups/workflows/
```
Never commit `--decrypted` credential exports. Git-based Source Control with environments (branches) is a Business/Enterprise feature.

## Rules
- Keep one responsibility per workflow; extract reusable steps into sub-workflows.
- Name nodes descriptively — expressions reference them by name (`$('Fetch Order')`), so renames matter.
- Secrets live in credentials only; back up `N8N_ENCRYPTION_KEY` or every credential becomes unreadable.
- Every production workflow has an error workflow and authenticated triggers.
- Pin versions and read the release notes before upgrading across majors.

## Common Mistakes
- **Webhook works in the editor but not in production** → the workflow isn't published, or you're calling the `/webhook-test/` URL.
- **Expression returns data from the wrong row** → use `$('Node').item` (paired item) rather than `.first()` inside per-item logic.
- **Code node returns `undefined` / wrong shape** → return an array of `{ json }` objects.
- **Workers can't decrypt credentials** → `N8N_ENCRYPTION_KEY` differs between main and workers.
- **Webhook URLs show `localhost:5678`** → set `N8N_WEBHOOK_URL` behind the proxy.
- **Python Code node broke after upgrading to 2.x** → switch to native syntax and deploy `n8nio/runners`.

## Verify
- Run the workflow with test data and inspect each node's input/output item counts in the execution view.
- `curl -X POST "https://n8n.example.com/webhook/<path>" -H "X-Api-Key: $KEY" -H "Content-Type: application/json" -d '{"test":true}'` returns the expected response after publishing (header name = whatever your Header Auth credential defines).
- Force a failure (bad credential or Stop and Error) and confirm the error workflow alert arrives with the execution URL.
- In queue mode, check the worker logs pick up jobs and the Executions list shows them finished.
