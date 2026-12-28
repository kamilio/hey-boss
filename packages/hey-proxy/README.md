# hey-proxy

Use one local endpoint for OpenAI, Gemini, and your Claude subscription. hey-proxy forwards OpenAI requests, translates Responses API requests for Gemini, and lets you change models through simple overwrite rules. It runs as a Rust binary and includes a traffic and spend dashboard.

## Install and start

Build or install from the `hey-boss` workspace (or via `hey-boss upgrade`):

```sh
cargo install --path packages/hey-proxy --locked
hey-proxy --init
```

Configuration, credentials and state live in `~/.hey-boss/proxy/`.
`hey-proxy --help` shows the full default config path. Config files use YAML,
which supports commented settings, for example
`# proxy_url: socks5h://127.0.0.1:18083`.

This creates `~/.hey-boss/proxy/config.yaml` if it is missing:

```yaml
listen: 127.0.0.1:8080
providers:
  openai:
    api_keys: {}
aliases: []
fallbacks: {}
```

Normal startup also creates this file if needed. Existing proxy configs are preserved. The initial config has no credentials, model overwrites, or remote hosts. Configure a provider below, then start:

```sh
hey-proxy
```

Point your client's base URL at **`http://127.0.0.1:8080/v1`**. Open **`http://127.0.0.1:8080/`** (or **`/logs`**) for RPM and estimated spend. The API overview and client setup are at **`http://127.0.0.1:8080/apis`**.

The overview lists API routes, copyable client base URLs, and model names from your configured aliases, reasoning routes, and fallbacks. It respects API-specific overwrite rules and separates native Gemini model names from Responses model names. It never fetches an upstream model catalog. Click **Refresh config** after editing your config. Host mode uses the same access-key login as the dashboard; client relays show that model configuration belongs to their host.

Multiple subscriptions and API connections use [named provider accounts](docs/named-accounts.md), with independent credentials, shared subscription identity, and explicit session binding. The API setup page shows account readiness and limits.

**Installing or running hey-proxy never changes your Codex configuration.** Codex setup is a separate, optional command.

## Verify proxy routing

Send exactly `hello-hey-proxy` as the entire latest user message to receive `hello-dude`. Send `hello-hey-proxy-model` to see the requested model, configured destination, API path, matched rule, reasoning override, upstream endpoint, and credential alias. Credential values are never included. Both probes reply locally with zero token usage and an `x-hey-proxy-probe: true` response header.

For example, a `gpt-6-astra` alias targeting `ultima-alpha` reports `Route: gpt-6-astra -> openai/ultima-alpha`. Fallbacks are labeled as configured candidates, not attempted routes. Client relays report their next host; the final model is resolved by that host.

Matching is exact and case-sensitive: whitespace, extra text, attachments, multiple content blocks, and tool results do not trigger probes. Earlier history and system instructions are allowed. HTTP JSON and SSE are supported on Responses, Chat Completions, Messages (including custom adapters), and native Gemini generation endpoints. Authentication still applies. WebSockets are forwarded normally. Synthetic Responses IDs are local; include history instead of referencing them through `previous_response_id` later.

Responses, Chat Completions, and custom Messages check the JSON already parsed by their handlers; ordinary requests get no extra body buffering or history parse. Native pass-through endpoints use bounded inspection (64 MiB), forwarding larger bodies normally.

## Connect your Claude subscription

Add `"claude": {}` under `providers` in your proxy config, then run `hey-proxy claude-login` and start the proxy. hey-proxy owns the OAuth tokens and refreshes them automatically; Claude Code needs only these overrides:

```sh
ANTHROPIC_BASE_URL=http://127.0.0.1:8080 \
ANTHROPIC_AUTH_TOKEN=hey-proxy \
claude
```

Open **http://127.0.0.1:8080/apis** for session/weekly subscription limits, reset times, usage freshness, and provider-reported extra spend. The native `/v1/messages` route preserves Claude requests and streaming responses. [Setup, credential ownership, and research sources](docs/claude-subscription.md).

## Connect your Codex subscription and recommend a provider

Sign in with your ChatGPT / Codex subscription (never modifies `~/.codex/auth.json` or proxy model routing):

```sh
hey-proxy codex-login                   # Browser OAuth PKCE login (localhost:1455/1457)
hey-proxy codex-login --device-code     # Headless device-code login
hey-proxy codex-login --import-codex-home # Import existing ~/.codex/auth.json into encrypted store
```

## Limit subscription spending

`hey-proxy limits` shows the current policy. Changes persist in the config and reload on the local proxy. Run `hey-proxy rollout` to sync other hosts.

```sh
hey-proxy limits --cap '*' --disable daybreak
hey-proxy limits --cap gpt-6-astra,claude-opus-5-5
hey-proxy limits --enable daybreak
hey-proxy limits --uncap
```

`subscription_only: '*'` stops every model served by a Claude or Codex subscription once its included quota is used up. API-key routes are never capped; use the kill switch for those. A list such as `subscription_only: [gpt-6-astra]` replaces the wildcard. Unknown names still match literally and trigger a startup or reload warning through Hey Boss.

The proxy checks the selected subscription's cached usage before sending inference. Exhaustion returns 429 with the reset time and does not fall back to a paid route. Missing readings do not block. Concurrent requests and delayed readings can still incur charges. Disable extra usage at the provider for a billing guarantee.

`disabled_providers: [daybreak]` blocks named routes and pinned requests with 403 independently of the cap. Both settings default to empty and stay in effect until changed.

## Check remaining subscription usage and smart recommendation

```sh
hey-proxy recommend                     # Smart recommendation: earliest expiring quota (codex or claude)
hey-proxy recommend -q                  # Print only the recommended provider ID (codex or claude)
hey-proxy recommend --json              # Full candidate rankings, reset countdowns, and reason code
hey-proxy usage --recommend             # Equivalent flag on the usage subcommand
hey-proxy usage --provider codex        # Codex/default: quota left and extra spend/credits
hey-proxy usage --provider claude       # Claude/default: quota left and extra spend
hey-proxy usage --json                  # Versioned, machine-readable reading
hey-proxy usage --accounts              # Configured provider/account aliases
```

For worker assignments, use the versioned [named-model recommendation API](docs/routes.md#worker-recommendations) and `Client::recommend_workers`. It follows a separate ordered candidate list, filters machine runtimes, and returns only fresh verified included subscription capacity. Paid overage, credits, stale readings, and unknown applicable limits never establish eligibility.

The legacy provider-only recommender evaluates both `codex` and `claude` subscription quotas without altering proxy model routing:
- If a provider is completely out of quota (`0%` remaining on either its 5-hour session or 7-day weekly window), it is skipped so you only use an available provider.
- When both providers have remaining quota, it recommends whichever provider's active quota window is **expiring earliest** (use-it-before-reset), breaking ties by higher effective remaining headroom.

The CLI queries the running proxy at the address in `--config` (falling back to local in-process evaluation when the daemon is not running). Host mode reads its local proxy access key; client mode queries its connected host through the local relay. To query another proxy, use `--base-url https://your-proxy` and set `HEY_PROXY_TOKEN` to that proxy's access key. The `/v1` client base URL is also accepted. Subscription OAuth tokens stay on the proxy host.

Remaining percentages and reset times are account-wide, including usage outside this proxy. Extra spend shows the provider-reported monthly amount, cap, remaining budget, and amount above that cap. It is separate from the dashboard's estimated API-equivalent spend. Unknown values remain unknown; cached and stale readings retain their timestamps. CLI exit status is nonzero when the reading is stale, disabled, or unavailable; `--json` still prints that reading when the server returns one.

The menu bar quota panel lists available reset grants with expiry dates and asks before spending one. It checks usage every minute and notifies once when a limit reaches 100% in a reset period, respecting notification quiet hours. Reset grants are also included in `usage --json`; spend a selected grant with `usage --provider claude --account default --reset GRANT_ID --confirm-reset`. Reset requests are never retried automatically; refresh usage after an uncertain result. Claude usage and reset calls identify as the Claude Code CLI to receive eligible grants.

The Rust SDK is available as `hey_proxy::usage::Client`, with typed provider/account readings and `accounts()`, `usage(provider, account)`, and `recommend()` methods. [CLI, SDK, and API details](docs/claude-subscription.md#cli-and-rust-sdk).

## Connect Amazon Bedrock

Add the provider to the config on the machine that owns the AWS identity:

```yaml
providers:
  bedrock:
    region: YOUR_AWS_REGION
```

The provider signs requests using the AWS credential chain. Grant the identity Bedrock profile listing and inference permissions. Use `/bedrock/v1` as the OpenAI base URL for Responses or `/bedrock` as the Anthropic base URL for Messages. Both support streaming. Ordinary endpoints, worker recommendations and fallback routes never select Bedrock.

`GET /bedrock/v1/models` returns the active OpenAI and Anthropic system inference profiles in the configured region. Use an entry’s exact `id` as the model; `foundation_models` lists its underlying models. The catalog refreshes in the background every six hours and retains its last successful result beside the config in `*.bedrock-models.json`. An empty cache returns 503 until the first refresh succeeds. Inference does not wait for discovery.

To use an existing remote proxy over SSH, forward a private local Unix socket to its loopback listener and set `providers.bedrock.relay_socket` to the socket’s absolute path instead of setting `region`. AWS credentials stay on the remote host. For managed rollout, set `ssh_hosts[].bedrock` on each host that should offer the provider.

Run `hey-proxy bedrock-tunnel HOST` under a restarting service manager for a configured standalone SSH host with Bedrock enabled. It forwards the configured relay socket and checks a fresh HTTP connection through it every five seconds. If forwarding stops responding for twenty seconds, it terminates SSH and its helpers so the service manager reconnects. SSH keepalives alone cannot detect every broken forward. The check sends no inference requests and never retries dictation or tool calls.

## Connect OpenAI

Set your API key in the shell where you will run the proxy:

```sh
export OPENAI_API_KEY="your-api-key"
```

Add this provider to your proxy config:

```json
"providers": {
  "openai": {
    "api_keys": {
      "default": "sh://printf '%s' \"$OPENAI_API_KEY\""
    }
  }
}
```

The key is read from the process environment and cached in memory. If you run the proxy as a service, provide the environment variable to that service. You can also use a literal API key or a [1Password reference](#credentials).

Unprefixed model names go to OpenAI by default. Try a request:

```sh
curl http://127.0.0.1:8080/v1/responses \
  -H 'Content-Type: application/json' \
  -d '{"model":"gpt-4.1","input":"Say hello in one sentence."}'
```

The proxy supplies the upstream credential. A client that requires a local API key can use a placeholder in the default loopback-only mode.

## Connect Poe with an explicit model list

Merge this account into your proxy config:

```yaml
account_schema_version: 1
accounts:
  poe:
    implementation: openai
    auth: api
    endpoint: https://api.poe.com
    credential: 'sh://PATH=$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:$PATH hey-boss secrets get poe/api-key --stdout'
    models:
      - Gemini-4-Neon
      - Kimi-K3.1-Pro
```

Request `poe/Gemini-4-Neon` or `poe/Kimi-K3.1-Pro` through `/v1/chat/completions`.
Only listed IDs can reach this account, including through explicit routes and pinned
connections. The prefix is removed before forwarding. No upstream model catalog is
queried. Each host must have access to the secret through its own Hey Boss identity.

For services without Keychain access, export the key on each host with
`hey-boss secrets get poe/api-key --file ~/.hey-boss/proxy/poe-api-key` and use
`credential: 'sh://cat "$HOME/.hey-boss/proxy/poe-api-key"'`. The export is owner-only;
repeat it when rotating the key.

Add another ID to `models`, then run `hey-proxy configure-pi`. Pi gets exactly those
Poe models with Chat Completions selected. Other configured Pi providers and models are removed.
Removing an ID also removes it from Pi on the next setup. Proxy routing reloads
automatically. Context and compaction limits use the existing `model_registry`.

The same pattern works for other OpenAI-compatible accounts. `api_shape` defaults
to `chat_completions`; set it to `responses` for a Responses account. An omitted
`models` field preserves unrestricted explicit account routing; `models: []`
disables inference for that account.

## Set up model overwrites

Overwrites live in the `aliases` list. Each rule matches an incoming model name exactly:

```json
"aliases": [
  {"from": "coding", "to": "gpt-4.1"},
  {"from": "fast", "to": "gpt-4.1-mini"},
  {"from": "google", "to": "gemini/gemini-2.5-pro"}
]
```

Your client can now request `coding`, `fast`, or `google`. Configure Gemini before using the last rule. Other model names keep their normal routing. Alias rules apply once; a destination is not recursively resolved through another alias.

To select a destination based on the incoming reasoning effort:

```json
"aliases": [
  {
    "from": "reasoning",
    "to": "gpt-5",
    "reasoning_routes": {
      "low": {"to": "gpt-5-mini"}
    }
  },
  {"from": "careful", "to": "gpt-5", "reasoning": "high"}
]
```

`reasoning` uses `gpt-5-mini` for low-effort requests and `gpt-5` otherwise. `careful` always sends high reasoning effort. Use models that support the reasoning options you select.

Restrict a rule to an API shape with `"api_shape": "responses"`, `"chat_completions"`, or `"completions"`. Omit the field to keep applying it everywhere. Separate rules can share a `from` name when their shapes differ; overlapping rules are rejected.

```json
{"from": "coding", "to": "responses-model", "api_shape": "responses"}
```

For a chat-only client using a Responses model or Gemini, set its base URL to **`http://127.0.0.1:8080/v1/custom`**. The [custom Chat Completions adapter](docs/custom-chat-completions.md) supports streaming, tools, and OpenRouter-style reasoning replay.

Model routing and credential changes apply to new requests without restarting. Invalid edits leave the last valid config active. See the complete [overwrite example](examples/overwrites.config.yaml).

## Custom Messages / Claude Code

Use `http://127.0.0.1:8080/custom` as the Anthropic SDK or Claude Code base URL. Its `/v1/messages` call reaches the custom Messages shim. Gemini requests and replies translate directly to/from native Gemini, including SSE, tools, signed history, and token counting for compaction. [Setup and compatibility details](docs/custom-messages.md).

## Set up Gemini

Choose either a Gemini API key or Google Cloud Application Default Credentials (ADC). After setup, send Responses requests with a `gemini/` model prefix:

```sh
curl http://127.0.0.1:8080/v1/responses \
  -H 'Content-Type: application/json' \
  -d '{"model":"gemini/gemini-2.5-pro","input":"Write a Python function that sorts a list."}'
```

### Gemini API key

Create a key in [Google AI Studio](https://aistudio.google.com/apikey) and make it available to the proxy:

```sh
export GEMINI_API_KEY="your-api-key"
```

Add `gemini` beside `openai` in `providers`:

```json
"gemini": {
  "auth": "api_key",
  "api_key": "sh://printf '%s' \"$GEMINI_API_KEY\""
}
```

The default Gemini endpoint is Google's Generative Language API. See the complete [API-key example](examples/gemini-api-key.config.yaml).

### Google Cloud / Vertex AI with ADC

Use ADC to connect with your Google Cloud identity instead of managing an API key.

1. Install the [Google Cloud CLI](https://cloud.google.com/sdk/docs/install).
2. Choose a Google Cloud project with billing and Vertex AI access. Your identity needs permission to use Vertex AI, such as the Vertex AI User role.
3. Enable the API and create local ADC credentials:

   ```sh
   gcloud services enable aiplatform.googleapis.com --project YOUR_PROJECT_ID
   gcloud auth application-default login
   gcloud auth application-default set-quota-project YOUR_PROJECT_ID
   ```

4. Add this provider, replacing `YOUR_PROJECT_ID`:

   ```json
   "gemini": {
     "auth": "adc",
     "upstream_url": "https://aiplatform.googleapis.com/v1/projects/YOUR_PROJECT_ID/locations/global/publishers/google"
   }
   ```

5. Check that the proxy can obtain credentials:

   ```sh
   hey-proxy check-credentials
   ```

ADC discovers, caches, and refreshes credentials directly through Google’s OAuth and metadata endpoints. No `api_key` field or per-request `gcloud` command is needed. In a cloud environment, ADC can use the attached service identity. See [Google's ADC setup guide](https://cloud.google.com/docs/authentication/provide-credentials-adc) and the complete [Vertex AI example](examples/gemini-adc.config.yaml).

### Use Gemini's native API

You can also send Gemini requests directly through the proxy:

```sh
curl http://127.0.0.1:8080/v1beta/models/gemini-2.5-pro:generateContent \
  -H 'Content-Type: application/json' \
  -d '{"contents":[{"role":"user","parts":[{"text":"Say hello."}]}]}'
```

The proxy uses your configured Gemini endpoint and credentials. Native requests retain the Gemini wire format; `/v1/responses` requests use the Responses conversion.

## Configure Codex — optional

After the proxy is running, explicitly connect Codex:

```sh
hey-proxy configure-codex --base-url http://127.0.0.1:8080/v1
codex
```

This command updates Codex's user configuration to select hey-proxy and use automatic approval review (`approval_policy = "on-request"`, `approvals_reviewer = "auto_review"`). It also turns off Codex's direct usage reporting (`analytics.enabled = false`, `otel.metrics_exporter = "none"`). It applies these settings to the selected profile too, so new sessions use automatic review. It backs up changed existing files and preserves sandbox permissions and unrelated settings. Use `--model coding` to select an overwrite, or `--codex-home /path/to/codex-home` to choose which installation to configure.

To create a separate Gemini profile while keeping Codex's default provider:

```sh
hey-proxy configure-gemini \
  --base-url http://127.0.0.1:8080/v1 \
  --model gemini/gemini-2.5-pro
codex --profile gemini
```

This writes `gemini.config.toml` in Codex's configuration directory. It uses Responses over HTTP, disables request compression, and enables client retries. Re-running it updates that profile. See the [Codex configuration reference](https://learn.chatgpt.com/docs/config-file/config-reference).

Normal startup, `--init`, and credential checks do not create or modify Codex files. Remote rollout applies these same Codex settings after verifying the proxy.

## Configure Gemini CLI — optional

Install [Gemini CLI](https://github.com/google-gemini/gemini-cli), then connect it to your configured Gemini provider:

```sh
npm install -g @google/gemini-cli
hey-proxy configure-gemini-cli
gemini
```

Like `configure-pi`, setup reads the proxy's listening address and routing. It selects the first Gemini destination from your aliases (including reasoning routes), then checks `model_registry` and fallbacks if needed. It uses the native model name and API, with credentials supplied by the proxy. To choose a specific model, or when your provider has no model routes:

```sh
hey-proxy configure-gemini-cli --model gemini-2.5-pro
```

The command updates `~/.gemini/settings.json` and `.env`, selects API-key authentication, and sets the proxy URL without a `/v1` suffix. Host mode uses the local proxy access key with bearer authentication; standalone and client modes use a placeholder. A client relay requires `--model`, since model routing belongs to its host. Use `--config` for another proxy config and `--gemini-home` for another Gemini configuration directory. `GEMINI_CLI_HOME` is also respected as Gemini CLI's user-home override (setup writes its `.gemini` subdirectory).

Existing hooks, MCP servers, trust settings, and unrelated environment values are preserved. Stale model/auth environment overrides are removed. Changed files receive private backups, and repeating setup with identical settings does not rewrite them. Restart Gemini after setup. Gemini CLI loads `.gemini/.env` in trusted workspaces; for headless use in a workspace you trust, run `gemini --skip-trust -p "Your prompt"`. Existing shell variables and project `.env` files may override the generated configuration.

This command configures Gemini CLI only. The existing `configure-gemini` command above continues to configure the Gemini **Codex profile**. Normal proxy startup and rollout do not modify Gemini CLI files.

## Configure Pi — optional

After the proxy is running, connect [Pi](https://pi.dev):

```sh
hey-proxy configure-pi
pi
```

Setup replaces Pi's configured providers with `hey-proxy`, removes other providers' saved Pi credentials, and clears downloaded model catalogs. When accounts have explicit `models` lists, only those entries are included, using their configured API shape. Otherwise, older configs use overwrite names and destinations with Responses. Retired model overrides and compaction budgets are removed, and `enabledModels` is reset to the generated list. Setup chooses the first overwrite still in the list, or the first listed model, as the startup default. Restart Pi after setup.

Put model limits and compaction budgets in the proxy config's [`model_registry`](docs/configuration.md#model-budget-registry). This is the authoritative source for `configure-pi`: define each backend once and every alias inherits it. For example:

```json
"model_registry": {
  "defaults": {
    "context_window": 128000,
    "max_tokens": 16384,
    "keep_recent_tokens": 20000,
    "reserve_tokens": 16384
  },
  "models": {
    "gemini/gemini-early-exp": {
      "context_window": 1048576,
      "max_tokens": 65536,
      "keep_recent_tokens": 100000,
      "reserve_tokens": 200000
    }
  }
}
```

After editing the registry or routes, run `hey-proxy configure-pi` again. It regenerates context/output limits in Pi's model entries and per-model compaction budgets in its settings, replacing stale values and removing competing limit overrides. Global settings and metadata for retained models (reasoning, costs, compatibility, theme, packages) are preserved. Changed files are backed up privately; unchanged files are not rewritten.

An alias that can reach several models through reasoning routes or fallbacks uses the smallest of each budget across those destinations. Unknown backends inherit `defaults`; those conservative defaults are compatibility settings, not verified upstream maxima. The Gemini entry above uses limits validated directly against `gemini-early-exp` on 2026-09-28; they are not applied to unrelated models.

Without a registry, setup preserves existing model limits and safe compaction settings, repairing only unsafe inherited budgets against the configured context. Unsafe explicit budgets fail before either Pi file is written. This compatibility behavior supports older configurations; use the registry to maintain values in one place.

These settings require Pi's per-model compaction support (verified with Pi 0.87.1). Pi also merges project settings from `.pi/settings.json`, which can override generated user settings. Restart Pi after setup to reload model limits and compaction; `/model` alone reloads only the model catalog.

With Pi installed, run `cargo test -p hey-proxy --test pi_compaction -- --ignored`. The Rust test runs Pi against a loopback server and measures its output budget before and after compaction. Set `PI_COMPACTION_SESSION` to replay length errors from a saved JSONL session. The test copies each branch into a temporary session; it does not modify the original or contact a model provider.

Proxy startup (including a restart during rollout) repeats setup when Pi's `hey-proxy` provider points to this proxy, automatically purging stale configuration. Unconfigured Pi installations, client relays, `--init`, and credential checks are left alone.

## Fall back when a model fails

Add alternatives in the order you want them tried:

```json
"fallbacks": {
  "gpt-4.1": ["gpt-4.1-mini"]
}
```

Fallback lookup uses the model **after overwrites**, including reasoning routes. A `coding → gpt-4.1` overwrite uses this rule. A route directly to `gpt-4.1-mini` does not inherit it.

The proxy waits for the current model to succeed or fail. It does not switch because a response is slow. Transient failures before output can advance to the next model; once text, reasoning, or a tool call starts, the current stream remains intact. Authentication, invalid-request, billing, and policy errors are returned directly. See [fallback behavior](docs/fallbacks.md) and a complete [config example](examples/fallback.config.yaml).

## Credentials

Both providers accept these credential sources:

| Value | Behavior |
| --- | --- |
| A literal key | Used as supplied |
| `sh://command` | Runs a trusted shell command and uses its output |
| `op://vault/item/field` | Reads the field with the 1Password CLI |

For example:

```json
"api_keys": {
  "default": "op://MyVault/OpenAI/credential"
}
```

Install and authenticate the [1Password CLI](https://developer.1password.com/docs/cli/). For unattended use, configure a service account with access only to the needed items. Successful command results are cached in memory; concurrent requests share the same refresh. Commands have a 30-second execution limit. This credential limit is separate from model response waiting.

`hey-proxy check-credentials` checks access without printing secret values. Multiple OpenAI projects and credential selection per overwrite are covered in [configuration](docs/configuration.md).

## Token usage and subscription API value

```sh
hey-boss proxy spend --days 7
hey-boss proxy spend --days 30 --json
hey-boss proxy spend --hours 5 --provider codex --json
hey-boss proxy spend --all --json
```

`spend` counts completed requests observed by this proxy, grouped by provider,
account, billing transport and model. JSON also includes daily history. Named
accounts use their pinned opaque account identity; legacy connections use their
configured credential alias. Subscription OAuth and API-key traffic are separated
using the selected transport, never the model name. A subscription label identifies
the authentication channel; provider-reported extra charges remain in `usage`.
Traffic outside the proxy is outside this report's coverage.

Input totals include cache reads and writes; output totals include reported
reasoning. These breakdowns must not be added again. API value applies the embedded
model price book, including cache tiers, long-context rates and reported Claude
speed/geography. Unknown models or incomplete usage produce a null `api_value_usd`,
with the priced portion and missing/unpriced request counts shown separately. This
is estimated API value, not a bill or a prediction of full subscription capacity.

Forwarding performs one nonblocking enqueue of small metadata at completion. A
4096-record queue feeds a background writer that batches for up to 250 ms; pricing,
SQLite, retention and migration never run on the forwarding thread. No prompts,
outputs or per-request ledger rows are stored by `spend`. Hourly totals last 90
days, daily totals last 730 days, and lifetime totals remain. Windows round down to
UTC hour boundaries (days for windows older than 90 days); daily history contains
whole UTC days, including partial current days. Counts use completion time.
The SQLite database is capped at 64 MiB, with a bounded 2048-series catalog and
regular WAL checkpoints. Disk/queue failures cannot block inference: reports expose
writer health and lost-record counts. In-flight requests and unflushed records at
process termination are not counted.

The first updated start compacts the old per-request database in the background.
Old source totals and up to 730 days of provider/source history remain in
`legacy_unverified` and `legacy_by_day`, excluded from authoritative totals because
CLI and proxy sources overlap and historical subscription attribution is uncertain.
There are no further CLI-history scans or quota fetches in `spend`. Client relays
read their host's accounting without recording it again. Each independent host or
config database has its own totals; this is not a fleet-wide total.

The CLI reads the running proxy's `/usage/v1/spend` endpoint (report schema 2), or
its local database if the service is offline. `--db PATH` reads another database.
The endpoint accepts `days`, `since_ms`, and `provider`; it uses background read
queries and returns the writer's current health. Separate detailed request logging
and the older traffic dashboard are controlled by `logging` and are unaffected.

## Dashboard and remote use

The default page at `/` (also `/logs`) shows RPM and estimated USD spend for today, this week, and all time. Days use your browser's local midnight; weeks start Monday. Client relays show their host's totals without double counting. API setup and subscription limits are at `/apis`.

The dashboard reads small, cached aggregates rather than request histories. A background writer maintains totals, and forwarding never waits for dashboard queries or disk writes. Accounting snapshots are the default; set `logging.detailed: true` to retain full diagnostic timelines. Historical query and export APIs remain available.

Spend uses reported tokens and published model rates, including Claude cache writes and reads. **Claude subscription usage is shown as its API-equivalent value, not extra subscription charges.** Unrecognized models and missing usage stay unpriced, and logging gaps are visible. Dashboard totals survive restarts; disabling request-history persistence makes dashboard spend unavailable. The compact `spend` report above remains enabled. Estimates exclude subscription fees, discounts, server-side tool charges and unreported retry usage. No prompts, response bodies or credentials are retained in request history.

For SSH deployment, add hosts to `ssh_hosts` and run `hey-proxy rollout`. This installs the proxy service and syncs its proxy configuration. **Codex setup remains a separate command on each machine.** See [remote setup](docs/configuration.md#remote-setup) for host/client modes and credential requirements.

## Updating running proxies

Every proxy change includes deployment:

1. Build and install from the current workspace with `cargo install --path packages/hey-proxy --locked`.
2. Run `hey-proxy restart`. The new router serves requests during SIGTERM drain, then hands the port back to launchd or systemd. Never force-stop an active proxy.
3. Run the newly installed `hey-proxy rollout` for every configured SSH host. Keep `TMPDIR` in the working directory and remove that staging directory afterward.
4. On each machine, run `hey-proxy verify` and check that the listening process uses the installed executable: compare its executable inode on macOS with `lsof`/`stat`, or `/proc/<pid>/exe` on Linux. An updated file on disk does not update an existing process.

Report unreachable hosts and failed checks as unfinished. Cintia's MacBook Air (`kamil@Cintias-MacBook-Air.local`) is usually off: attempt its rollout best effort, and report it as skipped when offline without blocking completion. Every other target must pass. Verify Claude inference through the user's Claude Code launcher and profile; a bare Messages API request is not a representative check.

## Troubleshooting

- **No OpenAI credential configured:** add a `default` entry under `providers.openai.api_keys`, or configure Gemini and request a `gemini/` model.
- **Credential command timed out:** check the `sh://` command or 1Password login. For Vertex AI, prefer native `auth: "adc"`.
- **A config edit is ignored:** check the terminal for a validation error. The previous valid config keeps serving requests.
- **Address already in use:** stop the other listener or run `hey-proxy --listen 127.0.0.1:9090`.
- **Gemini rejects a request:** check [API compatibility](docs/compatibility.md), your model's capabilities, and Google project access.

Run `hey-proxy --help` for commands. Use `--config /path/to/config.yaml` to keep multiple proxy configurations separate.

## Workspace provenance

Imported from [kamilio/hey-proxy](https://github.com/kamilio/hey-proxy) at
`dbd41b6`, with the original commits retained as ancestry of the import. Pending
OAuth, quota/recommender and spend source changes were preserved separately
before workspace integration. Build from this workspace with
`cargo build --locked -p hey-proxy`; the public `hey_proxy::usage` SDK and the
`hey-proxy` executable remain available. `hey-boss proxy` forwards to that same
executable without starting a Boss service.

From the workspace, run the dashboard and account checks in Chrome with
`cargo test -p hey-boss --example web-fixture browser::proxy -- --ignored`.
Set `SCREENSHOTS` to a directory to save the account layouts in both themes.
