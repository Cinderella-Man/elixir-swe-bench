# Running and developing the application

## Deployment

Use Docker Engine and Docker Compose on Linux x86-64. Start with `docker compose up --build -d`, then open `http://localhost:4000`. Set `PORT` to select another local port. `compose.yaml` fixes the project name, so the data volume is `elixir-agent-benchmark_benchmark-data` whatever the checkout's folder is called; renaming the folder keeps the same runs, releases and caches. The application and all preparation tools live in the container; the host does not need Elixir, Node, Git, PostgreSQL or ClickHouse installed to run an existing checkout.

Cold preparation needs internet access and enough disk for the active historical application builds. Missing baselines prepare in ascending GitHub PR-number order within each repository/runtime family. This orders PR creation, not merge ancestry; actual build and migration compatibility is still verified. An earlier seed may prepare outside the lookahead window before the first case, but it is not qualified or given a workspace until needed. Exact cached baselines bypass ancestry. Once the first attempt begins, a bounded window of upcoming cases qualifies in the background. Attempts start in inventory order. A run's **Parallel attempts** setting (1 by default, at most 8; [ADR 0014](adr/0014-run-a-runs-attempts-in-parallel.md)) bounds how many run at once, how many waiting workspaces are held and how many graders check saved submissions alongside later attempts; a submission waiting for a free grader pauses new attempts. Keep it at 1 for a model on a single local server, and for any run whose elapsed times matter: above 1, no times are recorded. The first generation request contains the actual ticket. Valid image and control records are reused. The controller never starts or changes the model server.

Case sources must pin [prepared branches in the user's forks](prepared-fork-sources.md). Source preparation is committed once, while dependencies, compiled assets and database baselines remain validated runtime artifacts. Inspect and reuse existing fork branches before migration, and bind qualification/model evidence to the exact prepared image and source tree. Check both `Eab.Runs.snapshot()` and standalone retention leases/cache activity before recreating a controller; an idle run manager alone does not establish that qualification has finished.

`EAB_PREPARE_AHEAD` controls the preparation window (default `4`, allowed `1`–`12`); `EAB_PREPARE_WORKERS` controls concurrent preparation jobs (default `2`, allowed `1`–`4`). Set these when starting Compose. Preparation includes fixture qualification, which can start database services; these counts are separate from the active Pi, waiting workspace and grader. Existing per-container CPU and memory ceilings still apply, and dependency compilation uses two Erlang schedulers. These are concurrency limits, not a host-wide CPU or RAM reservation. Reduce preparation workers on a shared Docker host. The design assumes a remote model server, though local endpoints still work.

The website is the only user interface. Build, test and Docker lifecycle commands below are developer/deployment operations, not a second benchmark CLI.

## Model endpoints

Enter the server root, optionally with a trailing `/v1`. Credentials must use the API-key field rather than URL user information. The application reads `/health`, `/v1/models` and `/props`, and for Project Maya also `/v1/status` and `/settings`; discovery does not generate model output. API keys stay in memory and must be re-entered after a browser/application restart. Connection errors are shown in the website.

llama.cpp must support tools, `/props` and the non-generating `/v1/chat/completions/input_tokens` route. Generation uses `/v1/chat/completions`. Configure the server with a suitable chat template and sufficient per-slot context. The [server API](https://github.com/ggml-org/llama.cpp/blob/8bb3cf0d216a5ae48360179f2931daf284be4d01/tools/server/README.md) defines these routes.

Stock Strata support uses `/v1/messages/count_tokens` and `/v1/messages` with text, automatic tools and full thinking/tool history. Input accounting is `input_tokens + cache_creation_input_tokens + cache_read_input_tokens`; Strata 0.2 reports a fresh prompt as one input token plus cache creation. The adapter follows the [v0.1.43.1 source contract](https://github.com/Niko1221/Strata/blob/a0116b2782a5b82622358c04a06496485d12b2d6/serve/server.py) and [v0.2.2's usage split](https://github.com/Niko1221/Strata/blob/011c9e600a93bbc9fd451c563501b5831c32bbca/serve/server.py); each actual Pi request is counted before generation and checked against reported usage afterward. Strata 0.2's count route fell short of the prompt its generation reported by 88 to 370 tokens on every call past 85% of a 262,144-token context (seen on 2026-12-05, after 222,770 tokens and from 223,103 on), which ended 17 attempts of three runs as evaluation errors. Past 85% of its context Strata renders a request that does not ask for thinking again with thinking off (its issue #6460, meant for Claude Code's compaction), and its count does not; an Inkling rerun thought in 94 of its 194 calls below 85% and in none of its 50 calls above it. The gateway leaves the thinking level to the server's preset, so since 2026-12-07 a Strata run whose thinking is declared on, or at a level, asks for thinking with an empty `"thinking": {}` in every request, counted and generated alike: Strata then keeps thinking past 85%, and nothing else changes, since its own level, budget and shared settings still apply as they do to a request with no thinking field. A run declared off, unknown or as the server's default sends no thinking field. Before that, a call past 85% ended in an evaluation error until 2026-12-07 and was answered without thinking on that day's earlier code. Since 2026-12-07 a server's own figure for the prompt it read is the call's record whenever it differs from the count, for every server as for Project Maya below: the usage file keeps the gateway's count beside it as `counted_input_tokens`, the activity log names the call, and the attempt goes on. Once a server has read more than it counted, the attempt's later replies leave room for the largest such shortfall, so a reply still fits the context. A server that refuses a prompt for leaving too little room for an answer ends the attempt as a full context does (`context_budget`), and its patch is graded: Strata answers "prompt is too long" when less than 1,024 tokens of room remain, llama.cpp an `exceed_context_size_error`. Any other refused request is an evaluation error whose message keeps the start of the server's answer.

Project Maya, a Strata fork with its own server, is recognised by its `/health` (its model label and version, no `service` field) and confirmed by `/v1/status`; its `/props` may name a Strata build, so it is told apart before Strata. It has neither counting route above. Generation uses `/v1/chat/completions`, as with llama.cpp, and each request is counted first with the non-generating `/api/tokens`, which renders a chat request's prompt as generation does; a count Maya marks approximate (a picture in the prompt) is refused. Maya's loop guard stays on, as the model host keeps it (user decision, 2026-11-19): when a conversation repeats itself it may add a note after a repeated tool result, leave repeated rounds out of the prompt, or answer a call the model keeps repeating itself, so a Maya run's results include its interventions. Such an edit happens after the count, so the prompt Maya reports reading is the call's record, and its usage file keeps the gateway's count beside it as `counted_input_tokens`; the activity log names each such call. Other servers' differences are recorded the same way (see Strata above). Because an edit may lengthen the prompt, a call bounded only by the context, with the window at Maya's whole context, sends no `max_tokens`: Maya fills the room after the prompt it reads, less the same 8-token margin, and that room bounds the reply's accounting. Maya applies the Chat settings it shares with every client to requests that leave them out, but its count does not apply a shared thinking level and a shared reply limit would cap those replies, so connecting refuses a server whose shared settings set either; set the level in Maya's run config instead. Its run-config thinking level and sampling defaults come from `/health` and are recorded as the server's preset. Maya also re-uses a Qwen3.x model's own token ids for its earlier answers, which can make its count of a prompt differ from the gateway's in the same way. The adapter follows the [v1.1.67 source contract](https://github.com/mw00/project-maya/blob/56b5216ab4464ac41c26b1be32eb63b98de53d0a/serve/server.py).

Advanced settings control the context size and the seed. Model and tool calls and generated tokens are unlimited; Pi can continue until it finishes or the conversation fills the context window ([ADR 0016](adr/0016-limit-local-attempts-by-the-context-window-only.md)). There is no attempt-wide wall-clock cutoff, so a model that loops through small tool calls can run for hours before the window fills; stop the run if that happens. In a release that declares token allowances ([ADR 0021](adr/0021-give-each-case-a-token-allowance.md)), each attempt also stops at its case's allowance and then counts as failed; the dashboard needs no setting for it. Individual model requests and setup/grading commands retain their watchdogs, and Stop run remains available. Sampling/template behavior otherwise follows the server's recorded defaults. Changing model or serving settings during a run invalidates it. A server reporting a model alias is not proof of an exact model artifact; hashes and missing properties are not guessed.

Temporary connection failures retry within the current request up to five times, waiting 1, 2, 4, 8 and 16 seconds. Each retry appears in the case activity log, and Stop run cancels pending retries. Metadata and token-count requests may retry timeouts, closed/reset connections, refused connections, DNS lookup failures and unreachable networks/hosts. Generation requests also retry these transient errors when the HTTP adapter confirms connection establishment failed before sending the request. The controller observes connection/send events in the requesting worker, without collecting timing measurements. Refused connections, DNS lookup failures and unreachable networks/hosts remain safe to retry even without those events. A timeout or lost response after sending, or a timeout whose stage is unknown, may mean generation already started, so replaying it could duplicate model work and invalidate accounting. HTTP errors (including authentication failures), malformed replies and accounting failures are not retried. Exhausting retries preserves the final connection error and marks the case errored; a successful reconnect continues the same Pi attempt with unchanged budgets.

## Containers and persistence

Compose mounts the local Docker socket into the trusted controller only. The controller uses host networking to reach a server bound to `127.0.0.1`; the web listener binds only to loopback. Fixture containers retain network isolation and never receive the Docker socket. A small Node transport wrapper launches the pinned Pi CLI in each problem container and forwards its HTTP requests over `docker exec` JSON lines. The Elixir controller alone talks to the configured endpoint. The wrapper contains no agent logic; Pi manages prompts, history and tools. PostgreSQL and ClickHouse share an otherwise offline network namespace with their corresponding attempt.

Run artifacts, session secrets, image identities, build seed records, fixture controls, pristine source snapshots and build contexts live in `/data`, persisted by the `benchmark-data` volume. Docker images, build layers and BuildKit package caches live in the host Docker daemon's storage; preserving `/data` alone does not preserve them. The website provides individual artifact downloads. Protect and back up the volume; `docker compose down` preserves it. Do not delete the volume if its results are needed. New project build output is saved under `/data/build/projects/<input-hash>/build.log`, with toolchain construction in `toolchain.log`; the runtime record references its log, and each case's activity log records preparation failures.

Preparation has independent content-addressed project, database and Pi records in `/data/cache/`. A matching record validates that its Docker images still exist, then skips its build/bootstrap work. A Pi update does not invalidate the project or databases. Missing components rebuild automatically when Run is clicked. On a project rebuild, source snapshots are reused by repository and exact revision. The controller builds or reuses an installed toolchain image, then selects a completed pristine build seed with the same repository, toolchain image identity, runtime settings and build policy. The seed may come from any compatible completed PR. The scheduler builds missing earlier baselines first within a runtime family; Pi still follows the frozen inventory order. Baseline construction and qualification share the configured worker limit. Logs name the seed case and revision, or explain that no compatible seed exists.

Source exports verify the requested commit and the case's recorded broken tree, exclude upstream Git history, and keep tracked files even if `.gitattributes` marks them `export-ignore`. An archive receipt binds repository, tree and archive checksum; an intact cached export works without contacting upstream. A missing receipt causes a fresh export; a corrupt archive or mismatched receipt is rejected. Cases with submodules need an explicit export contract and are rejected for now. The new exporter identity causes a one-time invalidation of older project preparation; it does not run again on valid exact-case hits.

The new revision replaces the seed's source, removing deleted files and obsolete generated assets while preserving unchanged source mtimes, dependency worktrees and Mix build state. Mix fetches changed dependencies and compiles stale code. Changed dependency identities/options invalidate their compiled output and that of dependent packages, including native objects left in their worktrees. Changes to project compilation settings or the configuration tree conservatively discard compiled output and dependency worktrees. Removed dependencies are cleaned. A fresh final image stage contains only the reconciled workspace, fresh initial Git commit and preparation metadata; it does not inherit the old revision's source layers. Pi is attached afterward. Every rebuilt case still needs its own valid qualification receipt before Pi starts.

Fixture builds disable BuildKit's per-invocation provenance attestations so cached toolchains retain stable image identities on Docker's containerd image store. The benchmark still records exact source revisions, build inputs and image identities in its own runtime artifacts.

Hex tarballs and npm package downloads use shared, locked [BuildKit cache mounts](https://docs.docker.com/build/cache/optimize/#use-cache-mounts). These remain useful across toolchain changes and compilation invalidations. The Hex lock is released before dependency compilation, so independent preparations can compile concurrently. The controller image includes the Buildx plugin and uses the local Docker builder. The generated recipe and seed helper are hashed automatically; this change causes a one-time rebuild of older preparation records. Missing seed images fall back to cold preparation. Images, seeds, layers, downloads and snapshots are retained locally; there is no remote cache publication or automatic pruning.

Only pristine source and preparation artifacts are reusable. A seed is published atomically after a successful image build, using an immutable image identity and content-addressed tag; concurrent builds copy completed images into independent workspaces. Agent writes, reference repairs, grader overlays and database changes from attempts never feed back into preparation caches. Missing or changed inputs rebuild the affected components and requalify where necessary before Pi starts.

Plausible's default baseline runs the original source's `mix ecto.create --quiet` and `mix ecto.migrate` once. Persistent service data is relocated outside the stock images' Docker volumes to `/opt/eab-state`, validated, and captured only after clean service shutdown. Both database images must exist before the baseline record is published. Each Pi/grading workspace then starts new services with independent writable layers, with a fresh ClickHouse server UUID. Livebook uses its prepared project image and fresh process-local state. A case that tests installation/migration behavior must explicitly declare `"baseline": {"mode": "fresh"}` and its setup contract.

Database seeds require matching engine digests, installed toolchain, bootstrap policy, configuration/data/dependency inputs and an unchanged ordered migration prefix. Migration helpers are fingerprinted conservatively; opaque calls include all application source. New cross-repository migration dependencies reject forward reuse. A compatible completed seed applies only missing migrations; otherwise a family initializes from empty engines. Before extending eight capture generations, a shallow checkpoint copies the state onto its engine/layout base. Exact baseline hits never traverse this ancestry. This is conservative compatibility, not a guarantee that every consecutive PR can share a database seed.

This implements the proposed "prepare one PR, update source/dependencies, migrate, save the next" approach through immutable forks. Preparation selects an available compatible seed; it does not mutate a live Pi workspace or run `git pull`. A cold first case can require earlier missing baselines in its runtime family. Those prerequisites save artifacts to disk; only the lookahead window runs fixture checks, and at most one extra Pi workspace stays live. Failures in an earlier seed are recorded without preventing later cases from attempting clean preparation. PR-number order is a reuse hint, not proof of migration compatibility.

Warm planning validates component metadata and inspects image availability in batches of at most 200 unique images. It does not bootstrap a workspace. Migration identity construction parses each source file once and shares the dependency graph across migrations; cyclic and opaque dependencies remain conservative. These are implementation properties, not measured speed claims.

Changing the migration scanner refreshes database analysis from the verified source archive while retaining an exact matching application image. Every other build input must still match, including source, environment patch, toolchain policy, Docker recipe and exporter. Changed database identities still select or prepare their own baseline and invalidate affected controls; this exception never reuses stale migration analysis.

Qualification receipts live in `/data/qualifications/` and cover the baseline, relevant checks and evaluator. Pi, model and descriptive ticket changes do not repeat fixture controls. Existing cases require qualification matching this baseline contract; older raw-service records are not silently treated as prepared snapshots. The later [task-quality audit](verification/task-quality-audit-2026-10-14.md) validated matching original controls for all twelve cases, but also found acceptance gaps and a reference defect in Plausible 6300. The earlier [interrupted-job record](validation-2026-10-14.md) remains historical evidence. Test aliases may still check for pending migrations when tests execute, and service/process startup still occurs. No startup-time claim has been measured on this shared machine.

Protocol `elixir-agent-benchmark-v3` historically promoted eleven cases with stronger acceptance checks and semantic Erlang diagnostic assertions. Plausible 6300 was retired because its reference fails the timezone contract; v4 later excluded 6441 and 6763. Current membership comes from folders under `cases/`, including later admitted additions, and each frozen release records its exact set. The original twelve-case v2 fixtures remain under `verification/task-quality/original/`. Existing scores keep their recorded protocol/source versions. See the [promotion verification](verification/task-quality-promotion-2026-10-14.md) and [prepared-fork audit](../verification/prepared-forks-2026-10-20/README.md).

Preparation, workspace, Pi and grading failures become case errors without interrupting unrelated active work; remaining valid cases continue in inventory order, and any error prevents a final score. Stopping or restarting does not silently retry failures. Stop drains preparation, workspace, Pi and grading workers, including their subprocesses, before removing owned containers. Saved submissions awaiting grading are marked cancelled or interrupted alongside active attempts. Startup retries cleanup of containers left by an interrupted process, using this installation's ownership labels. Unrelated containers, volumes and images are never pruned. A cleanup failure blocks new runs until cleanup succeeds or the application is restarted after fixing Docker access.

## Releases, recovery and evidence

New runs freeze case fixtures, inventory order, controller/evaluator identity and Pi identity in `/data/releases/<hash>/`. Their experiment identity adds the declared endpoint/model profile, effective settings and offline network policy. The exact prepared image/database/source identity is saved per case and sealed into its submission receipt. Model provenance remains server-reported: an unchanged alias is not proof that a server still hosts identical weights.

After stopping or restarting, wait for cleanup, reconnect the same model, restore the same advanced settings, select the interrupted run and click **Resume unfinished cases**. Resume does not require unchanged benchmark code ([ADR 0011](adr/0011-publish-three-run-series.md)): the cases, fixture files, harness, model and settings must match, and the run records each code version it ran under. Completed passes and failures are reused only after their submission and grading checksums verify. Evaluation errors stay visible and are not retried by resume. To run cases again inside the same run, whatever their outcome, connect the model the run used, tick them in the run's case list and click **Rerun N selected**. Each starts from scratch with the run's own settings and seed, whatever the advanced settings say; its earlier attempt moves to `prior-attempts/<case>/<generation>/` as an unfinished one does (a completed case's completion receipt with it), the new result takes its place in the run's score, and the run's saved logs list the earlier attempt and its outcome under `archived_attempts` in `run-summary.json`. Unfinished cases resume with them. A run that is running, still being cleaned up or already on the results page offers no checkboxes. A sealed submission goes back to grading without new Pi calls. Unsubmitted work moves to `prior-attempts/<case>/<generation>/` before a fresh attempt starts; prior usage and evidence remain recorded. Different cases, fixtures, harness, model, settings or prepared environment require a new run. Historical records without sealed checkpoints cannot resume.

To run one case again, connect the model it was run with, then use either of two buttons:
- **From a published series:** open **Run series**, click **Load run series**, pick the case in that series' card (cut-off cases come first) and click **Run this case again**. This needs only the repository's `results-page/results/`, so it works from a fresh checkout whose history is empty.
- **From this installation's history:** open a stopped run, expand the case and click the button there.

Either way, the rerun uses the source run's settings and seed, but has no per-reply cap and, on a local server, no generation budget ([ADR 0015](adr/0015-drop-the-per-reply-token-cap.md), [ADR 0016](adr/0016-limit-local-attempts-by-the-context-window-only.md)). A run of an earlier benchmark release, such as the archived v5 series, cannot be rerun this way. It starts a new one-case partial run and leaves the source untouched. The start is refused if any of these differ from the source: the case's fixture files, the harness, the model artifact, its chat template or sampling defaults, or the settings. The server build, slot count and hardware may differ. Partial runs are never published or scored, so a rerun's outcome is merged into a series by hand.

Raw grading output lives in each case's `grade.json`; `attempt.json` contains compact scoring checks. The run record and history index contain compact outcomes and artifact references, not full logs. The website shows named expected/observed failures, bounded excerpts and fixed evidence links. History uses pages of 20 runs and case results pages of 25. The filesystem history index reads small summaries; it is not yet a database index for arbitrarily large histories. Corrupt run records appear individually without overwriting their original evidence.

## Retention and disk space

Completed baselines remain retained across model runs and controller restarts. **Retained preparation** previews explicit removal for one case or unreferenced project/database/Pi artifacts. Removal rechecks the preview, protects shared seed ancestry and references, and refuses to operate while runs, preparation, workspaces or cleanup hold leases. It removes only application-owned tags without force. Images Docker cannot remove remain recorded, with the reason shown. Engine images, layouts, source exports, package caches and BuildKit layers are not pruned by this control. Counts are references, not estimates of unique storage usage.

`EAB_CACHE_MIN_FREE_GB` defaults to `5` and blocks new missing-component builds below that reserve; valid hits still work and no warm corpus is automatically evicted. This checks the controller data filesystem. When Docker stores images on a different filesystem, mount an accessible path from that filesystem into the controller and set `EAB_DOCKER_STORAGE_PATH` to that mounted path using a Compose override. Without that configuration, the controller cannot assert the Docker daemon's free space. A pre-build reserve check is not a reservation of all future build space, especially with concurrent jobs.

Deleting images outside the application is detected as missing cache state. Deleting `/data` loses receipts, releases and run evidence even if image layers survive. Back up both persistence domains if required.

## Running with no internet

Preparation needs the internet; a prepared machine does not. Attempts and grading already run in containers with no network, and only the controller talks to the model, so once every case is prepared a run contacts no registry, Git host or package server. This covers local model servers only: ChatGPT and Claude need their hosted services.

Prepare on the machine that will run the benchmark, while it is still online:

1. Install Docker, clone this repository and run `docker compose up --build -d`.
2. Open the website and click **Prepare all cases** under **Offline readiness**. Each missing case is downloaded and built, gets its Pi image and has its fixtures checked. No model is needed. Finished cases stay prepared, so you can stop and click again, including after fixing a failure. Failed cases are listed with the end of their error; full build logs are under `/data/build/`.
3. Wait until the panel says every case is ready. **Check again** repeats the read-only check, which finds records missing from `/data`, images missing from Docker and qualifications that no longer match.
4. Add `EAB_OFFLINE=1` to `.env` and run `docker compose up -d`.
5. Disconnect the internet.

Prepared images and `/data` survive a reboot, and Compose restarts the controller. One installation's 20 cases held about 24 GB of images, estimated from layer history, plus 1.2 GB of source archives. Build cache comes on top during a cold preparation, so allow about 100 GB free.

Offline mode refuses to start, resume or repeat a run whose cases are not all ready, and names them, so a missing part cannot stop a run halfway and cost it its final score. Any preparation step that would have to build or download stops with an error instead, and cached state cannot be removed, because it could not be rebuilt. **Prepare all cases** still works for parts that need no network, such as repeating fixture checks.

While disconnected:

- Use `docker compose up -d`, never `--build`, which may contact registries.
- Do not run `docker system prune -a` or `docker image prune -a`. Prepared images have no running container, so these commands delete them.

After `git pull`, a Pi update or a case change, reconnect, remove `EAB_OFFLINE`, run `docker compose up --build -d` and click **Prepare all cases** again. Changed benchmark code can invalidate project images and qualification receipts, and only a rebuild with internet can replace project images.

### Direct cable to the model host

Give each end a static address with no gateway, for example `10.77.0.1/30` on the benchmark machine and `10.77.0.2/30` on the model host. The controller uses host networking, so Compose needs no change.

The model host must listen on that address, because Tailscale Serve cannot be relied on without Tailscale's coordination service. Either bind the server to `0.0.0.0`, or keep it on `127.0.0.1` and forward `10.77.0.2:<port>` to it. Do not bind it to the cable address alone: the memory collector needs a listener it can reach on `127.0.0.1:<port>`. Check that the serving stack itself starts without internet; it is not part of this repository.

Enter the server as an IP address, such as `http://10.77.0.2:8080`, because the cable has no DNS. The address is part of the experiment identity, so a run started through Tailscale cannot resume over the cable. New runs still join the same run series, which ignores the endpoint.

The website listens only on the benchmark machine's loopback. Use a screen on that machine, or tunnel to it from the other end of the cable:

```sh
ssh -L 4000:127.0.0.1:4000 <user>@10.77.0.1
```

### Memory collection over the cable

Tailscale SSH has the same dependency, so give the collector a dedicated key for the model host's ordinary `sshd`. A local model's run needs memory collection ([ADR 0025](adr/0025-let-runs-from-several-machines-join-one-series.md)): a host left out of `EAB_MEMORY_HOSTS`, or listed without working SSH, stops its runs from starting.

Create the key on the benchmark machine and print its public half:

```sh
docker compose exec benchmark sh -c 'mkdir -p -m 700 /data/memory && ssh-keygen -t ed25519 -N "" -C eab-memory -f /data/memory/id_ed25519 && cat /data/memory/id_ed25519.pub'
```

On the model host, add it to `/root/.ssh/authorized_keys`, limited to the collector:

```text
command="/srv/elixir-agent-benchmark/memory-collector/bin/eab_memory_collector eval 'Eab.MemoryCollector.CLI.main()'",restrict ssh-ed25519 AAAA… eab-memory
```

Record the host key, then compare its fingerprint with `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the model host:

```sh
docker compose exec benchmark sh -c 'ssh-keyscan -t ed25519 10.77.0.2 >> /data/memory/known_hosts && chmod 600 /data/memory/known_hosts && ssh-keygen -lf /data/memory/known_hosts'
```

Set these in `.env` and run `docker compose up -d`:

```dotenv
EAB_MEMORY_SSH_TARGET=root@10.77.0.2
EAB_MEMORY_SSH_KEY=/data/memory/id_ed25519
EAB_MEMORY_HOSTS=10.77.0.2
```

## Alibaba Cloud Model Studio

First check the [savings plan balance and expiry](https://billing-cost.console.alibabacloud.com/resource/spn/overview). On a new controller volume, provision **one** allowance across all Model Studio regions, workspaces, keys and runs, including single cases, reruns and resumes. Use the smaller of the remaining allowance and 5,000 US cents. Replace the example UTC cutoff with a time safely before the plan expires.

```sh
docker compose exec -T benchmark bin/eab rpc 'Eab.ModelStudio.Budget.initialize!(5000, ~U[2027-01-01 00:00:00Z])'
```

The command refuses to overwrite an existing budget. Keep `/data/model-studio/budget.json` across restarts. A missing, corrupt or expired budget blocks generation. Never reset a budget or restore an older copy to recover an interrupted run. Reconcile any missing records and outstanding reservations with Alibaba billing before moving a budget to a new volume.

Choose **Alibaba Cloud**. Match the deployment to the workspace that issued your key.

| Deployment | Connection |
| --- | --- |
| Frankfurt · Global | In [Frankfurt Workspaces](https://modelstudio.console.alibabacloud.com/eu-central-1/settings/workspace), copy the Global workspace's **API Host**. Use its [Frankfurt API key](https://modelstudio.console.alibabacloud.com/eu-central-1/settings/api-key). Global inference can run outside the EU. |
| Frankfurt · European Union | Use the host and key of a European Union workspace. Changing the dropdown alone cannot change where Alibaba runs inference. |
| Singapore · International | Use a standard [Singapore API key](https://modelstudio.console.alibabacloud.com/ap-southeast-1/settings/api-key). The shared International host is fixed. |

The Frankfurt field accepts a workspace ID, a host such as `ws-example.eu-central-1.maas.aliyuncs.com`, or its HTTPS API base URL. Discovery and generation use the same [dedicated workspace host](https://www.alibabacloud.com/help/en/model-studio/germany-frankfurt-global). The key stays in controller memory and Pi receives a placeholder. Changing deployment disconnects the key. Reconnect after a reload.

Optionally, set a controller default with the following command, replacing the example host with your workspace's **API Host** and choosing `global` or `european-union`. This writes only the host and scope to `/data/model-studio/default-workspace.json`. It leaves the spending ledger untouched.

```sh
docker compose exec -T benchmark bin/eab rpc 'Eab.ModelStudio.Workspace.configure!("global", "ws-example.eu-central-1.maas.aliyuncs.com")'
```

Select a model and click **Connect**. Connecting queries [model metadata](https://www.alibabacloud.com/help/en/model-studio/list-models) without generating a response. The menu shows reviewed candidates for that deployment, including snapshots. A successful connection confirms catalog access. Alibaba checks inference access separately when the run sends its first request. The controller checks the model ID, function calling, context window and price tiers on connection and before generation. A missing quote, unknown price category or increase beyond the reviewed ceiling blocks the call. Requests use the OpenAI-compatible Chat Completions API.

If a call fails, open **Provider error details** in the case evidence and match the request ID or time and model in **Model logs** for that region. Pi may display a 502 around an upstream HTTP 403. Check Alibaba's [error code guide](https://www.alibabacloud.com/help/en/model-studio/error-code) before retrying. For `AccessDenied.Unpurchased`, check service activation and eligibility in the regional console. If **Some Features Restricted** reports a security check failure, follow the account notice or contact Alibaba support with the request ID. Keep the API key private. Each new inference attempt requires another reservation.

| Model examples | Dashboard reasoning choices |
| --- | --- |
| Qwen4 Max, Qwen4 35B-A3B | Off, low, high, xhigh |
| Qwen3.8 Max, Qwen3.8 Flash, Qwen3.6 Flash | Off, low, medium, xhigh |
| Qwen3.7 Max, Plus and Flash, Qwen3.5 Plus and Flash | Off, on |
| Qwen3 Coder Flash | Off |
| DeepSeek V4.1 Flash, Kimi K3 | Off, low, high, max |
| GLM 5.3 and 5.4 | Low, high, max |
| Kimi K3.1 Pro | Off, low, medium, high, max |

The menu groups [equivalent effort values](https://www.alibabacloud.com/help/en/model-studio/qwen-api-via-openai-chat-completions). Under **Run scope**, choose one unscored case to try the connection or **Full benchmark**. Both generate billable requests. Attempts run one at a time. The case token threshold includes reasoning and is checked between replies. A provider failure stops further attempts and queued runs.

Before each generation, the controller reserves the entire context window at the higher of the reviewed [input and output price ceilings](https://www.alibabacloud.com/help/en/model-studio/model-pricing). When a model is available in both Frankfurt scopes, the controller uses the higher input and output ceilings across the two. This protects the shared budget even if the scope selector differs from the actual workspace. It stops early if the reservation is unavailable. A complete stream with valid usage releases the unused portion. The controller counts all input at the full input ceiling, including [automatically cached tokens](https://www.alibabacloud.com/help/en/model-studio/context-cache), and all output at the output ceiling. It ignores discounts and free quotas. The per-call usage file records the resulting cost bound in billionths of a US dollar. Failed, cancelled and ambiguous calls keep their full reservation and are never automatically retried.

This limit covers requests through this controller volume. Alibaba's [savings plan](https://www.alibabacloud.com/help/en/model-studio/savings-plan-and-resource-package) can leave cache charges payable separately. Only text and Pi's local function tools are enabled. Explicit caching, hosted tools and web search are disabled. Keep other applications and controller volumes off the same allowance and check the account's actual charges separately.

## ChatGPT subscription connection

Choose **ChatGPT** under **Model source**, choose a saved registration if needed, and select **Continue with ChatGPT**. The endpoint is configured automatically. Use your usual sign-in method, including Google, on the hosted sign-in page. The browser returns to `http://127.0.0.1:<PORT>/auth/chatgpt/callback`; use the same computer as the controller. Choose an account-visible model and click the existing **Run benchmark** button. Connecting lists models without generating a response. Actual plan/model eligibility is established only by completed inference. Switching to **Local server** restores its entered address, credentials and run settings within the current page session.

The app follows OpenAI's [public-client registration flow](https://developers.openai.com/siwc/token-sharing-open-source/sign-in), with PKCE, state bound to the browser session, nonce and signed ID-token verification. Its own stable host ID, account/client mappings and rotating credentials live in `/data/credentials/chatgpt.json` (or `$EAB_DATA_DIR/credentials/chatgpt.json` outside Compose). The directory is owner-only and the file is written atomically with mode `0600`. Protect volume backups accordingly. These credentials are never copied into Pi workspaces or run artifacts. The browser session uses SameSite=Lax to permit the top-level OAuth return; CSRF protection remains enabled.

A saved account without plan permission stays registered, but inference is disabled. **Continue with ChatGPT** requests the required consent again. Signing out stops an active run using that account, attempts session revocation and clears local tokens while keeping the registration and host ID. If remote revocation cannot be confirmed, the app says so and links to [ChatGPT Settings](https://chatgpt.com/settings/usage). It never imports personal Codex credentials.

Subscription requests use only `POST https://api.openai.com/v1/responses`, with streaming, `store:false`, full input history and namespaced Pi functions. The native Pi OpenAI provider preserves tool-call identifiers and encrypted reasoning across calls. There is no automatic generation retry or fallback billing path. Successful output accounting requires `response.completed` with valid usage; incomplete, disconnected and quota-limited streams are evaluation errors. Request errors retain sanitized status, provider body, code, parameter and request ID in `provider-error-<step>.json` when supplied. The SSE itself retains streamed errors. These files live alongside the other exchange artifacts in the controller data directory; the latest provider error is also downloadable from the case evidence links.

Quota and eligibility errors pause further inference requests for that account. Metadata checks remain available so existing submissions can finish grading. Resolve the allowance or policy issue, then explicitly **Connect** again to clear the pause and refresh models. A quota error does not imply a particular reset time or that the whole subscription is empty. Transient refresh failures retain credentials; terminal refresh errors require another sign-in with the saved registration. Refresh rotation is serialized. Sign-in success alone cannot establish whether an account, model, region or workspace supports this preview route.

Subscription settings record `response_boundary_soft_limit` and `provider_enforced` context, with null seed, context capacity and hard response cap. Pi requires numeric bookkeeping defaults internally; its response cap is disabled and removed at the gateway, and compaction is off. Those bookkeeping values are not a claim about OpenAI's model capacity. Follow the [documented preview restrictions](https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations) when changing the adapter. `high` is the initial reasoning effort; choose `default` for provider selection or another supported level if the model rejects that setting.

Two ordinary fresh runs are the intended solvability check. Use matching model/settings and unchanged frozen fixtures, retain all outcomes, and investigate disagreement or unreasonable grader behavior. Do not use Resume as the second run or compare a generous subscription pass with a stricter local run as if their effective resource policies matched.

## Claude Code harness

Claude models on a Claude subscription run through Claude Code subagents ([ADR 0010](adr/0010-run-subscription-claude-through-claude-code-harness.md)), never through the Claude API key path.

1. Install the solver kit from this checkout into a dedicated folder that is not inside a Git repository and has no `CLAUDE.md` or `AGENTS.md` above it: `scripts/install-claude-code-kit.sh ~/eab-solver`. Pass `--url http://127.0.0.1:PORT` when the controller does not use port 4000. Reinstalling replaces the folder's whole `.claude` directory and its `.mcp.json`.
2. Open that folder in a new Claude desktop **Code** session and trust it. Claude Code ignores an untrusted folder's settings and hooks, and the controller then refuses every attempt. In that session's connector settings, turn off every connector, including **Claude Docs**. Claude Code passes every connected server's instructions to subagents, and the kit cannot remove desktop-provided connectors (`disableClaudeAiConnectors` does not reach them). The controller fails any attempt whose transcript carries instructions from a server other than `eab_workspace` and names that server.
3. On the website choose **Claude Code**, pick Opus 5.5 (`xhigh`), Sonnet 5.5 (`max`) or Haiku 5.5 (`max`), check **Validation run** for case validation, and click **Run benchmark**. The run prepares cases as usual and waits at the first workspace.
4. Type `/solve-run` in the solver session. It calls the Agent tool; the kit's hook asks the controller for the waiting workspace, refuses the call if none is ready or the kit has drifted, and otherwise replaces the whole call with the run's solver agent and frozen prompt. When a subagent stops, the hook starts a detached uploader, because Claude Code writes the last records after the hook fires and sometimes after `.meta.json` says finished. The uploader waits, for up to 120 seconds, until the transcript ends its turn (a successful `SubagentHandback` result or an assistant message without a pending tool call) and its size holds still for a second, then sends the whole transcript. After the bound it sends what exists, and the controller's truncation check fails the attempt. `test/claude_code/hook_test.py` covers this; it runs under `mix test` wherever `python3` exists. The next call starts the next case.

The kit is versioned in `priv/claude_code/kit`: one empty-bodied agent file per model with the model and effort pinned, `/solve-run`, the folder's `settings.json`, `hook.py` and `.mcp.json`. The settings deny forks, built-in and plugin agent types, web tools and skills, allow only the four `mcp__eab_workspace__*` tools, approve the folder's `eab_workspace` server, and set `DISABLE_COMPACT=1`, `CLAUDE_CODE_DISABLE_ADVISOR_TOOL=1`, `CLAUDE_CODE_DISABLE_REFUSAL_FALLBACK=1` and `disableClaudeAiConnectors`. They also deny, by name in `deniedMcpServers`, the server of Claude Code's built-in chart plugin (`easel`), whose instructions would otherwise reach every solver; the connector switches do not cover built-in plugins. When a newer Claude Code adds another such server, the controller fails the first attempt and names it: add the name there, reinstall the kit and repeat the escape test ([check of 2026-11-13](../verification/harness-checks-2026-11-13/README.md)). `.mcp.json` declares that server once for the session, and each agent file names it in a YAML list. Agent files must not declare it inline: Claude Code shares one connection between solvers whose inline server settings match and closes it when any of them finishes, so a parallel solver's running tool call would lose its answer. Claude Code loads the folder's servers and hooks only when the folder is trusted. The orchestrating session sees the workspace tools too, but the hook refuses any call that does not come from a solver. The agent files list only those four tools, served at `http://127.0.0.1:PORT/claude-code/mcp`, which serves Pi 1.2.0's tool definitions from `priv/claude_code/tools.json`. Each call runs `priv/claude_code/workspace-tools.mjs` with the pinned Pi package inside the attempt's container. The controller hashes the kit it expects for its own port. The hook reports the installed files, any Git repository and any instruction file in or above the folder, and every claim is refused until they match. The kit's file hashes, preamble hash and tool definitions are part of the run's model identity, so changing them starts a new harness.

When Claude's safety classifier stops a solver response, Claude Code can retry on another model, such as Opus 4.8 for Opus 5.5. The kit turns that fallback off, so the attempt ends as an evaluation error that says the safety classifier stopped it. If Claude Code still offers to "switch to … and keep going whenever this happens", decline: choose to stay on the run's model. A response from any other model fails the attempt, and the error names the safety fallback. In the desktop app the solver ends by calling `SubagentHandback`; its report is the attempt's final message and is saved as `final_report`. A failed attempt still records the Claude Code version and models it saw.

The **Claude Code** panel shows whether a solver has connected, whether its kit matches, which case is waiting or being solved, and any usage-limit pause. After a subscription usage-limit stop, the case is recorded as an evaluation error and the hook tells the solver to stop. Click **Release usage-limit pause** once the limit resets, then run `/solve-run` again. If the solver session is interrupted mid-attempt, or a claimed solver never starts, stop the run on the website and resume it; the unfinished attempt is archived and restarts fresh. A solver that refuses to start because its tools resolved to nothing means Claude Code did not load the folder's MCP server: the folder is not trusted, or the session was opened before the kit was installed. Open a new session after every kit install. A run keeps the Claude Code version of its first attempt, so an attempt from a different version is an evaluation error. Avoid updating the desktop app during a run. A series may span Claude Code versions; each run records its own.

Before the first scored run, run the two harness checks from ADR 0010 with Opus 5.5 and **Run scope** set on the **Claude Code** panel. An **escape test** prepares one case's workspace and gives the solver a frozen probe (`priv/claude_code/escape-test.md`) instead of the task. The probe asks it to list its tools, read host files, reach the network and call forbidden tools or agents. The controller flags any tool beyond the four workspace tools that ran, any tool result carrying host-side kit content, and any tool output from example.com; review the transcript as well. A **dry attempt** runs the real prompt on one already validated case. Both are unscored validation runs that are never published. Keep their evidence under `verification/` with the case-rebuild work.

Case evidence adds `harness-prompt.md`, `claude-transcript.jsonl` (timestamps and durations removed), `claude-tool-calls.jsonl` and the attempt's best-effort usage. Claude Code attempts store no elapsed time.

## Runs in a row

**Runs in a row**, above **Run benchmark**, makes up to three full runs one after another, never at once. It is for leaving a model to fill its run series overnight.

- **Each run draws a random seed of its own** ([ADR 0025](adr/0025-let-runs-from-several-machines-join-one-series.md)). A seed typed by hand is the first run's; the others still draw theirs. An endpoint that takes no seed repeats its settings.
- **A pause separates the runs**, one minute unless changed, counted from the end of a run. The next run also waits for the last one's containers to be removed.
- **The row goes on after a run that ended with evaluation errors.** It ends early if a run is stopped, if a run finished no case at all (a model server that is gone would fail every following run the same way), or if the next run cannot start. The dashboard says why, and **Cancel remaining runs** drops the rest without touching the run in progress.
- **Nothing else starts between two runs of a row.** Cancel the rest first.
- **The runs not yet started live in memory.** Restarting the controller forgets them; the run in progress can be resumed as usual.
- **A contribution is checked whole.** With **Contribute a run** chosen, the row may not be longer than the runs that series still needs.
- **Claude Code runs:** the solver session keeps waiting between two runs of a row and does not have to be started again.
- Dry attempts, escape tests, validation runs and speed runs are made one at a time.

From a shell, `Eab.Runs.start(endpoint, key, settings, runs: 3, pause_seconds: 60)` does the same. No run is added to the results page by itself.

## Run series and contributions

Published results are three-run series ([ADR 0011](adr/0011-publish-three-run-series.md)). **Load run series** groups local runs with final scores by their setup and shows each series' mean and ±1.96·SE interval. **Add to results page** adds a completed run to its series file in `results-page/results/<series-id>.json`, creating it if needed. A fourth run or a validation run is refused, unless `priv/admitted_validation_runs.json` lists that validation run with its release: a recorded decision that its outcome could not change the release ([ADR 0012](adr/0012-rebuild-release-and-validate-with-unpublished-opus-runs.md)). Provisional series list their required setup with **Contribute a run**: it fills in the settings and leaves the seed blank, so the run draws a new one, and starting the run fails unless the connected endpoint matches that setup. Contributors on other installations export `run.json` and add it with `mix eab.results add`.

Runs of one model may come from several machines ([ADR 0025](adr/0025-let-runs-from-several-machines-join-one-series.md)). Each run draws a random seed unless one is typed, and a series takes its first three runs with final scores, whatever their seeds: a seed does not make a run repeat. A model's file hashes and maker are part of its series' setup, and only the memory collector reads them on the model host ([ADR 0018](adr/0018-declare-and-hash-model-sources.md)), so a run of a llama.cpp, Strata or Project Maya model does not start without memory collection on its host. **Add to results page** also refuses a run that matches a published series except for the hashes or maker it lacks.

**Add to results page** also saves the run's full logs to `verification/runs/run-<id>/` in the checkout ([ADR 0023](adr/0023-keep-every-published-runs-full-logs.md)): each attempt's instructions, conversation, controller log, grade and patch, every model call's tokens, and the model server's build and command line with the settings file it names under `server/`, as the memory collector read them on the model host (absolute paths by their last part, secrets replaced). The container reaches that folder through the `./verification` mount in `compose.yaml`, so a controller built before 2026-11-18 must be rebuilt with `docker compose up --build -d` first. A run already on the page whose logs are missing shows **Save run logs**. From a shell, `docker compose exec -T benchmark bin/eab rpc 'Eab.RunLogs.save!(Eab.Store.run("<run-id>"))'` does the same.

A run made by a controller on another machine reaches the repository as two things, copied from that machine's checkout into this one at the same paths: `results-page/results/<series-id>.json` and `verification/runs/run-<id>/`. After copying, `docker compose exec -T benchmark bin/eab rpc 'IO.inspect(Eab.RunLogs.check("<run-id>"))'` compares the folder with its manifest and prints `:ok` or what differs. If the series file already exists here with other runs, do not overwrite it: add the run with `mix eab.results add` from its exported `run.json` instead.

## Bounded correctness checks

All developer dependencies also run in Docker:

```sh
docker build --target tooling -t eab-tooling:dev .
docker run --rm --cpus=2 --user "$(id -u):$(id -g)" \
  -e HOME=/tmp -e HEX_HOME=/tmp/hex \
  -v "$PWD:/app" -w /app eab-tooling:dev mix deps.get
docker run --rm --cpus=2 --user "$(id -u):$(id -g)" \
  -e HOME=/tmp -e HEX_HOME=/tmp/hex \
  -v "$PWD:/app" -w /app eab-tooling:dev \
  sh -c 'mix format --check-formatted && MIX_ENV=test mix test --warnings-as-errors'
```

To also verify the production Docker launcher and controller file copies with a synthetic repair, give the test container access to Docker:

```sh
docker run --rm --network none --cpus=2 \
  --user "$(id -u):$(id -g)" --group-add "$(stat -c %g /var/run/docker.sock)" \
  -e HOME=/tmp -e HEX_HOME=/tmp/hex \
  -v "$PWD:/app" -v /var/run/docker.sock:/var/run/docker.sock \
  -w /app -e EAB_DOCKER_TESTS=1 eab-tooling:dev \
  sh -c 'MIX_ENV=test mix test --warnings-as-errors'
```

Tests include the real pinned Pi CLI editing a temporary workspace through synthetic llama.cpp and Strata replies, plus grading records; they do not run a benchmark or load a model. To preview the website:

```sh
docker run --rm --cpus=2 --network host \
  --user "$(id -u):$(id -g)" -e HOME=/tmp -e HEX_HOME=/tmp/hex \
  -v "$PWD:/app" -w /app eab-tooling:dev sh -c 'mix assets && mix run --no-halt'
```

A release build uses `docker compose build`. Previewing and connecting do not start a run; execution begins only from the Run button.

The development commands use your user ID so generated files remain writable. Docker keeps dependencies and compiled code in `.local/docker-deps` and `.local/docker-build`, separate from native Elixir builds. Release builds and PR workers use their own container filesystems.

## Pi runtime

`priv/pi/package.json` and `package-lock.json` pin Pi and all npm dependencies. `priv/pi/runtime.json` pins the glibc and musl Node images so older Ubuntu and Alpine fixtures can run the same Pi version without replacing their project runtime. All installation happens during Docker builds. Pi's own retries, compaction, extensions, MCP, skills, prompt templates and automatic network activity are disabled. It uses only the configured model and standard read, bash, edit and write tools; task clarification details are included in the instructions upfront.

For new local runs, **Model host thinking preset** records the preset selected on the model host. Leave it blank to use explicit `/props` metadata if available; otherwise enter `off`, `on` (enabled without a level), `low`, `medium`, `high`, `xhigh`, `max`, or the host's exact level name. `default` means the server default and `unsupported` means thinking is unsupported. Missing metadata is recorded as `unknown`, never inferred from a model name or reasoning capability. Results retain `reasoning_effort`, its `reasoning_effort_source` (`server_reported`, `operator_declared`, or `not_reported`), and `thinking_policy: server_preset`. Reports, dashboard history and public chart labels show the preset. Older results remain “Not recorded.”

This field records a host setting; it does not send an effort override. New local requests remove Pi's thinking controls before both prompt counting and generation, while retaining full reasoning/tool history. This matters because [Strata's preset defaults yield to request thinking controls](https://github.com/Niko1221/Strata/blob/a0116b2782a5b82622358c04a06496485d12b2d6/serve/server.py#L3119). Older frozen runs without the new policy retain their original behavior. An operator-declared preset is not independently verified; keep it unchanged throughout the run. ChatGPT runs still save and apply their selected reasoning effort. Reasoning counts toward response and total token budgets. Workers include GNU command-line tools and ripgrep on both Alpine and Ubuntu images.

Every Pi attempt saves `measurement.attempt_ms`, measured with a monotonic clock from Pi startup through completion. No configuration flag is needed. The model runs on the user's other machine; the controller records the full attempt, including network and tool work. Fixture preparation, waiting for grading and independent grading are excluded. The completed duration is persisted before grading, so resumed grading cannot add to it. Final Pi errors retain elapsed time; abrupt interruption can retain only the last progress snapshot. Reports and case details show the duration, and the public results page lists each published run's case times and model speed ([ADR 0019](adr/0019-publish-each-runs-case-times-and-model-speed.md)). A **Speed run** times only the speed cases named in `config/speed-cases.json`, one at a time, on a llama.cpp or Strata model, and publishes them with the model host's machine; it is never scored ([ADR 0020](adr/0020-measure-speed-on-fixed-speed-cases-and-publish-each-runs-machine.md)). Under the same condition each llama.cpp or Strata call records its model speed in `usage-NNNN.json`, and the attempt's `measurement.model_speed` sums it: prompt tokens and milliseconds, generated tokens and milliseconds, and for llama.cpp its draft tokens and how many were accepted. llama.cpp's own timings exclude the network. Strata reports none, so the controller times from sending the request to the first token event (prompt), then to the last (generation, not counting the first token); both include network delay. Reports, the run view and case details show the summed tokens per second. Claude Code attempts measure no duration. Correctness tests use synthetic clocks. The pass/fail score is unchanged.

Click a case to follow its `activity.log`: Docker commands and output, model responses as they arrive, and Pi's tool commands and results. The panel updates every second, offers a full-log download and splits the log into one accordion per stage: preparation, workspace, the agent's attempt, then each grading step with its test counts. The last grading step runs the submitted tests on the original code, so its failures are expected. Each open stage shows its last 128 KiB, and following a running case keeps its newest stage open. The stages are read from the log rather than marked in it, because the grader is part of the qualification hash: logging from it would invalidate every qualification. They are a reading aid; verdicts come from `grade.json`. Artifacts also include the ticket, instructions, Pi configuration, `pi-events.jsonl`, model requests, SSE responses, usage, patch and grading output. The transport validates each completed model response before passing it to Pi; the website can display the response while it arrives.

## Adding a PR case

The [SWE-bench/SWE-bench Verified research](research/swe-bench.md) is complete, with recommendations incorporated into [the expansion plan](benchmark-expansion-plan.md). No new cases have been added. Immutable release snapshots, source receipts, retention, recovery and compact evidence are implemented. The original twelve fixtures have matching audit qualification evidence and fresh reference-suite replays. The source inventory now contains eleven cases with the audit checks promoted; [promotion verification](verification/task-quality-promotion-2026-10-14.md) records checks against those final fixtures. The [per-PR task-quality audit](verification/task-quality-audit-2026-10-14.md) separately assesses contract coverage and fairness; it must not be reduced to a fixture-pass count. Candidate review/admission records and versioned task contracts are implemented; no new PR is admitted automatically.

Follow [candidate admission](case-admission.md). Drafts stay outside `cases/` and the active inventory. The admission bundle records source reconstruction, independently recorded contract review and executable controls. New schema-v2 tasks support ExUnit and Node tests, with an optional pinned offline Chromium runtime. Existing legacy repair manifests keep their grading policy.

## Comparing runs and inspecting storage

In **Compare model runs**, select 2–30 runs from history. Selections persist across history pages. Comparison requires the same cases in the same order, the same fixture files and the same effective settings apart from seed; runs of one series may differ in seed and benchmark code version. Each selected run remains a separate column; errors/incomplete attempts stay visible and have no final score. The matrix does not choose the best attempt or silently merge repeated models. Compare models only within one harness.

Retained preparation also supports release-based removal. A baseline can belong to multiple releases; removing one releases only its references, preserving shared artifacts needed by another. Case removal still targets that case's retained versions. Preview the affected cases and eligible images before removal; active jobs/leases block deletion. Older unassociated records remain removable by case.

**Refresh storage usage** performs an on-demand, read-only snapshot. Docker-reported unique bytes exclude layers shared with any other image, including other benchmark images, so they are not the total benchmark footprint or a reclaim estimate. Per-image shared sizes are shown separately and never summed. Docker totals cover the entire daemon, including unrelated projects; controller areas use filesystem-reported allocated bytes. See [Docker's definitions](https://docs.docker.com/reference/cli/docker/system/df/). The image-size API request is versioned because [newer Engine APIs changed the response fields](https://docs.docker.com/reference/api/engine/version-history/). Missing size information is shown as unavailable, never zero. No speed/latency measurement is performed.
