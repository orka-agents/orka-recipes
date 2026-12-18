# Run Orka as yourself

Shepherd your own pull requests with an Orka coding agent that pushes as you and
thinks with models from your own GitHub Copilot plan. Two commands set it up on
a Kubernetes cluster, kind included.

## Quick start

You need:

- Docker and `kind` for a local cluster, or a Kubernetes cluster you can
  install CRDs and cluster RBAC on;
- `kubectl`, `helm` 3, `jq`, `curl`, and GitHub CLI (`gh`) signed in as you
  (`gh auth status`) for the one-off form of `shepherd.sh`;
- a GitHub Copilot plan on the same GitHub account, unless you bring your own
  model endpoint (see [Use your own model endpoint](#use-your-own-model-endpoint));
- an open pull request of yours on a branch you can push to.

Then:

```bash
git clone https://github.com/orka-agents/orka-recipes
cd orka-recipes/run-as-yourself
kind create cluster          # skip this if you already have a cluster
./setup.sh
./shepherd.sh --wait --resolve-threads https://github.com/<owner>/<repo>/pull/<number>
```

`--resolve-threads` is optional. After the commit lands, it replies to the bot
threads the run fixed. Repeat it with `--wait --task <name>` after the bot
accepts or a day passes to resolve them. Add `--reply-declines` to explain
declined suggestions. Both use your `gh` login.

To keep all your open pull requests in a repository shepherded, every 30
minutes, with runs only for heads that need one:

```bash
./shepherd.sh --mine <owner>/<repo> --schedule '*/30 * * * *'
```

`setup.sh` installs Vekil, the model gateway, and Orka, then asks you to sign in
twice, one after the other. Each time it prints a link with the code filled in.
Open it in a browser signed in to your GitHub account and approve:

1. Vekil's sign-in, for the Copilot plan: its code goes with the address
   `https://github.com/login/device`.
2. Orka's sign-in to GitHub, a device flow against a shared OAuth App named
   **Orka Assist**. It asks for the `public_repo` scope.

Only enter a code that you started yourself, by running `setup.sh` or
`app-token.sh`. Never enter a code that someone else sends you. Installing takes
a few minutes. `shepherd.sh` asks for nothing: it reads the pull request with
your `gh` login, runs the agent once, and prints its summary.

If your pull request's branch is in an organization's repository and the
organization restricts OAuth apps, GitHub refuses Orka's token there, and
`shepherd.sh` says what to do; see
[Organizations that restrict OAuth apps](#organizations-that-restrict-oauth-apps).

To stop, press Ctrl-C: that stops the waiting, and the run itself ends on its
own within its timeout (45 minutes by default). Scheduled runs stop when you
delete their CronJob or monitor:

```bash
kubectl -n orka-system delete cronjobs,repositorymonitors -l app.kubernetes.io/part-of=orka-run-as-yourself
```

Want Orka's actions to carry your avatar with an App badge instead? See
[Show Orka's actions with an App badge](#show-orkas-actions-with-an-app-badge).

To clean up a kind cluster, run `kind delete cluster`; on another cluster, see
[Clean up](#clean-up). Then revoke the GitHub sign-in and Vekil's Copilot
sign-in, as "Revoking it" under [Your GitHub identity](#your-github-identity)
describes.

## How it works

Built by hand, this job is usually a scheduled container that installs `gh` and
an agent CLI and keeps a GitHub token in the agent's environment. Here each
piece is Orka's own, and the agent never holds the token:

| Piece | What does it |
| --- | --- |
| Models | [Vekil](https://github.com/sozercan/vekil), signed in to your Copilot plan, or your own endpoint through a small relay, behind Orka's [provider proxy](https://orka-agents.github.io/orka/docs/provider-proxy) |
| Agent | Orka's built-in Claude Code [agent runtime](https://orka-agents.github.io/orka/docs/agent-runtimes) on Claude Opus 5.5 at medium effort, with a short PR-shepherd playbook as its instructions |
| GitHub identity | A token from an OAuth device sign-in (or one you provide), in a Kubernetes Secret, used only by Orka's clean-room publisher |
| One run | An agent Task bound to the pull request's head commit |
| On a schedule | A CronJob that runs as you and makes a Task for each new head of your open pull requests; or, for maintainers, a [`RepositoryMonitor`](https://orka-agents.github.io/orka/docs/repository-monitors) for labelled pull requests |

The agent edits a checkout. It has no token and no way to merge, approve,
close, label or comment. When it finishes, Orka's publisher commits the change
as one commit and pushes it to your pull request branch with your token, and
only if the branch hasn't moved since the run started.

## Which Orka

The recipe installs **Orka 0.4.0** from the Helm chart. The default run uses
that release's built-in agent runtimes and provider
proxy, the four workspace credential roles, commit author, message and SSH
signing fields, `expectedRemoteSHA` for pushing onto an existing branch, and
`RepositoryMonitor` repairs of fork pull requests and bot review threads.

Three optional flags need newer Orka components. Use matching Task CRDs,
controller, publisher and runtime images with support for
[base merges](https://github.com/orka-agents/orka/issues/1806) for
`--update-branch`, [publication comments](https://github.com/orka-agents/orka/issues/1765)
for `--review-brief` or [validation before a push](#check-a-change-before-pushing)
for `--toolbox`. Installing the API fields alone is insufficient.
The script checks that the API server preserves the requested fields before
submitting the Task. Orka checks publisher support for merges and review
briefs before the prompt.
To try a development build, clone `github.com/orka-agents/orka` and pass
`--orka-chart <checkout>/manifest_staging/charts/orka` to `setup.sh`. Orka's
[installation guide](https://orka-agents.github.io/orka/docs/installation)
covers the chart's other settings.

## Before you start

- A Kubernetes cluster you can install CRDs and cluster RBAC on, with a default
  StorageClass. A laptop kind cluster is fine (`kind create cluster`).
- `kubectl`, `helm` 3, `jq`, `curl`, and `gh` signed in as you
  (`gh auth status`) for the one-off form of `shepherd.sh`.
- A GitHub Copilot plan on the same account, or a model endpoint of your own.
- Pull requests on branches you can push to: your own branches, or branches on
  your fork.

## 1. Set up

From this folder:

```bash
./setup.sh
```

`setup.sh`:

1. installs Vekil in `vekil-system` ([`manifests/vekil.yaml`](manifests/vekil.yaml))
   and shows its GitHub sign-in code;
2. installs Orka 0.4.0 in `orka-system`, with the provider proxy pointed at
   Vekil. With `--namespace`, Orka goes there instead, and Vekil's network
   policy admits the proxy from that namespace; pass the same `--namespace` to
   `shepherd.sh`;
3. signs Orka in to GitHub as you with the OAuth device flow
   ([`app-token.sh --oauth`](app-token.sh)) and stores the token as the Secret
   `github-as-me` in Orka's namespace, key `token`. Add `--private` for private
   repositories and `--workflow` to change `.github/workflows` files;
4. waits for you to finish the Vekil sign-in.

Nothing is read from stdin and no token is printed or put on a command line.
Both sign-ins look the same. For Orka's GitHub sign-in:

```text
  Sign Orka in to GitHub as you. Open this link in a browser signed in to the
  GitHub account whose pull requests Orka should work on, check the consent
  screen, and approve:

    https://github.com/login/device?user_code=ABCD-1234

  If the code is not filled in, open https://github.com/login/device and enter ABCD-1234.
  Only enter a code that you started yourself; never one that someone else sends.
```

and for Vekil:

```text
  Sign Vekil in to your GitHub Copilot plan. Vekil's log says:

    Please visit https://github.com/login/device and enter code: ABCD-1234
```

Open each address in a browser signed in to the account whose pull requests, and
Copilot plan, you want to use, enter the code if the page asks, and approve.
Vekil keeps its credential on its `vekil-auth` volume, so a restart doesn't ask
again.

Then check which models your plan gives you:

```bash
kubectl -n vekil-system port-forward svc/vekil 1337:1337 &
curl -s http://127.0.0.1:1337/v1/models | jq -r '.data[].id'
```

The default is the Claude runtime on `claude-opus-5.5` at medium reasoning
effort. Pick another model with `--model` on `shepherd.sh`, and another effort
with `--effort` (`low`, `medium`, `high`, `xhigh` or `max`). Opus uses more of
your plan's premium requests per call than smaller models such as
`claude-sonnet-5.5`. For GPT and Codex models, use `--runtime codex` with a
model Vekil serves on `/responses`, such as `gpt-5.3-codex`.

To sign in again later, or to sign in on a cluster you set up with `--no-token`,
run `./setup.sh --only-token`, or `./app-token.sh --oauth` directly. Do it
between runs: each run is pinned to the Secret it started with and fails with
`CredentialBlocked` if the Secret changes under it.

### Use your own model endpoint

Already have an Anthropic- and OpenAI-compatible endpoint, such as your own
Vekil, a LiteLLM or an agentgateway? Skip the Copilot sign-in:

```bash
./setup.sh --model-endpoint https://models.example.com
./setup.sh --model-endpoint https://models.example.com --model-key-secret my-model-key
```

Orka's provider proxy only forwards to a gateway; it holds no key for it.
`setup.sh --model-endpoint` therefore installs a small relay Pod,
`model-relay` ([`manifests/model-relay.yaml`](manifests/model-relay.yaml)), an
unprivileged nginx in Orka's namespace, and points the provider proxy at it. The
relay forwards every request to the endpoint, streaming included.

If the endpoint needs a key, create it first as a Secret in Orka's namespace and
pass its name with `--model-key-secret` (`--model-key-secret-key` names the key
inside it; the default is `token`). Use input that does not land in your shell
history:

```bash
kubectl -n orka-system create secret generic my-model-key --from-file=token=/dev/stdin
```

The relay reads the key from the Secret and adds it to each request as both
`Authorization: Bearer <key>` and `x-api-key: <key>`, replacing whatever the
caller sent. Because the key travels with every request, `setup.sh` refuses a
plain `http://` endpoint together with `--model-key-secret`: a keyed endpoint
must use `https://`. The agents never see the key. The relay accepts calls only
from the provider proxy (a NetworkPolicy, on a cluster that enforces them) and is not
reachable from outside the cluster. To use a gateway that already runs in the
cluster and needs no key, `--gateway-url http://<service>.<namespace>.svc:<port>`
points the provider proxy at its Service directly.

On the endpoint side, the relay needs only a URL the cluster's Pods can reach.
The `--model` you pass to `shepherd.sh` must be one the endpoint serves, with a
`--runtime` that speaks its API: `claude` for Anthropic Messages, `codex` for
OpenAI Responses.

## 2. Shepherd one pull request

```bash
./shepherd.sh --wait --resolve-threads https://github.com/<owner>/<repo>/pull/<number>
```

`shepherd.sh`:

1. creates or updates the `pr-shepherd` Agent, with
   [`playbook.md`](playbook.md) as its instructions. The scheduled form uses
   the same Agent, so `--runtime`, `--model`, `--effort` and `--playbook`
   change it too. Running without them sets it back to the defaults, so an
   Agent you made on Codex before moves to Claude Opus 5.5; pass
   `--runtime codex` to keep it on Codex;
2. reads the pull request with your `gh` login: head and base, failing and
   running checks, the [base result for each failure](#ci-evidence), unresolved
   review threads and reviews from bots, and whether the branch is behind or
   conflicting;
3. if the head branch is in a repository you don't own, such as an
   organization's, checks with the token Orka holds that GitHub lets it push
   there, and stops with guidance if not;
4. if the branch conflicts with its base, pushes a backup branch first (see
   [Conflicts](#conflicts));
5. creates one agent Task ([`manifests/task.yaml`](manifests/task.yaml) shows the
   shape) that starts from the head commit and may publish only to the head
   branch, at that same commit;
6. with `--wait`, waits for it and prints the agent's summary;
7. with `--resolve-threads` or `--reply-declines`, follows up on bot suggestions
   (see [Resolving review threads](#resolving-review-threads)).

It refuses pull requests you didn't open unless you pass `--any-author`, and
runs once per head commit unless you pass `--force`.

What you'll see:

````text
==> Creating Task orka-system/shepherd-project-42-0123abc-1f2e3d4c for fix-parser at 0123abc0123a
==> Waiting for Task orka-system/shepherd-project-42-0123abc-1f2e3d4c
==> phase Running, delivery NotRequested
==> phase Succeeded, delivery VerifiedExact
Delivery: VerifiedExact
Pushed 4567def... to fix-parser
### PR shepherd summary
**Head:** 0123abc0123a. **Changes made:** yes.
**CI:** unit-tests: this PR, fixed the off-by-one in parser.go.
**Bot comments:** T1 parser.go:88 fixed; T2 README.md:12 declined, out of scope.
**Branch:** up to date.
**Needs the author:** nothing.
```shepherd-threads
{"fixed": [{"thread": "T1", "reason": "check the index before reading the next token"}], "declined": [{"thread": "T2", "reason": "out of scope"}]}
```
==> Replied to T1
==> Resolved 0 review thread(s)
````

`NoChange` instead of `VerifiedExact` means the agent changed nothing, for
example when every failure was a flake or a stale base. Add `--comment` to post
the summary, without the `shepherd-threads` block, as one comment on the pull
request. Your local `gh` posts it, after
the Task succeeds; Orka's built-in runtimes have no GitHub write tools. The
summary is model output from reading bot comments and code, so a comment
crafted to steer the agent can steer it too: read it before you rely on
`--comment`.

### Keep a review brief up to date

Run a separate review pass to give reviewers one comment that follows the
pull request as its head changes.

```bash
./shepherd.sh --review-brief --wait https://github.com/<owner>/<repo>/pull/<number>
```

The `pr-shepherd-brief` Agent uses [its own playbook](playbook-brief.md) and
the changed-line sample from [self-review](#review-your-own-changes). It makes
no fixes or backups. The publisher uses the Secret's Forge role to post the
entire Task result, redacted and bounded to 8,192 bytes. Treat the result as
public model output, especially with `--ci-text`. The Secret must have comment
access to the base repository, including for a pull request from a fork.

To publish the comment Orka requires a write Task. The only path on its
allowlist is inside `.github/workflows/`, which the same Task explicitly denies.
Any file change therefore fails publication. With `--wait`, look for
`NoChange` and a comment receipt of `Posted`, `Updated` or `Unchanged`.
The script reports a missing or unsuccessful receipt as a failure.

Repeat on a new head, or use `--force` to refresh the current one. The same
login, repository and pull request select the same Orka Session in this
namespace. Keep that Session so the publisher can update the existing
comment. The brief leaves the branch untouched, so no published commit pins
the Session to an old head. Each run reviews the current checkout without
appending its prompt or result to the transcript.

Briefs have their own run history. `--mine --review-brief`, including on a
schedule, reviews **every new unapproved head**, even when CI passes or the
shepherd just pushed a fix. This can cost more than the usual schedule.
Run repairs and thread replies separately. A brief cannot be combined with
`--comment`, `--shadow`, `--update-branch` or a labelled monitor.

Without `--wait`, follow a run with `kubectl -n orka-system get task <name> -w`
or `./shepherd.sh --wait --task <name>`. `--dry-run` prints the objects instead
of creating them.

### Pull requests that need you

One-off runs and `--mine` list pull requests that have a current approval.
They skip the write Task and conflict backup even with `--force`, failed CI
or a bot asking for changes. A read-only `--shadow` run can still review them.

```text
==> #42: approved and ready to merge
==> #44: awaiting your reply: lee, sam
==> #46: inactive for 4 days
```

A single approval counts, even if GitHub still requires more reviews. The
script checks GitHub's review decision and each reviewer's latest opinion.
It skips a write when it cannot check all reviewers in the first 100. It
checks again just before submitting a write Task. An approval that arrives
after submission cannot stop the publisher. The separate labelled
`RepositoryMonitor` runs in Orka and does its own checks.

The script says an approved pull request is ready when GitHub reports a
clean, mergeable branch with no outstanding review requirement or failed or
pending checks. It flags three full days without an update. For replies it
lists people who spoke last on open, current threads, plus each person’s latest review with
comments or change requests since the author's last pull request comment.
That last check is an estimate using the last 30 reviews and comments. The
thread check covers the first 100 threads. These reminders stay in your
terminal or CronJob log. They never start a Task on their own.

Run `bash tests/approvals.sh` to check these cases offline.

### Review your own changes

Add `--self-review` to check the pull request against the repository's review
guidance in the same Task. Start with a read-only pass to see the plan.

```bash
./shepherd.sh --self-review --shadow --wait https://github.com/<owner>/<repo>/pull/<number>
```

Without `--shadow`, the agent may also fix a finding. It reads the applicable
review instructions in the checkout, traces the changed code and its callers,
and looks for a concrete failure introduced by the change. The Task asks
for only local, low-risk fixes it can verify. When guidance or evidence is
missing, or a fix would touch security, a public API or multiple files, it
leaves the decision to you. Check the **Self-review** line in the summary for
the guidance, evidence and verification. These are instructions to the agent.
Only `--shadow` gives it a read-only checkout.

The script compares the base and head commits with your GitHub sign-in. The
Task gets file names and up to 50 added or replaced line numbers per file for
up to 30 files. Patch contents stay out of the prompt. The script skips
renames, missing or incomplete patches and patches over 65,536 characters.
If no lines can be verified, the usual CI and bot checks still run.

With `--mine`, including on a schedule, this adds a check only to runs the
shepherd would already make. To review a clean head, pass its pull request URL.
The option does not apply to an existing Task or the labelled monitor.

### CI evidence

For each failing check, the report shows the result on the base branch,
including pending checks. It matches a check run by its full name, app and
workflow, and a commit status by its context. A missing or ambiguous match
doesn't count as a pass. The report covers the first 100 checks on each side.
If GitHub has more on the base, the result is unknown.

To include annotation messages and log tails for up to ten distinct failing
GitHub Actions jobs, add `--ci-text`:

```bash
./shepherd.sh --ci-text --wait https://github.com/<owner>/<repo>/pull/<number>
```

One-off runs and local `--mine` read the logs with your `gh` login. The
[download needs Actions read access](https://docs.github.com/en/rest/actions/workflow-jobs#download-job-logs-for-a-workflow-run).
The script downloads at most ten logs per pull request and quotes up to 20
lines and 1,500 characters per job. Other failing checks stay in the report
without a log tail. If a log is unavailable, the run continues. The `--mine`
CronJob has no local `gh` login, so `--ci-text` there adds only annotation
messages.

Use this only for CI output you can share. The script masks some common
credential patterns, but it can miss secrets. The text goes into the Task
and to your model provider. It may also appear in the summary you post with
`--comment`.

### Resolving review threads

The prompt numbers unresolved bot threads (T1, T2, ...) and bot review bodies
on this head (R1, R2, ...). That lets the agent address a suggestion even when
the bot put it only in the review body. It sees up to ten nonempty review bodies
from the last 30 reviews. A bot can suggest changes in an approval. Read-only
`--shadow` runs include those suggestions. The approval still blocks writes.
The script skips short all-clear messages such as “No actionable comments.” `--bot` limits both lists.

After a successful run, two optional flags use your local `gh` login and the
`shepherd-threads` block in the summary. Both need `--wait`.

- `--resolve-threads` replies to a thread the run fixed and checked only if the
  delivery was `VerifiedExact`, the commit is still the head and the
  commit changed the thread's file.
- `--reply-declines` replies with the reason for declining a suggestion. For
  a review body there's no thread, so it posts a pull request comment linking
  to the review. It skips edited reviews and needs the head to match the run's
  commit, or the original head for a `NoChange` run.

The script checks that each item was in the prompt, came from a bot and is
still open. Each reply credits the Orka Task. Reasons are model output, so it
keeps each to one line of 300 characters, removes characters used for mentions,
issue references and markup, and puts the text in a code span.

The first reply leaves the thread open. Check again later without running the
agent again. Include `--reply-declines` only if you want to follow up on
declines too.

```bash
./shepherd.sh --wait --task <name> --resolve-threads --reply-declines
```

The script looks for your exact reply from that Task and skips duplicates.
With `--resolve-threads` it resolves only if the opening bot's latest response
ends the thread with a standalone “accepted”, “resolved”, “fixed”, “LGTM” or
“looks good to me”, or your reply has stood unanswered for 24 hours. It skips
threads with more than 30 comments and review-body replies on pull requests
with more than 100 conversation comments, where it can't check the full history.
Threads involving another person stay open for you to handle. An edited
opening comment or a Task created before the script saved comment identities
also leaves the thread open.

Run [the offline checks](tests/dialogue.sh) with `./tests/dialogue.sh` from
this directory. They use stand-ins for GitHub and the cluster.

As the pull request's author you can resolve threads on your own pull request,
in an upstream organization's repository too. A bot GitHub App on a fork pull
request can't: it would need to be installed on the upstream repository. That
is why this runs as you, from your `gh` login.

### Bring your branch up to date

```bash
./shepherd.sh --update-branch --wait https://github.com/<your-login>/<repo>/pull/<number>
```

Use this for a branch in your own base repository. The script skips forks
and organization repositories with this flag. It compares the current base
branch tip with the head, even when GitHub still reports a clean pull request
against an older base. If the head is behind, it creates `backup/<branch>-<short sha>` and reads the ref back. A failed backup
or one pointing anywhere else stops the run. The script checks the head,
base and approvals before the backup and again before Task submission.

The Task pins the head as `expectedRemoteSHA` and the base as `mergeSHA`
with `prBaseBranch`. The publisher prepares the merge. The agent sees the
merged files, resolves conflicts it can verify, and reports its deliberate
edits to cleanly merged paths. Orka checks the result, refuses unresolved
conflicts and pushes a two-parent commit only if the branch still points
at the original head. The original head is the first parent. If the base
advances after submission, the publisher can still merge the pinned commit
while it remains reachable from that branch. Check the delivery, current
base and CI before merging the pull request.

The merge result must be one JSON object. If a model wraps that object in
a single `json` code block, `--wait` can display the summary locally. It
cannot use that block to post comments, reply to reviews or resolve threads.
Always check the reported delivery before retrying a write.

An up-to-date branch gets the ordinary shepherd pass. With `--mine`, including
on a schedule, the script compares eligible heads and skips those that
need neither repair nor an update. It runs once per head and base commit pair.
A new base can trigger an update even if the shepherd wrote the current head
or a repair already finished on it. An active repair must finish first.
The [approval](#pull-requests-that-need-you) and [repeat](#automated-commits)
guards still apply. Use a one-off `--force` to retry the same merge.

### Check a change before pushing

Use `--toolbox IMAGE` to require your repository's checks to pass before
Orka pushes a fix. Supply a trusted image you built with your check script
and its dependencies. Pin it by digest and omit the tag.

```bash
./shepherd.sh --wait --toolbox "ghcr.io/$owner/repo-check@sha256:$digest" "$pr_url"
```

Set `owner` to the image owner, `digest` to the 64 lowercase hex digits
from the published image and `pr_url` to your pull request URL. Use the
same flag with `--update-branch` to check the merge, or with `--mine`,
including on a schedule. Review briefs, shadow runs, existing Tasks and
the labelled monitor don't take this option.

The image must provide `/bin/sh` and an executable `/usr/local/bin/orka-check`.
Orka starts the latter through the shell in a separate check container. It
sees a read-only checkout of the pinned head with the proposed changes
applied, writable `/tmp`, no network and no credentials. Use a cluster that
enforces NetworkPolicy. Bake all tools and dependencies into the image or
vendor them in the repository. Keep keys
and other secrets out of the image. For example, a Go repository with
vendored dependencies could install this executable in its check image.

```sh
#!/bin/sh
set -eu
export HOME=/tmp GOCACHE=/tmp/go-build GOTOOLCHAIN=local GOPROXY=off
exec go test -mod=vendor ./...
```

The agent cannot change the check command or choose its image. Orka
suppresses check output. A failing check, timeout, unavailable isolation
or mismatch between the checked change and the proposed push stops
publication. With `--wait` inspect the delivery reason. `NoChange` means
there was nothing to push and no check ran.

The script asks the API server to validate the new fields before submission.
The push Secret reference is scoped to `workspace.publication.validation`.
An older controller that ignores this field sees no push credential.
Adding the flag to a run already in progress cannot protect that run.
The script refuses to follow an existing Task with a different check
image or no validation. On a schedule it skips that head and says why.

Run `bash tests/publication.sh` to exercise the branch update, review brief
and toolbox options offline.

### Conflicts

Without `--update-branch` the ordinary shepherd publishes a single-parent
commit. When the pull request conflicts with its base, `shepherd.sh`
helps you merge by hand.

1. If the head repository is your own (your fork, for a fork pull request),
   it pushes a backup branch, `backup/<branch>-<short sha>`, at the head commit
   there, with your sign-in (your `gh` login, or the stored token in the
   `--mine` CronJob), and reads it back to check it points at that commit. It
   only creates a branch; an existing one that points elsewhere is left alone.
   If the backup fails, the run goes ahead without one, and says so. In a
   repository you don't own, such as an organization's, it makes no backup
   branch, so it doesn't add branches or start push workflows there; the run
   doesn't rewrite the branch either way.
2. It uses GitHub's compare API to list the files that both the pull request
   and its base changed since they parted. The conflicts are among them.
3. It passes both, with the commands to merge by hand, to the agent. The agent
   fixes what it can on the head commit (CI, review threads), and the summary's
   **Branch** line names the backup branch, the files and the commands:

```bash
git switch <branch>
git pull --ff-only https://github.com/<head-owner>/<repo>.git <branch>
git fetch https://github.com/<owner>/<repo>.git <base>
git merge FETCH_HEAD   # resolve the conflicts, run the checks, git commit
git push               # one merge commit on top; no force push
```

Nothing is rebased or force-pushed. Delete backup branches you no longer need
with `git push origin --delete backup/<branch>-<short sha>`.

### Pull requests from a fork

The default Task clones your fork at the head commit and
pushes to the fork's branch; the base stays upstream, and upstream CI runs on
the new commit as on any push. A first-time contributor's workflow runs may
still wait for a maintainer's approval.

## 3. On a schedule

### All your own pull requests (the default)

```bash
./shepherd.sh --mine <owner>/<repo>                            # once, now
./shepherd.sh --mine <owner>/<repo> --schedule '*/30 * * * *'  # on a schedule
```

`--mine` lists your open, non-draft pull requests in the repository, as you,
and creates one one-off Task (step 2) for each head commit that needs one and
has no Task yet, running or finished.

A head needs a run when a check failed, a bot review thread is unresolved,
a bot left a nonempty comment or change request in a review on that head, or
the branch conflicts with its base. `--mine` reads all of that for every pull
request in the same GitHub query that lists them, before any Task exists, and
skips the others without spending model tokens, with one line each:

```text
==> skip #42 at 0123abc0123a: checks 12 passed or skipped, 2 still running, none failed; no unresolved bot threads or bot feedback on this head; no conflict with the base
```

Checks that are still running don't hold a head back while none has failed; a
later run picks the head up if one fails. A branch that is only behind its base
counts with [`--update-branch`](#bring-your-branch-up-to-date). Threads from people don't count
either, because the agent works only on bot feedback. When GitHub hasn't yet
worked out whether a branch conflicts, `--mine` asks once more a few seconds
later, and otherwise leaves the head for the next run. Ordinary repairs run
once per head and skip commits the shepherd pushed itself. Branch updates
also track the base commit. Review briefs have separate history.
The script needs no label and no rights on
the repository beyond your own pull requests, so it works as an outside
contributor whose branches live on a fork.

With `--schedule`, the script installs a Kubernetes CronJob in `orka-system`
([`manifests/mine-cronjob.yaml`](manifests/mine-cronjob.yaml)) that runs the
same `--mine` pass in the cluster:

- Your token reaches only the Job's Pod, as a read-only file from
  `github-as-me`. The script sends it to GitHub's API in a request header and
  never puts it in an argument, a log line or a Task.
- The Job runs as the `pr-shepherd-cron` ServiceAccount. Its Role allows only
  `create`, `get` and `list` on Tasks in `orka-system`, with no other
  namespaces and no cluster-wide rights. It can't read Secrets, but every Task
  it creates pushes with your token, so treat the ServiceAccount, and anyone
  who can run Pods or Jobs as it, like the token itself.
- The script itself comes from the ConfigMap `pr-shepherd-script`. Run
  `--schedule` again after you update `shepherd.sh`.
- The image is the community `alpine/k8s` image, pinned by digest. Any image
  with bash, curl, jq and kubectl works: set `SHEPHERD_CRON_IMAGE` when you run
  `--schedule`.
- The Pod needs to reach `api.github.com` and the Kubernetes API.

Run it once without waiting for the schedule (the script prints the CronJob's
name; `kubectl -n orka-system get cronjobs` lists it too):

```bash
kubectl -n orka-system create job --from=cronjob/<cronjob-name> shepherd-now
kubectl -n orka-system logs job/shepherd-now
```

#### Look first: shadow mode

Want to see what the agent makes of your pull requests before it may change
anything? Add `--shadow`:

```bash
./shepherd.sh --mine <owner>/<repo> --shadow --schedule '*/30 * * * *' --suspend
```

A shadow Task reviews the head commit and plans the changes it would make, in a
read-only checkout, with the `pr-shepherd-shadow` Agent and
[`playbook-shadow.md`](playbook-shadow.md). It carries no write credential: no
commit, push, comment, review or label is made. The script refuses `--comment`,
`--resolve-threads` and `--reply-declines`, including with `--wait --task`. The
plan is in the Task's result (`./shepherd.sh --wait --task <name>`, or the Orka
dashboard). Shadow and normal Tasks are tracked separately, so switching to
normal runs later still shepherds each head once. `--suspend` creates the
CronJob suspended; resume it when you are ready:

```bash
kubectl -n orka-system patch cronjob <cronjob-name> -p '{"spec":{"suspend":false}}'
```

The shadow CronJob still holds your token to list your pull requests. A public
repository is cloned without it.

Rather keep the schedule on your own machine? A cron or launchd entry that runs
`./shepherd.sh --mine <owner>/<repo>` does the same with your local `gh` login,
as long as the machine is awake.

### Labelled pull requests, for maintainers

```bash
./shepherd.sh --schedule '*/30 * * * *' https://github.com/<owner>/<repo>
```

If you can label pull requests in the repository, Orka's `RepositoryMonitor`
([`manifests/monitor.yaml`](manifests/monitor.yaml)) does more than `--mine`.
Add the label `shepherd` to each pull request you want looked after, and
`shepherd:pause` to stop one. On each tick the monitor reads the repository as
you, and for each labelled pull request it:

- reviews the current head with the `pr-shepherd-reviewer` Agent, in a Task
  that can read the code but can't publish. The review stays in Orka; nothing
  is posted;
- repairs it with `pr-shepherd`: review findings, checks the pull request broke,
  and unresolved review threads, then replies on each thread it fixed. Threads
  count from the bots you name with `--bot <login>[bot]` (none by default) and
  from anyone with write access to the repository;
- brings a branch that is behind up to date with GitHub's update-branch merge,
  or with `--update-strategy rebase`, a rebase in the publisher followed by an
  exact force-with-lease push. Conflicts are left to you;
- repairs fork pull requests too, while "Allow edits by maintainers" is on.

The label is the only filter: Orka 0.4.0 has no "opened by me" setting. Anyone
who can label pull requests in the repository can put `shepherd` on someone
else's, and Orka then works on it as you, pushing wherever your token can push.
Use the monitor only in repositories where you trust everyone with triage
rights, and check the label list now and then.

Orka keeps the monitor's four credential roles in separate Secrets, so the
script copies `github-as-me` into `github-as-me-read`,
`-publication-read`, `-push` and `-forge`. The monitor refuses the `copilot`
runtime, so it uses `codex` or `claude`.

Neither form is a scheduled Orka Task. A scheduled Task is a fixed template: it
would start every run from the head commit you gave it, and its push would be
refused once the branch moves.

## Your GitHub identity

**What the sign-in is.** `setup.sh` runs GitHub's OAuth device flow against a
shared public OAuth App named **Orka Assist** (Client ID `Ov23liCRbY0Tpu8QbrHg`).
The consent screen shows the app, your account, and the scope it asks for:
`public_repo` by default, which lets the app read and write public repositories
you can write to, plus `repo` with `--private` (all private repositories you can
reach) and `workflow` with `--workflow`. Read it before you approve. The app has
no client secret in this flow: GitHub hands the token to the script that
started the flow, which stores it in the cluster. The token acts as you; how
long it lasts is under [How long the token lasts](#how-long-the-token-lasts).

**Only enter codes you started yourself.** The device flow works by you typing a
code into github.com. An attacker who tricks you into entering a code they
started gets a token for your account. Enter a code only when you just ran
`setup.sh` or `app-token.sh` and it printed that code. Never enter one from a
message, email or web page.

**The limit.** GitHub keeps at most 10 tokens per user, per OAuth App and scope
combination; creating an 11th revokes the oldest. If you sign in on many
clusters, the oldest one's token stops working and its clones and pushes fail
until you sign in there again.

**What the token can do.** Within the scope you approved, it can read and write
every repository you can, public ones only with the default scope. Orka uses it
only for the clone, push and API calls of each run, but anyone who can read
Secrets in `orka-system`, create Pods, Jobs or Tasks there, exec into Pods
there, or change the CronJob or its ConfigMap, can use it. Keep that namespace
to yourself. The scope is wider than the repositories you shepherd; for a
narrower token, create a fine-grained personal access token for just those
repositories, with Contents and Pull requests read and write (and Checks and
Commit statuses read for the monitor), and store it with
`./setup.sh --only-token --gh-token`.

**What appears under your name.**

- Each push, and the commit itself: author and committer are your GitHub name
  and no-reply address (`<id>+<login>@users.noreply.github.com`), so GitHub
  links the commit to your account. `--commit-as 'Name <email>'` picks another
  identity, and `--commit-as orka` keeps Orka's `Orka Publisher`.
- The summary comment with `--comment` or the updated review brief with
  `--review-brief`.
- With `--resolve-threads`, replies on fixed threads and, on a later pass,
  resolutions after bot acceptance or a day of silence.
- With `--reply-declines`, replies on declined suggestions, including linked
  pull request comments for reviews without threads.
- A `backup/<branch>-<short sha>` branch in your own head repository for a
  conflict or an automatic branch update.
- With `--mine`, the same pushes for each of your pull requests.
- With the monitor: repair commits, update-branch merge commits and replies on
  review threads.
- CI runs those pushes start.

**What the agent sees.** Not the token. The runtime Pod gets a checkout without
Git credentials, and no GitHub Secret is mounted into it. Orka's
Workspace/Publisher asks Orka's credential broker for the token for each clone,
push and check it makes, and the broker gives it to nothing else. The `--mine`
CronJob's Pod also holds it, to list your pull requests. The token never enters
the agent's processes, a Task, or the logs.

The network boundaries around that rely on NetworkPolicy: Orka's policies keep
the runtime Pod off the internet, and the recipe's policy keeps other Pods away
from Vekil, which has no authentication of its own. On a cluster that doesn't
enforce NetworkPolicy, the agent can reach the internet (though still without
your token), and any Pod can use your Copilot plan through Vekil. Use a network
plugin that enforces NetworkPolicy for anything beyond a test on your laptop.

**Public repositories are read without it.** For a public pull request,
`shepherd.sh` clones and checks the branch anonymously and uses the token only to
push. `--read-with-token always` changes that.

**Revoking it.**

1. Stop Orka using it:
   `kubectl -n orka-system delete cronjobs,secrets -l app.kubernetes.io/part-of=orka-run-as-yourself`.
2. Revoke it on GitHub: Settings, Applications, Authorized OAuth Apps, Orka
   Assist, Revoke. That revokes every Orka Assist token on your account. If you
   stored a GitHub CLI token instead, revoke it under Authorized OAuth Apps,
   GitHub CLI; that revokes every GitHub CLI token on your account, so run
   `gh auth login` again on your machines. A fine-grained token can be revoked
   on its own under Settings, Developer settings.
3. For the Copilot sign-in, delete Vekil (`kubectl delete namespace vekil-system`
   also deletes its volume) and revoke the app you approved on the device page
   under Settings, Applications.
4. If you set up commit signing, delete the signing key from your account
   under Settings, SSH and GPG keys.

### How long the token lasts

It depends on the sign-in, and on what GitHub returns:

| Sign-in | Expires? | Renewal |
| --- | --- | --- |
| OAuth, Orka Assist (the default) | Not unless GitHub's reply carries a refresh token. An OAuth App's tokens don't expire; `app-token.sh` asks for `offline_access` anyway and, if GitHub ever returns a refresh token, treats the token as expiring after 8 hours. It prints which case you got. | None needed for a non-expiring token. With a refresh token, the `app-token-refresh` CronJob renews it. |
| GitHub App (`--github-app-client-id`) | After 8 hours, if the App's "Expire user authorization tokens" setting is on (the default); its refresh token lasts 6 months. | The `app-token-refresh` CronJob, every 15 minutes, renews within an hour of expiry. With the setting off, the token doesn't expire and there is no CronJob. |
| Your own token (`--gh-token`) | GitHub CLI's token doesn't expire; a fine-grained token expires on the date you chose. | None. Store a new one before it expires. |

Any of them stops working if you revoke it, if an 11th token for the same app
and scopes pushes it out, or, for GitHub, after a year without use. A renewed
token also stops if its refresh token lapses. Then clones and pushes fail; sign
in again with `./setup.sh --only-token` (or
`gh auth token | ./setup.sh --only-token --gh-token`), which also updates the
scheduled form's copies. Each sign-in removes the renewal CronJob, its Jobs and
the refresh Secret left by an earlier one before it stores the new token, so an
old renewal can't write its token back over the new one. Do it between runs:
each run is pinned to the Secret it started with and fails with
`CredentialBlocked` if the Secret changes under it.

### Organizations that restrict OAuth apps

An organization can require an owner's approval before an OAuth app reaches its
repositories, or require single sign-on. GitHub then refuses the Orka Assist
token there with a 403 that says "organization has enabled OAuth App access
restrictions" (or names SAML). This matters where Orka uses that token in the
organization's repositories: pushing to a branch there, reading a private one,
and the `--mine` CronJob's queries. A pull request from your fork pushes to
your fork, which no organization restricts.

Before each run that pushes to a repository you don't own, `shepherd.sh` reads
that repository with the stored token. If GitHub answers with that 403, or says
the token can't push there, it stops before the run and prints what to do. That
catches most cases but not all: GitHub may let a restricted token read a public
repository and refuse only the push. It
prints the same guidance when a run's push is refused with that message, and
when the `--mine` CronJob's query is. You can:

1. ask an owner of the organization to approve Orka Assist (organization
   settings, Third-party access, OAuth app policy), then run `shepherd.sh` again;
2. for single sign-on, authorize the token for the organization: Settings,
   Applications, Authorized OAuth Apps, Orka Assist, Grant;
3. or store a token the organization already allows:
   `gh auth token | ./setup.sh --only-token --gh-token`. This costs scope:
   `gh auth token` prints GitHub CLI's OAuth token, and with its default scopes
   (`repo`, `read:org`, `gist`; see `gh auth status`) it can read and write
   every repository you can, private ones included, where Orka Assist's
   default is `public_repo`. A fine-grained personal access token for just the
   repositories you shepherd is narrower, if the organization allows those.

## Show Orka's actions with an App badge

With the default sign-in every action Orka takes looks like you typed it. With a
GitHub App, GitHub shows your avatar with the App's badge on the actions Orka
takes through the API, so it is visible which ones came from Orka. This is
optional; the default keeps working, and you can switch back at any time.

`--github-app-client-id` is this mode. Without an ID it uses the **shared GitHub
App**, Client ID `Iv23ct0jClrtBOvE3SWX`:

```bash
./setup.sh --github-app-client-id
```

The shared App works only where it is installed: the account that owns the
repository (you, for your own repositories and forks; an organization, for its
repositories) must have installed it, which needs that owner's approval. Until
then calls fail with `Resource not accessible by integration`, and the script
tells you which accounts have it installed. Where you can't get it installed,
use the default OAuth sign-in, or [create your own App](#1-create-the-app) and
pass its Client ID: `--github-app-client-id <client-id>`.

GitHub's documentation describes the badge: when an App acts for a user with a
user access token, "the GitHub UI will show the user's avatar photo along with
the app's identicon badge"
([docs](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/authenticating-with-a-github-app-on-behalf-of-a-user)).
Expect it on comments, review-thread replies and pull requests Orka creates. The
documentation does not say how GitHub labels a `git push` or the commits in it,
so check that on your first run.

**The limit: the App must be installed on the account that owns the repository.**
A user access token reaches only what you can access, within the permissions
the App has, and only where the App is installed
([docs](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/authenticating-with-a-github-app-on-behalf-of-a-user)).
Your own repositories and your forks qualify, because you can install your own
App on your own account. A repository owned by an organization or another user
needs that owner to install the App. Until they do, calls there fail with
`Resource not accessible by integration`.

**The fallback.** For a repository where the App is not installed, use the
default mode: `./setup.sh --only-token` signs in with OAuth, removes the renewal
CronJob, its Jobs and the refresh Secret, and replaces the App token in
`github-as-me` and the shepherd's copies.
`gh auth token | ./setup.sh --only-token --gh-token` does the same with a token
of your own. Run `app-token.sh` again to return to the App.

### 1. Create the App

In GitHub, open your profile picture, Settings, Developer settings, GitHub Apps,
New GitHub App
([docs](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app)).
Then:

- **GitHub App name** and **Homepage URL**: anything; the name is shown on the
  badge.
- **Callback URL**: leave empty. The device flow does not use it.
- **Expire user authorization tokens**: leave ticked. Tokens then last 8 hours
  and renew automatically (see below). GitHub stops allowing new Apps to turn
  expiry off from 5 January 2027.
- **Enable Device Flow**: tick it
  ([docs](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-user-access-token-for-a-github-app)).
- **Webhook, Active**: untick; Orka does not need webhooks from the App.
- **Permissions**, repository permissions, at the least (the exact mapping is in
  GitHub's
  [permissions reference](https://docs.github.com/en/rest/overview/permissions-required-for-github-apps)):

  | Permission | Access | For |
  | --- | --- | --- |
  | Contents | Read and write | clone, and push to a branch |
  | Pull requests | Read and write | open a pull request, comment, reply to review threads, resolve them |
  | Checks | Read | check runs for the pull request head |
  | Commit statuses | Read | commit statuses |
  | Issues | Read and write | only for the labelled monitor (issue comments and labels) |
  | Actions | Read | only for the monitor (workflow runs and logs) |
  | Workflows | Read and write | only if a push may change files under `.github/workflows`. |

  GitHub's page on choosing permissions says to request Contents for HTTP-based
  Git access, and Workflows to access or edit files in `.github/workflows`. It
  does not say which permission resolving a review thread needs; Pull requests
  write is the expected one, and the first run will show.
- **Where can this GitHub App be installed**: Only on this account.

Click Create GitHub App. Copy the **Client ID** from the App's settings page (it
is not the App ID). You do not need a client secret, a private key or a webhook.

GitHub also lets you create an App from a
[manifest](https://docs.github.com/en/apps/sharing-github-apps/registering-a-github-app-from-a-manifest),
but that flow needs a web page of yours to receive the redirect, so the form
above is shorter for one App.

### 2. Install it on your account

On the App's settings page, open Install App, choose your account, and select the
repositories Orka will work in
([docs](https://docs.github.com/en/apps/using-github-apps/installing-your-own-github-app)).
Select only the repositories you shepherd.

### 3. Sign Orka in

```bash
./setup.sh --github-app-client-id <client-id>
```

on a fresh setup, or, with Orka already installed:

```bash
./app-token.sh --client-id <client-id>
```

(Leave out the Client ID to use the shared App.) Neither reads a token from
stdin. `app-token.sh` runs GitHub's device flow with
only the Client ID: it prints one link with the code filled in, such as
`https://github.com/login/device?user_code=ABCD-1234`, and waits while you open
it in a browser signed in to your account and approve, only if you just started
this sign-in yourself. (The code in the link
is a convenience GitHub's documentation does not describe; if the page asks for
the code, the script prints it too.) It then stores the token in the same Secret
as before, `github-as-me`, key `token`, and in the scheduled shepherd's copies if
they exist, so `shepherd.sh` needs no change. It checks the token with GitHub and
tells you which accounts have the App installed; if there are none, it says so.

With `setup.sh`, the Vekil sign-in code appears too. Approve both.

### How the token is renewed

A GitHub App's expiring user access tokens last 8 hours, and come with a
refresh token that lasts 6 months and is replaced each time it is used. A token from the device
flow refreshes with the Client ID alone
([docs](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/refreshing-user-access-tokens)).
`app-token.sh` therefore:

- keeps the refresh token in its own Secret, `github-as-me-refresh`, which no
  Task, Pod or the agent mounts;
- installs the CronJob `app-token-refresh` ([`manifests/app-token-refresh.yaml`](manifests/app-token-refresh.yaml)),
  which every 15 minutes checks the expiry and, within an hour of it, renews the
  token. The CronJob's ServiceAccount can only get and update the Secrets named
  in its Role: the token Secret, the refresh Secret, and the shepherd's four
  copies. It cannot create or list Secrets, or touch anything else;
- saves the new refresh token before it writes the new access token anywhere,
  because the old one stops working at once. If a write fails in between, the
  next run renews again and repairs it;
- warns in the Job log when the refresh token has under 14 days left. Sign in
  again with `app-token.sh` before it expires; after 6 months without renewal
  the only way back is the device flow.

A Task that is running when the token changes fails with `CredentialBlocked`,
because each run is pinned to the Secret version it started with. Renewal happens
about once every 7 hours, so start long runs after one.

If the App's tokens do not expire, there is nothing to renew and no CronJob.
`--no-refresh-cronjob` skips the CronJob; then renew by running
`./app-token.sh --refresh --client-id <client-id>` before the 8 hours are up, or
sign in again.

### Revoking it

1. `kubectl -n orka-system delete cronjob app-token-refresh` and delete the
   Secrets `github-as-me` and `github-as-me-refresh` (and the copies, if you made
   them).
2. On GitHub, Settings, Applications, Authorized GitHub Apps, revoke the App.
   Uninstall it under Installed GitHub Apps, or delete it under Developer
   settings.

## Automated commits

Add `--automation-trailer` to a pull request run or `--mine`, including
on a schedule, to mark the commit with `Orka-Shepherd: automated`. It can
sit alongside `--signoff`. The marker is optional and independent of the
repeat check.

Ordinary repairs skip the shepherd's own head commits, even with `--force`.
A review brief can still run, and `--update-branch` can merge a newer base.
If a check still fails, the script looks at earlier Tasks
for this pull request in the same namespace. When one published a verified
commit with that check failing, the script skips the whole write Task and
leaves the next fix to you. A read-only `--shadow` run is still available.

A repeat means the same status context, or the same check name and app
with matching workflow IDs when both are available. A new job number
doesn't make it a new failure. A different failure in the same check can
also trigger this safeguard. The history across pushes lasts as long as
the Tasks do. If a verified Task has missing or unreadable check history,
the script skips writes while checks fail. If GitHub reports a failure but returns more than 100 checks
or no identifiable failure, the script skips the write. Dry runs don't
query the cluster.

Run `bash tests/automation.sh` to exercise these checks offline.

## Signed and signed-off commits

- **DCO.** `--signoff` adds `Signed-off-by: <your name> <your email>` to the
  commit message. That certifies the change as yours under the DCO. The agent
  acts on bot comments and code that anyone could have written, and Orka pushes
  before you see the change, so use `--signoff` only where you review every
  shepherd commit and would amend or revert one you can't stand behind.
- **Signing.** Orka's publisher signs with an SSH key, not GPG. To get commits
  marked Verified as you, make an SSH key just for this, add its public half to
  your GitHub account as a **signing** key, and store the private half
  unencrypted:

  ```bash
  keydir="$(mktemp -d)"
  ssh-keygen -t ed25519 -N '' -C orka-signing -f "$keydir/orka-signing"
  cat "$keydir/orka-signing.pub"   # add this on GitHub as a signing key
  kubectl -n orka-system create secret generic github-ssh-signing \
    --from-file=signingKey="$keydir/orka-signing"
  kubectl -n orka-system label secret github-ssh-signing \
    app.kubernetes.io/part-of=orka-run-as-yourself
  ./shepherd.sh --signing-key-secret github-ssh-signing <pull-request-url>
  ```

  Then delete `$keydir`; the cluster holds the only copy of the private key.
  The commit email must be a verified address on your account; the default
  no-reply address is. Your own GPG key can't be used.

## Bring your own skill file

The Agent's instructions come from the ConfigMap `pr-shepherd-playbook`, which
`shepherd.sh` builds from [`playbook.md`](playbook.md). Use your own instead:

```bash
./shepherd.sh --playbook ~/skills/pr-shepherd/SKILL.md <pull-request-url>
```

It replaces the instructions for every later run of that Agent. Keep the parts
that match how Orka works: the agent can only edit files, and Orka pushes one
commit. The `copilot` runtime rejects instructions that contain an at sign.
Codex and Claude Agents can also load Agent Skills from a digest-pinned image;
see Orka's [runtime skills guide](https://orka-agents.github.io/orka/docs/guides/runtime-skills).

## Runtime and model

| `--runtime` | Talks to Vekil with | Notes |
| --- | --- | --- |
| `claude` (default) | Anthropic Messages | Claude models on your plan; the default is `claude-opus-5.5` at `--effort medium`. Works for one-off runs and the schedule. |
| `codex` | OpenAI Responses | GPT and Codex models on your plan; the default is `gpt-5.3-codex` at `--effort medium`, and it also takes `--effort none`. Works for one-off runs and the schedule. Always has a shell. |
| `copilot` | OpenAI Responses | Copilot CLI with your plan's GPT models, and no `--effort`. One-off runs only: `RepositoryMonitor` refuses it, it can't load runtime skills, and its instructions can't contain an at sign. |

All three reach your plan through Orka's provider proxy and Vekil. The
built-in runtime images lack language toolchains. The recipe's
[`--toolbox` option](#check-a-change-before-pushing) runs a separate check
after the agent finishes. See Orka's [runtime toolboxes guide](https://orka-agents.github.io/orka/docs/guides/toolboxes)
to give the agent additional tools during its run.

## Limits

- **Only what your token allows.** It can't push to branches you can't push to,
  add labels where you lack triage rights, or re-run CI. Nothing in Orka re-runs
  CI either; a flaky job is reported for you to re-run.
- **No rebasing in a one-off run.** [Automatic updates](#bring-your-branch-up-to-date)
  require a verified backup and a same-repository branch in your own repository.
  Use the [manual steps](#conflicts) elsewhere. The labelled monitor's
  update-branch merge and rebase don't make a backup branch.
- **A snapshot, not live GitHub.** The agent sees the pull request as
  `shepherd.sh` read it when it created the Task. By default that includes
  annotation locations and excludes annotation messages and logs. See
  [CI evidence](#ci-evidence) before using `--ci-text` to share them.
- **One run per head.** Ordinary `--mine` repairs wait for a new head before
  trying again. Branch updates also run when the base advances. A one-off
  `--force` can retry a run subject to the [approval](#pull-requests-that-need-you)
  and [repeat](#automated-commits) checks.
- **The monitor works by label.** It has no "authored by me" filter, so you need
  the rights to label, and anyone else who can label can opt a pull request in
  under your name. `--mine` has neither problem.
- **Unhelpful errors for a refused token.** A refused clone shows as
  `WorkspaceUnsupported` after a few minutes of retries, and a refused push as
  `DeliveryConflict` with the branch unchanged.

## What's next

The token is the weak point: a long-lived credential for every repository your
scope reaches. [Show Orka's actions with an App badge](#show-orkas-actions-with-an-app-badge)
replaces it with a short-lived token for just the repositories you install an
App on. A shared App that issues Orka short-lived tokens per operation would go
further. Related work in Orka: [#1232](https://github.com/orka-agents/orka/issues/1232), minting GitHub
App installation tokens per publisher operation.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| `setup.sh` shows no sign-in code | `kubectl -n vekil-system logs deploy/vekil --follow`. An expired code: `kubectl -n vekil-system rollout restart deploy/vekil`. |
| The GitHub sign-in code expired or was denied | Run `./setup.sh --only-token` again for a new code. |
| "organization has enabled OAuth App access restrictions", or SAML, or clones and pushes fail in an organization's repository after an OAuth sign-in | The organization restricts OAuth apps or requires single sign-on. See [Organizations that restrict OAuth apps](#organizations-that-restrict-oauth-apps). |
| `--resolve-threads` leaves a thread open | After a reply, repeat with `--wait --task <name>` after bot acceptance or a day of silence. Check the script's output for skipped threads. |
| "could not make the backup branch" | Check your branch creation permissions. `--update-branch` stops without a verified backup. The ordinary pass continues with manual merge instructions. |
| Clones and pushes fail after working before | The OAuth token was revoked or pushed out by newer ones (10 per user, app and scope); sign in again with `./setup.sh --only-token`. |
| `model-relay` Pod not Ready, or models answer 401 or 502 | `kubectl -n orka-system logs deploy/model-relay`. Check that the endpoint is reachable from the cluster and that the key Secret named with `--model-key-secret` holds the right key. |
| Vekil Pod never Ready | The sign-in isn't finished, or the account has no Copilot plan. |
| Task fails at once, or stays Pending | `kubectl -n orka-system get agent pr-shepherd -o yaml` and `kubectl -n orka-system get runtimepools`. The model must be one `/v1/models` lists. |
| `WorkspaceUnsupported`: resolve source workspace | The clone was refused: a private repository read without a token, or a revoked token. |
| `DeliveryConflict`, remote branch unchanged | The push was refused (token revoked, or no write access to the head repository), or the branch moved during the run. Run `shepherd.sh` again for the new head. |
| `PrePushPatchValidationFailed`, `PrePushPatchValidationConflict`, `PublicationValidationTimeout` or `PublicationValidationUnavailable` | Check the pinned image, its offline dependencies, the checkout and cluster support for isolated validation. The change was withheld. |
| `CredentialBlocked` | The Secret changed or disappeared during the run. |
| CronJob run fails | `kubectl -n orka-system logs job/<job>`. "the GitHub API refused the request" means the token in `github-as-me` is invalid or can't reach GitHub. |
| Monitor `RunFailed` with 401 | The token in `github-as-me-*` is invalid; refresh with `setup.sh --only-token`. |
| `app-token.sh` says GitHub refused the device flow | The Client ID is wrong (it is not the App ID), or Enable Device Flow is not ticked in the App's settings. |
| `Resource not accessible by integration` | The App is not installed on the account that owns the repository, or lacks a permission from the table. |
| Renewal Job fails with "no longer accepts the refresh token" | It expired or was used elsewhere; sign in again with `app-token.sh`. |
| Monitor `UnsupportedReviewerAgent` or `UnsupportedRepairerAgent` | Use `--runtime codex` or `claude` with `--schedule`. |

## Clean up

```bash
kubectl -n orka-system delete cronjobs,repositorymonitors,tasks,agents,configmaps,secrets \
  -l app.kubernetes.io/part-of=orka-run-as-yourself
kubectl -n orka-system delete serviceaccounts,roles,rolebindings \
  -l app.kubernetes.io/part-of=orka-run-as-yourself
helm uninstall orka -n orka-system
kubectl delete namespace vekil-system   # if you installed Vekil
```

On a throwaway kind cluster, `kind delete cluster` removes everything. Then
revoke the tokens as above.

## Files

| File | Purpose |
| --- | --- |
| [`setup.sh`](setup.sh) | Installs a model gateway (Vekil, or your own endpoint) and Orka, and signs in to GitHub |
| [`app-token.sh`](app-token.sh) | Signs in with the device flow: the shared OAuth App by default (`--oauth`), or a GitHub App for the badge, which it also renews |
| [`shepherd.sh`](shepherd.sh) | One run for a pull request, all of yours with `--mine`, or a schedule |
| [`playbook.md`](playbook.md) | The agent's instructions |
| [`playbook-shadow.md`](playbook-shadow.md) | The instructions for `--shadow`: review and plan, change nothing |
| [`playbook-brief.md`](playbook-brief.md) | The public review pass for `--review-brief` |
| [`manifests/vekil.yaml`](manifests/vekil.yaml) | Vekil Deployment, Service, volume and ingress policy |
| [`manifests/model-relay.yaml`](manifests/model-relay.yaml) | The relay for `--model-endpoint`: Deployment, Service and ingress policy |
| [`manifests/model-relay.conf.template`](manifests/model-relay.conf.template) | The relay's nginx configuration |
| [`manifests/agent.yaml`](manifests/agent.yaml) | The `pr-shepherd` Agent |
| [`manifests/task.yaml`](manifests/task.yaml) | An annotated one-off Task |
| [`manifests/mine-cronjob.yaml`](manifests/mine-cronjob.yaml) | The `--mine` schedule: CronJob, ServiceAccount and Role |
| [`manifests/monitor.yaml`](manifests/monitor.yaml) | The labelled schedule for maintainers |
| [`manifests/app-token-refresh.yaml`](manifests/app-token-refresh.yaml) | The App token renewal: CronJob, ServiceAccount and Role |
