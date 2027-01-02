# Running a node

A node is one Docker Compose project. Every node runs the same `compose.yaml`
and the same image; the only thing that differs between two of them is `.env` —
its name, its role, and its tokens. That is the point: a node is not
configured, it is instantiated.

This is the runbook. For what the pipelines actually *do*, see the [main
README](../../README.md), the guides under `docs/guides/`, and `docs/*-SPEC.md`.

---

## Bring up a node

### What you need first

- A machine with Docker (any Linux with a kernel from this decade; a 2-core VM
  with 20 GB of disk is comfortable — the workspaces volume holds full clones).
- A **GitHub token** for this node: read and write on `Poetic-Poems/poetic`,
  `Poetic-Poems/poetic-fiddle`, `Pullwright/agent-ops` (a target repo of its
  own pipeline since the roadmap's dogfood rule) and
  `Poetic-Poems/agent-ops-state` (contents, pull requests, issues, workflows,
  actions) plus read on security alerts. Workflows and actions are separate
  permissions on a fine-grained token and both are needed: workflows write is
  what lets a cycle's PR touch `.github/workflows/`; actions write is what
  lets an agent dispatch, rerun or cancel a workflow run. A call refused with
  `HTTP 403: Resource not accessible by personal access token` names the
  permission it wanted in its `x-accepted-github-permissions` response header
  — read that rather than guessing. One token per node, so a single node can
  be revoked without disturbing the others. Those repositories now span two
  owners, and a fine-grained token reaches exactly one, so until D25's Forge
  App lands each node's token is a personal access token (classic) with
  `repo`, `workflow` and `read:org` — full `repo` rather than `public_repo`,
  because the state repository is private, and `read:org` because `gh`'s own
  minimum-scope check skips an empty `X-Oauth-Scopes` header (what a
  fine-grained token sends) but enforces `repo` plus one of
  `read:org`/`write:org`/`admin:org` on a classic one, so without it
  `gh auth status` and every `scripts/doctor.sh` GitHub check fail on a token
  that is in fact working. The trade-off and the end state are recorded in
  `docs/records/PULLWRIGHT-REHOMING.md`.
- A **git identity** — a name and an email — for the commits this node's
  cycles make. There is no default; an active node's cycles refuse to run
  without both.
- A **Tailscale pre-auth key** from the tailnet's admin console, unless this
  node will run the `local` profile.
- If this node's fleet raises `merge_autonomy` above `human`, the
  **Pullwright Approver App**'s identity (D18 §5.3) — see the `.env.example`
  section it lives in for the three variables it needs, and
  `PULLWRIGHT_APPROVER_INSTALLATION_IDS` in that same section if the fleet's
  `repos[]` spans more than one GitHub owner (agent-ops#913). The **forge
  authoring App** below takes the same per-owner map
  (`PULLWRIGHT_AUTHOR_INSTALLATION_IDS`) on the same terms, counting
  `state_repo`, `crash_loop_repo` and `pager_repo` as well as `repos[]`,
  since it authors into all of them.
- **Model credentials**, either of (see step 4):
  - An **Anthropic API key** — the primary, first-class path (D4). Set
    `ANTHROPIC_API_KEY` in `.env`; no interactive step, and any number of
    nodes can share the same key.
  - Or a **Claude subscription**, authenticated by an interactive login this
    node performs once. This path is a supported self-hosted configuration,
    not the primary one, and it comes with two constraints: the login is
    interactive per node (no way to script it, so it does not scale past a
    handful of nodes), and the subscription's terms limit it to your own
    use, not a service you operate for others.

### 1. Install Docker

```bash
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker "$USER"   # then log out and back in
```

Already present on the laptop.

### 2. Fetch the stack and write the node's `.env`

The node holds four files and no clone: the image is the deployment.

```bash
mkdir -p ~/poetic-node && cd ~/poetic-node
base=https://raw.githubusercontent.com/Pullwright/agent-ops/main/deploy/docker
curl -fsSLO "$base/compose.yaml"
curl -fsSLO "$base/ts-serve.json"
curl -fsSL  "$base/.env.example" -o .env
scripts=https://raw.githubusercontent.com/Pullwright/agent-ops/main/scripts
curl -fsSLO "$scripts/watch-node.sh"
curl -fsSLO "$scripts/check-node-compose.sh"
curl -fsSLO "$scripts/check-node-image.sh"
chmod +x watch-node.sh check-node-compose.sh check-node-image.sh
$EDITOR .env
```

`watch-node.sh` is the one command for following this node's pipeline output
once it is up (see [Follow a node's events](#follow-a-nodes-events) below);
`check-node-compose.sh` audits this node's `compose.yaml` — and the
containers created from it — against the running image (see [Keeping the
compose file current](#keeping-the-compose-file-current)); `check-node-image.sh`
asks whether this node is running the newest image the repository has
published (see [Is this node on the newest
image](#is-this-node-on-the-newest-image) below). All three are fetched now
so they sit beside `compose.yaml` from the start.

At minimum set `NODE_NAME`, `GH_TOKEN`, `GIT_USER_NAME`, `GIT_USER_EMAIL` and —
for the `tailnet` profile — `TS_AUTHKEY`. Leave `ROLE=standby` unless this node
is meant to be the one that spends; see [Node roles](../../docs/guides/operating/README.md#node-roles).

Two more, for the `auto-update` profile's reconciler — the service that keeps
*this file* current on this node the way watchtower keeps the image current
(see [Keeping the compose file
current](#keeping-the-compose-file-current)) — and neither is guessable from
inside a container, which is why they are set rather than defaulted:

```bash
printf 'AGENT_OPS_PROJECT_DIR=%s\n' "$PWD" >> .env
printf 'DOCKER_GID=%s\n' "$(getent group docker | cut -d: -f3)" >> .env
```

The first is the absolute path of this directory on this host; the second is
this host's docker group id, which is also what lets the `collector` service
read the Docker socket it is given.

Every credential above arrives here, as a plain `.env` value — none of them
need an interactive step inside the running container. The forge authoring
App (D18 decision 1, the `.env.example` section right after the Pullwright
Approver App's own) is the same shape, entirely optional, and upgrades this
node from the `GH_TOKEN` PAT above to short-lived App-minted tokens once an
owner has provisioned it; leaving it unset costs nothing; the node keeps
authenticating with `GH_TOKEN` exactly as it always has. Like the Approver's,
its installation id is per GitHub account, so a fleet whose repositories span
more than one owner sets `PULLWRIGHT_AUTHOR_INSTALLATION_IDS` in that section
too — `scripts/doctor.sh` fails, by name, for any owner neither it nor the
scalar default covers.

`.env` holds this node's secrets. It is git-ignored, and if a token ever lands
in a commit the answer is to rotate it, not to rewrite history.

`.env` must be `chmod 600` — the same protection the Approver App's private
key already gets (see `PULLWRIGHT_APPROVER_PRIVATE_KEY_PATH` in
`.env.example`). A world- or group-readable `.env` hands every live token in
it — `GH_TOKEN`, `VERCEL_TOKEN`, anything else set there — to any other
account on the host. `check-node-compose.sh` (step 2) flags a `.env` that is
not `0600`. Rotate a token by editing `.env` in place, or by swapping in a
`0600` temporary file; never leave a dated copy (`.env.bak-*`, `*.env.old`)
beside the live file — `check-node-compose.sh` flags those too, and each one
carries whatever tokens were live when it was made, undead until someone
finds and deletes it.

### 2a. The `.env` interpolation trap

When you run `docker compose up -d`, the compose file reads `.env` only through
interpolation — `compose.yaml` has no `env_file:` directive. If you have a
credential (e.g. `GH_TOKEN`, `VERCEL_TOKEN`) **exported in your shell**, that
exported value silently overrides the `.env` value you just edited. This is a
common trap during credential rotation: you export the outgoing token to check
it against the API before rotating, then edit `.env` to the new token and run
`docker compose up -d` — the container gets the old, still-exported value
instead, silently ignoring the new one you just wrote to `.env`.

**Run `docker compose up -d` from a shell with no sensitive credentials
exported, or explicitly `unset` them first** (e.g. `unset GH_TOKEN` before the
compose command, or `docker compose up -d` from a fresh shell). This matters
for any per-node credential rotation, not just initial setup.

### 2b. Resource ceilings on a smaller host

`compose.yaml`'s own `AGENT_OPS_*_MEMORY`/`_CPUS` defaults (see its "Resource
ceilings (D14)" comment, and the "Resource ceilings" section of
`.env.example`) are tuned for the 6 GiB WSL2 VM they were measured on,
running two nodes side by side — a host materially smaller than that, such
as the ~1.87 GiB / 2 vCPU tier `poetic-1` and `poetic-2` run on, declares
more memory and CPU across its containers than it physically has.
`scripts/doctor.sh`'s host-budget check reports this as a `[warn]` when the
declared sum plus its configured reserve
(`host_budget_reserved_memory_bytes`/`_cpus`, `config.schema.json`) exceeds
the host's own totals — not simply whenever
`budget.mem_headroom_bytes`/`cpu_headroom_nanos`
(`docs/reference/host-facts-schema.md`) reads negative, since the reserve can
turn a positive headroom into `over` too.

`deploy/docker/.env.poetic-tier.example` is a ready-to-append override for
that tier — `cat .env.poetic-tier.example >> .env` after step 2 above, before
the first `docker compose up -d` — sizing this project's own ten services'
declared sum at roughly 1.3 GiB and 1.95 CPUs instead of the WSL2
reference's ~4.25 GiB / 8.0. Read its own header comment before applying
it: shrinking a ceiling does not shrink what a container actually asks for,
so watch for exit 137 ([When it misbehaves](#when-it-misbehaves)) afterwards
and raise whichever service died's own `AGENT_OPS_*_MEMORY` variable —
`AGENT_OPS_SCHEDULER_MEMORY` if it is the scheduler, but any sidecar's own
variable in the file if it is the one that died — rather than reverting the
rest of the file. It also does not, by itself, clear the
`[warn]` on poetic-1/poetic-2: the check sums every running container the
host's Docker socket sees, not only this project's, and these two hosts
also run a sibling Compose project's own containers (the shared-watchtower
cross-project load agent-ops#1944 documents) that this file cannot shrink —
see the template's own header comment for the arithmetic, and
agent-ops#3134 for what is left of the `[warn]` once this file is applied.

The complementary, host-level alternative — setting `memory.high` on the
scheduler's parent cgroup directly, rather than (or alongside) its
container-level ceiling — is
`AGENT_OPS_SCHEDULER_CGROUP_HIGH`/`_MAX`/`_EVENTS`, documented in the same
"Resource ceilings" section of `.env.example`; `scripts/doctor.sh`'s
`memory_cgroup_verdict` (`lib/memory.sh`) reports whether a node reads
`parented`, `unbounded` or `livelocked` against it. That knob governs a
different failure mode (cgroup throttling, not the host-budget sum above)
and `AGENT_OPS_MEMORY_CGROUP_ACCEPTED` right below it is how a node records
a deliberate `unbounded` reading instead of setting a parent ceiling at all
— the trade-off poetic-1 and poetic-2 both currently make, per
agent-ops#2861.

**Applying either one is a per-host operator action, not something merging
a change to this repository does.** Neither file reaches a running node by
itself — `.env` is host-local and outside this git repository, and even a
merged `compose.yaml` change only deploys once the node's own reconciler or
a manual `docker compose up -d` applies it (see [Keeping the compose file
current](#keeping-the-compose-file-current)).

### 3. Start it

```bash
docker compose up -d
```

If the host's own egress MTU is below 1500 — behind WireGuard or Tailscale, on
some cloud instances, and in WSL — set `DOCKER_MTU` in `.env` to match it
before you start. Docker gives its bridge 1500 regardless of the host, and the
mismatch is a black hole: DNS and plain HTTP work inside the container while
every TLS connection hangs and resets, which looks exactly like a bad token.

```bash
ip route get 1.1.1.1        # names the egress interface
ip link show <interface>    # gives its mtu
```

`COMPOSE_PROFILES` in `.env` decides what that brings up — `tailnet` for the
dashboard over your tailnet (and, sharing its sidecar, the `viewer-probe`
service that lets the host-facts collector's viewer-vantage check actually
reach a peer — owner decision #1358, agent-ops#2788), `local` for the
dashboard on this machine's own loopback, `node-health` for the node-health
HTTP surface on that same loopback (`http://127.0.0.1:$NODE_HEALTH_PORT`,
default 8788), `auto-update` for watchtower. The scheduler starts
regardless: it is in no profile, because a node that runs no cycles and no
heartbeat is not a node. So does the `collector` (issue #1283) — the
container that holds the read-only Docker socket and cgroup mounts that let
`scripts/collect-host-facts.sh` read a host fact none of the others can
(see `docs/reference/host-facts-schema.md`).

### 4. Give this node model credentials

A node may hold one or both of the two credential lanes below at once (D30,
the credit mix) — `providers.anthropic.lanes` in `config.json` weights
launches across whichever of them are present, and `scripts/doctor.sh`'s own
"Claude" section reports each lane independently.

**API key (primary, D4):** set `ANTHROPIC_API_KEY` in `.env` (step 2) and
`docker compose up -d` to pick it up — `claude` reads it from the environment
on every invocation, so there is no per-node login and no `claude-config`
volume to protect. The key must be scoped, at creation, to a single
workspace (the Console's Create-key dialog offers this as an optional
choice); a personal key, or a service-account key created for several
workspaces, is refused on every request with a 400 unless `.env`'s
`ANTHROPIC_WORKSPACE_ID` also names the workspace to bill. Anthropic's own
guidance for a shared or automated workload like this one is a
service-account key scoped to one workspace, which needs nothing further.
Either way, a refused key is caught before it crash-loops the fleet: the
Script's own credential preflight (requirement 2.0h) stands the cycle down
and files an issue in `crash_loop_repo` the first time it sees the refusal,
rather than running a full GitHub gather every cycle only to be refused
afterwards.

**Subscription OAuth (alternative — interactive per node, own use only):**
the sole exception to this stack's non-interactive bring-up (D4) — every
other credential, including the API key above and the forge authoring App
in step 2, arrives as a secret or environment value at container start,
never by `exec`-ing into a running one. Leave `ANTHROPIC_API_KEY` unset in
`.env` and instead log in:

```bash
docker compose exec scheduler claude
```

Complete the login. The credentials land in the `claude-config` volume, which
outlives every container this node will ever run — this is the one thing here
that cannot be rebuilt from the image, and the entrypoint warns on every start
until it exists. The login itself lasts only about four weeks from the
sign-in that created it, whether the node runs cycles in between or not; a
node escalates ahead of its own deadline (requirement 2.7b,
`lib/subscription-login-expiry.sh`), and signing in again is the same command
above, with no restart needed.

Every `claude` in this image runs as the container's second user, `stage`,
not as `agent` — the stage user that every model stage runs as, which cannot
read the GitHub Apps' keys or write the pipeline's code and state
(requirement 45e of `docs/spec/implementation/requirements/every-stage.md`). The image's own
`claude` takes care of that, so the command above is unchanged, and the
credentials it writes belong to the stage user. The two App keys must be
mode 600 on the host and owned by uid 1000, the container's `agent`;
`doctor.sh` checks that a stage cannot read them.

Either way, verify:

```bash
docker compose exec scheduler claude -p 'say ok' --model claude-haiku-4-5-20251001
```

Or ask the node itself, which reports which lane(s) — one, or both — it holds:

```bash
docker compose exec scheduler /app/scripts/doctor.sh
```

The image carries Claude Code's managed policy at
`/etc/claude-code/managed-settings.json` (requirement 4k): no hook you add
runs — the one `PreToolUse` hook that fires is the policy's own
backgrounded-wait guard (requirement 4m) — no MCP server starts and no inline
shell in a skill or command is executed, including any you add to the
`claude-config` volume's `settings.json`. A stage
is also not launched in a checkout whose `.claude/settings.json` sets `env`, a
credential helper or anything else outside a short allowlist. Its
`<stage>.out.stderr` names the file and the keys, and says whether the commit
carries the file or only the working tree holds it. To confirm the policy holds
on this node:

```bash
docker compose exec scheduler /app/scripts/claude-policy-probe.sh
```

**xAI (Grok Build), on the same D4 stance D29 extends to a second
provider:** a node may hold one or both of this provider's own two
credential lanes too (D30, the credit mix) — `providers.<name>.lanes` in
`config.json` weights launches across whichever of them are present, the
same as `providers.anthropic.lanes` above, and `scripts/doctor.sh`'s own
report shows each lane independently.

*API key (primary, issue #2134):* add a `providers` entry naming this
provider and set `XAI_API_KEY` in `.env` (step 2); `docker compose up -d`
picks it up. Nothing further to do, and — unlike the Claude credential
above — nothing per-node: `grok` reads the key from the environment on
every invocation, so any number of nodes may share the same key.

*Subscription — a SuperGrok, SuperGrok Heavy or X Premium+ account (alternative,
issue #2139; interactive per node, own use only):* xAI's own consumer
Acceptable Use Policy prohibits "unauthorized automated or non-human
means", and says nothing about whether a headless fleet on a subscription
is authorised — the product documents this and takes no position, as it
does for the Claude subscription above. The pool is weekly, shared across
every Grok product and every node on the same subscription, so an
exhausted pool stands the whole fleet down on this provider, and spend is
not reported for this path, so the dashboard reads it as unknown rather
than zero. Leave `XAI_API_KEY` unset and log in once per node:

```bash
docker compose exec scheduler grok login --device-auth
```

(Grok's own error text has been seen to suggest the spelling
`--device-code` instead — try that if `--device-auth` is rejected.) It
prints a URL and a code; complete the sign-in on any device, in your own
browser — the node itself never sees your xAI account credentials, only
the resulting session. The session lands in the `grok-config` volume,
which outlives every container this node will ever run, the same shape
`claude-config` already has for the Claude subscription. A node holding
both a key and a login, with no `lanes` configured, runs on whichever
`doctor.sh` reports as live below — xAI's own precedence prefers the stored
session over the key. A weighted `lanes` block instead forces one or the
other per invocation (issue #2246): the adapter points `GROK_HOME` at a
sibling, key-only directory on the same volume, whose own `config.toml`
pins the key with no fallthrough, so a key-forced launch never falls back
to a login present on the node, and a login-forced one never reads a key
either.

The `grok-config` volume's own `config.toml` is `agent`-owned and the
directory around it carries a sticky bit (issue #2351): a stage cannot
unlink or rename a file it does not own there, only create and remove its
own. `run_model_stage` is also not launched with a Grok Build stage whose
`config.toml` is a symbolic link, is owned by someone else, or is
group-writable — the shapes a stage could otherwise have left in its place,
since `[auth] auth_provider_command` names a command Grok Build executes to
mint its own credential, silently, on every later invocation that reads it.

Verify either xAI credential the same way:

```bash
docker compose exec scheduler /app/scripts/doctor.sh
```

The image carries Grok Build's own policy at `/etc/grok/requirements.toml`:
no hook outside managed policy runs, no MCP server starts, and a checkout's
own `.envrc` is not run at start-up. A Grok stage is also not launched in a
checkout holding a `.grok/lsp.json`, or a `.grok/config.toml` naming
anything outside `permission`/`mcp`/`mcp_servers` — the same
`<stage>.out.stderr` reporting this that Claude Code's own policy check
above uses. Confirm the policy holds on this node the same way:

```bash
docker compose exec scheduler /app/scripts/grok-policy-probe.sh
```

One thing to know about cost: every Grok session also sends the head of its
own prompt to a second xAI model (`grok-4.6`) to generate a session title,
with no switch that turns it off — the same account either way, so no new
party sees anything, but that call's own cost never appears in the
pipeline's own recorded figures (`docs/reference/metering-schema.md`,
`docs/DATA-HANDLING.md`). On the subscription path, xAI itself reports an
unknown cost as the literal `0` rather than omitting the field; the adapter
tells the two credential paths apart off the stream's own `init` event and
nulls a `0` reported on the subscription path before it ever reaches the
pipeline's recorded figures, so it reads as "unknown"
(`docs/reference/metering-schema.md`), never as a genuine zero.

One thing to know about egress: a subscription-authenticated stage's own
model traffic may use a different xAI domain than the API-key path's
`api.x.ai` — unconfirmed against this fence (issue #2330) for want of a
live subscription to test with. If a subscription stage's model calls fail
where its login succeeded, that domain is the first thing to check against
`deploy/docker/egress-allowlist.txt`.

### Did it work?

```bash
docker compose ps                      # scheduler up; dashboard up if in profile
docker compose logs scheduler | tail   # supercronic read the crontab
docker compose exec scheduler /app/agent-cycle.sh --status
```

Within five minutes the dashboard heartbeat should have published a page:

- `tailnet` profile → `https://<NODE_NAME>.<your-tailnet>.ts.net`
- `local` profile → `http://127.0.0.1:8787` on that machine

Within seven minutes a standby node should have pulled the fleet's state:

```bash
docker compose exec scheduler ls /home/agent/.local/state/poetic-agents/cycles | wc -l
```

---

## Operating a node

### Everyday commands

| Want | Command |
|---|---|
| Follow the pipelines | `docker compose logs -f scheduler` |
| Is anything running? | `docker compose exec scheduler /app/agent-cycle.sh --status` |
| Stop cycles fleet-wide | `docker compose exec scheduler /app/agent-cycle.sh --disable 'reason'` |
| Stop cycles on this node alone | `docker compose exec scheduler /app/agent-cycle.sh --disable 'reason' --this-node` |
| Resume | `docker compose exec scheduler /app/agent-cycle.sh --enable` |
| Resume this node alone | `docker compose exec scheduler /app/agent-cycle.sh --enable --this-node` |
| A supervised cycle | `docker compose exec scheduler /app/agent-cycle.sh --once` |
| A shell on the node | `docker compose exec scheduler bash` |
| Cycle events (starts, selections, PRs, stand-downs) | `./watch-node.sh events -f` |
| The cron log | `./watch-node.sh cron -f` |

### Follow a node's events

`watch-node.sh` (fetched alongside `compose.yaml` in [Bring up a
node](#2-fetch-the-stack-and-write-the-nodes-env) above) is the one command
for watching a node from outside, in place of remembering the
`docker compose exec -T scheduler tail ...` incantation:

```bash
./watch-node.sh events -f   # cycle log (log.jsonl): starts, selections, PRs, stand-downs
./watch-node.sh cron -f     # cron log (cron.log): one line per tick, including standby ones
```

Drop `-f` for the last 50 lines instead of following. Run it from the node's
stack directory — where it resolves `compose.yaml` from by default — or set
`STACK_DIR` to point at a stack directory elsewhere. It is read-only (`tail`
over `docker compose exec`), so it is the one path worth allow-listing for an
interactive agent, instead of ad-hoc docker-exec commands that a permission
classifier may deny.

The switch (`--disable`) stops **every** node: as well as the local record it
publishes `fleet/disabled.json` to the state repository's main, which each
node reads live at cycle start (and falls back to a cached copy of when
GitHub is unreachable). `--enable` clears both, and says so — if the fleet
flag could not be cleared it warns loudly, because every node is still
standing down at that point. The role decides whether *this* node spends;
the switch decides whether *any* node does. A usage-limit hit travels the
same way (`fleet/limit.json`), so the first node to hit the shared Claude
limit stands the whole fleet down within a cycle tick.

Add `--this-node` to either command to keep the effect local: `--disable
'reason' --this-node` writes only this node's own record and never touches
`fleet/disabled.json`, so the rest of the fleet keeps working; `--enable
--this-node` clears only that local record and leaves a fleet-wide disable
(or a peer's own node-scoped one) untouched. It is the graceful way to stand
one node down for maintenance — no container recreate, no role flip.

### Updating

Nothing to do. CI builds an image from every merge to `main` that touches
anything the container reads, and publishes it as
`ghcr.io/pullwright/agent-ops:latest`; watchtower (profile `auto-update`)
notices and restarts the services into it. There is no `git pull` anywhere in
this design. A merge that only changes documentation publishes nothing and
rolls nothing — the running image is already the code that merge describes.

That covers the image. The *compose file* a node runs is not in the image and
a roll cannot replace it; the `reconciler` service, in the same profile, is
what keeps that current — see "Keeping the compose file current" below, which
also has the one per-node step that turns it on.

A roll waits for a cycle rather than killing one. Recreating a container kills
the process group its cycle runs in, so watchtower asks first: with
`WATCHTOWER_LIFECYCLE_HOOKS` on, it runs
`deploy/docker/watchtower-pre-update.sh` inside each agent-ops container before
touching it, and that script exits 75 (`EX_TEMPFAIL`) — watchtower's "cancel
this one" — while either pipeline's lock is held. Held is judged by whoever is
asked: the container that wrote the lock checks its process is alive, while
any other container — the dashboard shares the scheduler's state volume, so it
reads the scheduler's locks — honours it without a check, because a pid means
nothing outside the PID namespace that minted it (#130). The roll lands on the
next poll instead, five minutes later, and keeps landing there until the node
is idle. A cycle can only push it back by so far: the hook respects a lock
exactly as long as a cycle would, so a lock past `lock_stale_after` stops
deferring anything, whoever wrote it.

You can watch it happen:

```bash
docker compose logs watchtower | grep -A2 'Command output'
```

`no cycle in flight` means the roll went ahead; `deferring this update` names
the pipeline and the pid it waited for. A deferral is counted as a *failed*
container in watchtower's session summary — that is watchtower's own wording
for "did not update", not a fault — so on a healthy node `Failed=1` recurring
every poll is what a working deferral looks like; do not build alerting on it.
On a host running two nodes off one image, a deferral may also log a
name-conflict `ERROR` (`Creating <container> … name is already in use`): the
other node's roll asks watchtower to recreate everything on the shared image,
and the deferred container survives because it was never stopped, so the
create fails on its own name. Same signature, same meaning — the deferral
held.

**A node provisioned before this existed is not protected until its stack is
re-created.** The labels that carry the hook are read off the *running*
container, and a node holds its own copy of `compose.yaml`, so a new image
alone cannot deliver them. Once per node, at a moment of your choosing:

```bash
docker compose exec scheduler /app/agent-cycle.sh --status   # wait for idle
curl -fsSLO https://raw.githubusercontent.com/Pullwright/agent-ops/main/deploy/docker/compose.yaml
docker compose up -d
docker compose exec scheduler /app/deploy/docker/watchtower-pre-update.sh   # 0 idle, 75 busy
```

That `up -d` is itself a recreate, which is why `--status` comes first: this is
the last roll on that node that has to be timed by hand.

To update by hand, or on a node without watchtower:

```bash
docker compose exec scheduler /app/agent-cycle.sh --status   # wait if a cycle is running
docker compose pull && docker compose up -d
```

The `--status` line is not optional here. The hook guards watchtower, which is
the case that arrives unannounced; a manual `up -d` bypasses it entirely and
kills a running cycle exactly as an unguarded roll used to.

To pin a node to a known-good build, or to roll one back, set the image to a
commit SHA tag in `.env` and re-run `up -d`:

```
AGENT_OPS_IMAGE=ghcr.io/pullwright/agent-ops:<sha>
```

### Keeping the compose file current

Watchtower delivers new *images*. A new `compose.yaml` is delivered by the
`reconciler` service, in the same `auto-update` profile — because watchtower
cannot: a roll recreates a container from the **old** container's config, so
labels, service environment, mounts and whole new services are read off the
file at `up -d` time and never again. **Merging a change to
`deploy/docker/compose.yaml` still deploys nothing by itself**; what changed
is that the node does the deploying rather than you.

Every five minutes the reconciler compares this node's `compose.yaml` against
the copy inside the image it is running, and when they differ it:

1. checks that every `${VAR}` the **new** file needs without a default is a
   key in this node's `.env` — one missing name refuses the whole thing,
   records which, and changes nothing. It never writes `.env`, and never
   reads a value out of it;
2. waits while a watchtower roll is due on this node, so the two updaters
   never recreate the same container at once (see below) — for
   `lock_stale_after` at the outside, because a node whose roll cannot land
   must not stop taking compose changes for ever;
3. waits while either pipeline holds its lock, exactly as the watchtower
   pre-update hook waits, and retries five minutes later;
4. records that it is applying, copies the image's file over this node's, and
   runs `docker compose up -d --remove-orphans` for this project — from a
   throwaway sibling container rather than from the reconciler itself.

They are in that order because that is the order the reconciler asks them in:
a tick that finds both a due roll and a held lock says the roll is what it is
waiting for.

No model is involved at any point: the file it installs is the one the image
shipped, byte for byte. `docker compose logs reconciler` is where it says what
it decided — nothing at all on the ticks where there was nothing to do.

**Why the recreate runs in a sibling, and what you will see.** `reconciler` is
one of the services in the file it applies, and on a real apply it is always
one of the ones that changed: the compose change arrives on the same image
roll that carries it. Compose recreates a container by creating its
replacement, stopping the old one and only then starting anything — so an
`up -d` run inside the reconciler stops the process running it and leaves the
rest of the project stopped or created-but-never-started. So the `up` is run
by a short-lived `docker run --rm` of the same image instead, named
`agent-ops-compose-apply-<node>`; it takes this service's own mounts and
nothing else, runs under no environment at all and under the same memory, cpu
and process ceilings, and removes itself when it is done. That fixed name is
deliberate: it is the backstop that stops the container the recreate creates
from starting a second, overlapping apply of its own. The reconciler's own
container is still replaced by that `up`, which is the point: the apply
finishes without it, and the container it created picks the verdict up on its
next tick. An apply in flight also holds a watchtower roll back (`docker
compose logs watchtower` says "applying a merged compose.yaml"), and a roll
falling due holds the apply back the same way, so the two never work on the
same containers together.

A node part-way through an apply says so on its own card and in its heartbeat:
`.compose-reconcile.json` reads `{"status":"applying","pending_apply":true,…}`
from before the file is installed until a recreate returns, refreshed on every
tick that finds the apply still running. If you ever find that standing for
more than a few minutes, the tick that wrote it did not come back and its
successor has not run yet.

What the sibling printed is on the node, in the state volume, because on the
apply that replaces the reconciler there is nowhere else for it to go — the
process capturing it is one of the ones the apply stops. That is the first
place to look when an apply keeps failing:

```bash
docker compose exec reconciler cat /home/agent/.local/state/poetic-agents/compose-apply.log
```

It holds the most recent apply alone. `docker compose logs reconciler` says
what each tick decided, `docker compose ps` says what is running, and
`docker compose up -d` from this directory is the manual finish.

**Turning it on costs one `docker compose up -d` per node, once.** The
reconciler is itself compose-level, so it arrives the way everything
compose-level does. On each existing node, at a moment when it is idle:

```bash
docker compose exec scheduler /app/agent-cycle.sh --status   # wait for idle
curl -fsSLO https://raw.githubusercontent.com/Pullwright/agent-ops/main/deploy/docker/compose.yaml
printf 'AGENT_OPS_PROJECT_DIR=%s\n' "$PWD" >> .env
grep -q '^DOCKER_GID=' .env || printf 'DOCKER_GID=%s\n' "$(getent group docker | cut -d: -f3)" >> .env
docker compose up -d
docker compose logs reconciler          # should be quiet: nothing to do
```

`AGENT_OPS_PROJECT_DIR` is the absolute path of the directory you are standing
in, and it has to be exactly that: the service bind-mounts it at the same
absolute path it has on the host, which is what makes the file's own relative
mounts (`./compose.yaml`, `./ts-serve.json`) resolve the same way for the
daemon as for the container. `DOCKER_GID` is this host's docker group id,
without which the container cannot open the socket it is given. On a host
running two stacks, do this from each stack directory, with *that* directory's
path — never the shared parent. A node built by `cloud-init.yaml` has both
already.

One thing it does not need, and one it does. A stack directory that root
owns, as `cloud-init.yaml` leaves it, needs no `chown`: the reconciler only
reads `compose.yaml` itself, reads `.env` through the daemon and installs the
new file from a sibling container running as root. But the stack must be
brought up from the directory `AGENT_OPS_PROJECT_DIR` names, never through a
symlink to it: the reconciler finds its own container by the project
directory Compose recorded at that `up`, so a stack brought up as
`/opt/poetic-1` while `.env` says `/opt/poetic-node` defers every apply.
`check-node-compose.sh` (below) catches it and prints the `cd` to run.

The `AGENT_OPS_PROJECT_DIR` line is appended unconditionally, and that is
deliberate: `.env.example` ships the key already present and empty, a later
definition in `.env` wins over an earlier one, and a `grep -q` guard would
therefore find the empty one and skip the append that fixes it. `DOCKER_GID`
carries the guard because `.env.example` leaves that one commented out.

That `up -d` is a recreate, which is why `--status` comes first. It is the
last compose change on that node that has to be timed by hand.

You do not have to remember any of this unprompted, and you did not before
either. A pull request that touches `compose.yaml` gets a CI comment saying
the merge is not the deployment; and each node checks its own copy from
inside — `compose.yaml` mounts itself read-only at `/host/compose.yaml`,
`lib/compose-drift.sh` diffs that against the copy baked into the running
image (comments aside), and the verdict travels in the node's heartbeat, so
every dashboard's fleet strip carries it:

- **compose drifted** — the node's file differs materially from the copy its
  image shipped. On a node with the reconciler this clears itself on the
  first tick the node is idle; on one without, it waits for you;
- **compose unverified** — the file is not mounted into the containers at
  all, which means it predates the drift check and is behind regardless;
- **reconcile refused** (amber) — the node's reconciler will not apply the
  merged file, and says why in the badge's title: usually a `${VAR}` the new
  file needs and this node's `.env` does not define, which you add by hand,
  `AGENT_OPS_PROJECT_DIR` not set, or a `compose.yaml` the reconciler cannot
  read. Nothing has been applied;
- **reconcile deferred** (grey) — it is waiting on a cycle or on a watchtower
  roll that is due, which clears itself, or something it needs failed and it
  is retrying — the daemon could not name its container or hand over `.env`,
  or the install or the recreate failed — which may not.
  `check-node-compose.sh` tells the two apart;
- **reconcile applying** (grey) — a sibling container is recreating this
  node's project right now. It clears on the next tick after that finishes,
  and a watchtower roll stands back while it stands.

**Without the reconciler**, or when it has refused, the ritual it replaces is
still the way a node is brought current, on each node, at a moment when it is
idle:

```bash
docker compose exec scheduler /app/agent-cycle.sh --status   # wait for idle
curl -fsSLO https://raw.githubusercontent.com/Pullwright/agent-ops/main/deploy/docker/compose.yaml
docker compose up -d
```

(The `--status` line is not optional: a manual `up -d` bypasses the
pre-update hook and kills a running cycle.) On a host running two stacks,
repeat from each stack directory — the two files are kept byte-identical, so
`cp` the fetched file over the second stack's copy and `up -d` from there.

To audit a node from its host — the running containers included, which the
in-container check cannot see — run `check-node-compose.sh` (fetched at
bring-up) from the stack directory:

```bash
./check-node-compose.sh
```

It diffs the file against the running image's copy, confirms the pre-update
hook label on every agent-ops container and lifecycle hooks in watchtower's
actual environment, and exits non-zero if anything has drifted — those checks
cover exactly the properties whose silent loss cost the cycles behind
issue #131. It also asks the reconciler whether it could apply the *next*
merged `compose.yaml`, which those checks cannot see, and fails if it could
not: a refusal, a deferral that will not clear by itself or has outlasted
every lock it waits on, a verdict too old to be current, a container the
daemon cannot name by its project directory, or a reconciler that is
restarting or stopped. When it cannot get an answer at all it exits 2, never
0. It also flags, host-side and without needing the stack to be up,
a `.env` that is not `0600` and any `.env.bak*`/`*.env.old` backup left
beside it (see above).

### Is this node on the newest image

`compose.yaml` is one half of "is this node current" — the other is the
image itself, which watchtower is meant to keep rolling forward on its own.
When it does, "behind" is a normal transient: a roll defers while a cycle is
in flight (the pre-update hook above), so a node reading a commit or two
behind `main` for a while is the mechanism working as designed, not a fault.
What has no other answer on this page is a node whose roll has *stopped* —
a wedged hook, a registry token that quietly expired — which looks
identical to a healthy mid-roll for as long as nobody checks (issue #155).

Every dashboard's fleet strip carries the answer, from each node's own
comparison against `ghcr.io/pullwright/agent-ops:latest` (`lib/image-drift.sh`,
via the heartbeat):

- **image behind** (grey) — the registry's newest image is younger than
  `image_behind_grace_hours` (`config.json`; a few hours by default) — the
  ordinary mid-roll state, nothing to do;
- **image behind** (amber) — older than that, and this node still has not
  adopted it;
- **image unverified** — the registry could not be reached, or (only right
  after this check itself first rolls out) the node's heartbeat predates it.

To ask directly from a node's host, run `check-node-image.sh` (fetched at
bring-up) from the stack directory:

```bash
./check-node-image.sh
```

It runs the same check inside the scheduler container — a live registry
query, not a cached answer — and exits non-zero only once the node has been
behind for longer than the grace period; use `docker compose logs
watchtower` to see whether it is still polling at all.

### Changing a node's role

Edit `ROLE` in `.env`, then:

```bash
docker compose up -d
```

Compose recreates the scheduler with the new environment. Nothing else needs
restarting, and the state volumes are untouched.

### Changing who spends

Any number of nodes may be `active` at once — per-item claims keep them off
each other's work — so promoting or demoting a node is one variable and one
`up -d`, in any order:

1. Set `ROLE=active` (or `standby`) in the node's `.env`.
2. `docker compose up -d`.
3. Watch the next cycle tick: an active node runs a cycle; a standby logs
   `skipped — this node is standby`. Either way its heartbeat keeps
   publishing.

To confirm a node is following the fleet's memory rather than only its own:

```bash
docker compose exec scheduler ls /home/agent/.cache/poetic-agents/workspaces/.agent-ops-peers
docker compose exec scheduler tail -n 3 /home/agent/.cache/poetic-agents/workspaces/.agent-ops-peers/*/log.jsonl
```

Those should name the *other* nodes and show their recent events. That is the
whole purpose of the fetch: a lesson any node learned spares the rest.

### Changing when a node's cycles run

A node's implementation cycle fires every `schedule.cycle_interval_minutes`
(15 by default) within an allowed hour, starting from the node's own minute:
`CYCLE_MINUTE` in `.env` when it is set, otherwise a stable hash of
`NODE_NAME`. An idle firing stays cheap — `lib/noop-skip.sh` short-circuits
before the Co-Ordinator runs when nothing a fingerprint covers has changed —
so this is not four times the spend, only four times the chances to notice
work sooner. The crontab is rendered at every container start —
`entrypoint.sh` runs `render-crontab.sh`, which fills `crontab.tmpl` from
`config.json`'s `schedule` block and this one variable — so the minute belongs
to the node's `.env`, not to the image, and moving it is the same two steps as
changing a role:

1. Set `CYCLE_MINUTE=<1-59>` in the node's `.env`.
2. `docker compose up -d`, in an idle window — `docker compose exec scheduler
   /app/agent-cycle.sh --status` first, because recreating the scheduler kills
   a cycle in flight, and this `up -d` bypasses the pre-update hook exactly as
   a compose refresh does.

Time it so that the *old* minute has passed and the *new* one has not yet come
round, and the change costs nothing at all. Then read back what the node
actually rendered, which is the only answer that counts:

```bash
docker compose exec scheduler grep -E 'agent-cycle|review-cycle' /app/deploy/docker/crontab
docker compose logs scheduler | grep render-crontab   # node <name>: cycle at minute(s) N,N+15,… …
```

Two things decide what minute you may ask for:

- **`config.json`'s `schedule.excluded_minutes` outranks `.env`.** This repo
  excludes minute `0`, because poetic's hourly sync workflow owns the top of
  the hour. `CYCLE_MINUTE=0` — or anything that is not a number in `0-59` — is
  refused with a `WARNING` in the scheduler's log and the node falls back to
  its hash default. The container starts either way, so a typo shows up only
  in that log or in the rendered crontab above: read one of them.
- **The review tick follows the cycle.** It is rendered at
  `schedule.review_offset_minutes` (29) past `CYCLE_MINUTE`, mod 60, at
  `schedule.review_hour` (03:00) — so moving a cycle moves that node's daily
  review with it, and the two stay a half hour apart within the node. Nothing
  else in the crontab moves: the heartbeat, both state-sync directions and the
  log rotation are fleet-wide values from `config.json`, identical on every
  node.

Both of those, and the schedule keys generally, are tabulated in the
[configuration reference](../../docs/reference/configuration.md#configuration). They live in the image, so changing
one is a pull request and an image roll, not an `.env` edit — which is the
reason `CYCLE_MINUTE` exists as a per-node override at all.

### Spreading the fleet across the hour

The hash default is deliberately arbitrary, because any spread beats none:
every active node spends the same Claude account and pushes to the same repos,
so nodes that fire together collide on quota and on refs for no gain.
Arbitrary is not the same as even, though, and once nodes share hosts it is
worth dealing the minutes out by hand:

- Put `60 / N` minutes between consecutive cycles — with four nodes, one every
  quarter hour.
- Then walk that ring **alternating hosts**, so the nodes sharing a machine end
  up as far apart as the ring allows. Two nodes on one host at `:06` and `:36`
  leave it a clear half hour between cycle starts; the same two at `:06` and
  `:21` leave it fifteen minutes and then forty-five idle.
- Finally, nudge the whole ring off the five-minute marks. The heartbeat and
  `state-sync push` lines both run `*/5`, so a cycle starting at `:05` starts
  on top of two of its own node's other jobs; one minute later it does not.
  They are light and the mirror lock arbitrates when they do coincide, so this
  is a refinement rather than a fix — but it is free. Minute `:19` is the log
  rotation, and minute `0` is excluded outright.

The four-node, two-host fleet this repo runs is therefore:

| Minute | Host | Node | `.env` |
| - | - | - | - |
| `:06` | WSL laptop | `ockham-container` | `~/poetic-node-1/.env` |
| `:21` | Hetzner VM | `poetic-2` | `/opt/poetic-node-2/.env` |
| `:36` | WSL laptop | `ockham-2` | `~/poetic-node-2/.env` |
| `:51` | Hetzner VM | `poetic-1` | `/opt/poetic-node/.env` |

What the spacing buys is a lower *peak*, not less total work: each start burst
— a fresh clone, a `claude` process, the first stage's tokens — lands on a host
that is otherwise quiet. It does not stop cycles overlapping, and is not meant
to. A cycle can and does run past the hour, so a host with two nodes can have
two running at once whatever their minutes; what bounds it is the per-node
lock, which keeps any one node to a single cycle and lets the tick it would
have collided with pass by.

One overlap the spacing cannot remove, worth knowing rather than chasing:
`review_offset_minutes` is fleet-wide, so on a host whose two nodes sit exactly
30 minutes apart, one node's review tick lands one minute before the other
node's cycle (`03:05` and `03:06` here, `03:35` and `03:36` again). It is
cheap on almost every day, because a review exits early unless
`repository_review.defaults.min_days_between_reviews` (or a repo's own override)
has passed for the repo it would review. The
fleet-wide fix, if it ever stops being cheap, is `review_offset_minutes: 15` in
`config.json`, which on this four-node ring interleaves reviews exactly between
cycles on both hosts — at the cost of halving the gap between a node's own two
pipelines. Note also that an offset of 29 lands the reviews *on* the
five-minute marks the cycles were nudged off (29 past `:06` is `:35`). That is
the same light contention, once a day, on a tick that most days does nothing —
worth knowing, not worth solving.

### Taking a node out of service

```bash
docker compose down            # keeps the volumes — the node can come back
docker compose down -v         # discards them, including the Claude login
```

`down -v` on the active node loses nothing the fleet needs — its state was
published at the end of its last cycle — but it does mean a fresh Claude login
when it returns.

### A second node on one host

Two stacks share a machine happily — it is how a second active node is soaked
before any VM exists. The one rule: a different `COMPOSE_PROJECT_NAME`, or the
two stacks silently share volumes and fight over one identity.

```bash
mkdir ~/poetic-node-2 && cd ~/poetic-node-2
# compose.yaml + .env as in "Bring up a node", then in .env:
#   COMPOSE_PROJECT_NAME=agent-ops-2   # distinct volumes — non-negotiable
#   AGENT_OPS_PROJECT_DIR=$HOME/poetic-node-2   # THIS directory, not the first's
#   NODE_NAME=<host>-2                 # its own name, its own state branch
#   GH_TOKEN=<its own PAT>             # one token per node, so one node can be revoked
#   DASHBOARD_PORT=8789                # the first node has 8787
#   ROLE=standby                       # promote only after the checks below
docker compose up -d
docker compose exec scheduler claude   # OAuth path only — skip if ANTHROPIC_API_KEY is set in .env
```

`AGENT_OPS_PROJECT_DIR` is the one variable where copying the first stack's
`.env` is actively wrong: it names the directory whose `compose.yaml` that
stack's reconciler replaces, so the first node's path here would have the
second node reconciling the first node's file.

Before setting `ROLE=active` on the newcomer: `docker compose images` in
**both** directories — the two nodes must run the same image digest (a claim
scheme only arbitrates between nodes that share it); then watch the fleet
strip on either dashboard until the new node's heartbeat shows. `CYCLE_MINUTE`
can stay unset to begin with — the hash default already lands the two nodes on
different minutes — but two nodes on one host is exactly the case where the
arbitrary default is worth replacing with a chosen one: see [Spreading the
fleet across the hour](#spreading-the-fleet-across-the-hour).

---

## When it misbehaves

| Symptom | Cause | Fix |
|---|---|---|
| A service restart-loops with `... is not writable by agent` | A volume created by an older image, or bind-mounted from another uid | `docker compose down -v` if losing it is acceptable, or rebuild with `--build-arg PUID=<owner>` |
| A fresh node's first `up` aborts with `mkdir … /cycles: file exists` | Two services seeding the same new `state` volume at once — the current `compose.yaml` prevents this by starting the dashboard after the scheduler, so you only see it on a compose file fetched before that fix | `docker compose down -v`, then `docker compose up -d scheduler` before `docker compose up -d` |
| Every cycle fails at its first stage | Claude was never authenticated on this node | Step 4 above |
| Every stage fails at once, and its `<stage>.out.stderr` says `sudo: a password is required` or `effective uid is not 0` | The scheduler cannot start a process as the stage user (requirement 45e): the container was started with `no-new-privileges`, or as a user other than `agent` | Start it as this `compose.yaml` does — no `security_opt: no-new-privileges`, no `user:` override; `doctor.sh`'s "Stage boundary" section says which |
| `doctor.sh` fails with `a stage can read the key …` | That App key file is readable by more than its owner on the host, and a bind mount keeps the host's mode | `chmod 600` the key on the host, owned by uid 1000, then `docker compose up -d` |
| `WARNING: GH_TOKEN is unset` | No token in `.env` | Add it; this node can otherwise neither read nor push anything |
| `agent-cycle: ERROR: GIT_USER_NAME and/or GIT_USER_EMAIL is unset` in the cron log | No git identity in `.env` — checked by the cycle itself, not the container, so this only appears once an active node's next tick tries to do real work | Add both to `.env` and `docker compose up -d` to pick them up; the next tick will use them |
| `cannot clone …agent-ops-state` | The token cannot read the private state repo | Widen the token's repository access |
| `gh auth status` says the token is invalid, but the same token works on the host; `git clone` resets; `claude` hangs | The bridge MTU exceeds the host's egress MTU — full-sized packets vanish, so every TLS handshake fails while DNS and plain HTTP still work | Set `DOCKER_MTU` in `.env` to the host's egress MTU and `docker compose up -d` |
| The cycle line only ever says `skipped — this node is standby` | Working as intended on a standby | Set `ROLE=active` on any node that should spend — several may be |
| A cycle logs `claim-lost` and moves on | A peer node won that item's claim | Working as intended — the next candidate (or the next cycle) picks different work |
| A cycle died mid-run around an image update | Something recreated the scheduler while a cycle was running, and that kills the whole process group. watchtower no longer does this — the pre-update hook defers its roll — so the culprit is a manual `docker compose up -d`, `restart`, or `down`, none of which consult the hook | Nothing to repair: the lock is taken over as stale next hour and the claim GC releases anything it held, though an orphaned clone under `workspace_root` and any branch already pushed are left behind. Run `--status` and wait for a running cycle to finish before any manual recreate |
| A node has stopped taking new images, and `docker compose logs watchtower` shows `deferring this update` every poll | The pre-update hook is doing its job — a cycle really is in flight — or a lock is being held by a live process that is itself wedged. If the message says `written by container`, the deferring container is honouring a lock it cannot liveness-check (the dashboard reading the scheduler's, or a lock left by a crashed cycle): that clears when the writer releases it, the next cycle takes it over (within the hour), or it goes stale | None of these needs a fix: the hook stops honouring a lock once it passes `lock_stale_after` (4h for a cycle, 6h for a review), so the roll lands by then at the latest. To roll now, `--disable 'reason'`, wait for `--status` to read idle, `docker compose pull && up -d`, then `--enable` |
| `watchtower` exits at start with `Only schedule or interval can be defined, not both` | `.env` sets `WATCHTOWER_SCHEDULE` without clearing `WATCHTOWER_POLL_INTERVAL` | They are mutually exclusive. Either drop the schedule, or add a bare `WATCHTOWER_POLL_INTERVAL=` line beneath it — an empty value does not count as set |
| The dashboard URL times out | The page is only ever reachable on the host's loopback: over the tailnet on the `tailnet` profile, at `http://127.0.0.1:$DASHBOARD_PORT` on the `local` one. From another machine, neither answers by design | Browse it from the host itself, or use the `tailnet` profile and browse the node's tailnet name |
| `Bind for 127.0.0.1:8787 failed: port is already allocated` on the `local` profile | Something already holds that port on the host — a second node's stack, or on the laptop the legacy SysV dashboard | Set `DASHBOARD_PORT` in `.env` |
| Nothing happens on any node | The shared switch is set | `--status` to see the reason, `--enable` to clear it |
| A node's card shows `compose drifted` or `compose unverified` | Its `compose.yaml` has fallen behind the repository — a merged compose change was never applied there (`drifted`), or the file is too old even to carry the mount the check reads (`unverified`) | The ritual in [Keeping the compose file current](#keeping-the-compose-file-current): wait for idle, re-fetch `compose.yaml`, `docker compose up -d`; `./check-node-compose.sh` to verify, containers included |
| A node's card shows `reconcile applying` for more than a few minutes | Its reconciler installed the merged `compose.yaml` and started the sibling container that recreates the project, and nothing has settled the verdict since. The reconciler's own container is replaced by that recreate, so the ordinary case clears on the next tick; a standing one means the successor never ran | `docker compose exec reconciler cat /home/agent/.local/state/poetic-agents/compose-apply.log` for what that apply printed, then `docker compose ps` and `docker compose logs reconciler` on that host; `docker compose up -d` from the stack directory finishes the apply by hand, and the next tick then records `reconciled` |
| A node's card shows an amber `image behind` | The registry's newest image has existed longer than `image_behind_grace_hours` and this node still has not adopted it — a normal deferral has outlived the grace period this page gives it | See [Is this node on the newest image](#is-this-node-on-the-newest-image): `docker compose logs watchtower` for whether it is still polling, `./check-node-image.sh` to re-check directly |
| A node's card shows `image unverified` | The registry could not be reached from inside the node, or (only right after this check first rolls out) its heartbeat predates it | Usually resolves on its own within a few heartbeats; `./check-node-image.sh` names the reason if it does not |
| A container disappears and comes back, and `docker inspect --format '{{.State.ExitCode}}'` says **137** | The OOM killer took it: the service outgrew the `mem_limit` `compose.yaml` gives it. The ceilings carry roughly 5x headroom over measured usage, so this means either genuine growth in what a stage reads or a leak worth finding | Raise that service's `AGENT_OPS_*_MEMORY` in `.env` and `docker compose up -d`. Do not remove the limit — an unbounded container on a small host takes the *host* down instead, which is the failure the ceiling exists to convert into this one. `docker stats` shows current usage against the ceiling in force |
| `watchtower` crash-loops (`Restarting`) with `client version 1.25 is too old. Minimum supported API version is 1.40` | The unmaintained `containrrr/watchtower` image defaults to an ancient Docker API version that a modern daemon (Docker 25+, e.g. a fresh Ubuntu 26.04 host) rejects — so the node stops auto-updating and drifts off the fleet digest | `compose.yaml` now pins `DOCKER_API_VERSION` (default `1.40`) for watchtower; a node provisioned before that needs its `compose.yaml` re-fetched, then `docker compose up -d watchtower`. Override the version in `.env` only if a daemon needs a different one |

---

## Unattended bring-up

`cloud-init.yaml` in this directory performs steps 1–3 on a fresh Ubuntu VM.
Fill in the two secrets before you paste it as user-data; step 4's logins
(Claude's, and the xAI subscription's where this node runs one) are
interactive and have to happen afterwards over SSH.
