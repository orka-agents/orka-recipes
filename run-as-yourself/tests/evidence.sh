#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export PATH="$tmp:$PATH" CALLS="$tmp/calls"
unset SHEPHERD_GITHUB_TOKEN_FILE MORE_BASE NO_ACTIONS

cat >"$tmp/kubectl" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == *"create configmap"*"--dry-run=client"* ]] || exit 1
echo '{}'
EOF

cat >"$tmp/curl" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
[[ "${!#}" == */graphql ]] || { echo "unexpected request" >>"$CALLS"; exit 1; }
for arg in "$@"; do
  if [[ "$arg" == @/* ]]; then gh api graphql --input - <"${arg#@}"; fi
done
EOF

cat >"$tmp/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  "api graphql --input -")
    query="$(jq -er '.query')"
    [[ "$query" == *detailsUrl* ]]
    if [[ "${NO_ACTIONS:-}" == 1 && "$query" == *workflowRun* ]]; then
      echo '{"errors":[{"message":"Resource not accessible by integration"}]}'
      exit 1
    fi
    [[ "${NO_ACTIONS:-}" == 1 || "$query" == *workflowRun* ]]
    jq -n '
      def job($name; $id; $result):
        {__typename: "CheckRun", name: $name, status: "COMPLETED", conclusion: $result,
         checkSuite: {app: {slug: "github-actions"}, workflowRun: {workflow: {id: "ci"}}},
         detailsUrl: ("https://github.com/ORg/tools/actions/runs/23/job/" + $id)};
      def status($name; $result): {__typename: "StatusContext", context: $name, state: $result};
      {data: {viewer: {login: "dev", databaseId: 1}, repository: {nameWithOwner: "org/tools", pullRequest: {
        number: 42, author: {login: "dev"}, state: "OPEN", title: "Check parser",
        reviewDecision: null, latestOpinionatedReviews: {nodes: [], pageInfo: {hasNextPage: false}},
        mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", reviewThreads: {nodes: []}, reviews: {nodes: []},
        headRepository: {nameWithOwner: "dev/tools"}, headRefName: "fix", headRefOid: ("a" * 40),
        baseRefName: "main", baseRefOid: ("b" * 40),
        baseRef: {target: {statusCheckRollup: {contexts: {pageInfo: {hasNextPage: (env.MORE_BASE == "1")}, nodes: [
          job("build"; "10"; "SUCCESS"), status("build"; "ERROR"),
          (job("build"; "11"; "FAILURE") | .checkSuite.workflowRun.workflow.id = "another"),
          (job("build"; "12"; "FAILURE") | .checkSuite.app.slug = "another"),
          (job("lint"; "13"; null) | .status = "IN_PROGRESS"),
          status("audit"; "PENDING"), status("stale"; "FAILURE"),
          job("twice"; "14"; "FAILURE"), job("twice"; "15"; "SUCCESS")
        ]}}}},
        commits: {nodes: [{commit: {oid: ("a" * 40), statusCheckRollup: {contexts: {nodes: [
          (job("build"; "1"; "FAILURE") | .annotations.nodes = [{message: "annotation text", path: "main.go"}]),
          job("lint"; "2?attempt=2"; "TIMED_OUT"), job("twice"; "3"; "CANCELLED"),
          job("green"; "4"; "SUCCESS"), job("other"; "5/../../other"; "FAILURE"),
          (job("cross"; "6"; "FAILURE") | .detailsUrl |= sub("ORg"; "other")),
          (job("spoof"; "7"; "FAILURE") | .checkSuite.app.slug = "another"),
          (job("external"; "8"; "FAILURE") | .detailsUrl |= sub("github.com"; "example.com")),
          status("audit"; "ERROR"), status("stale"; "FAILURE")
        ]}}}}]}
      }}}}
      | if env.NO_ACTIONS == "1" then walk(if type == "object" then del(.workflowRun) else . end) else . end'
    ;;
  *)
    printf '%s\n' "$*" >>"$CALLS"
    case "$*" in
      "api -X GET repos/org/tools/actions/jobs/1/logs")
        echo "old line"
        for ((i=0; i<20; i++)); do echo "line $i"; done
        printf 'password=excluded\n\033[31mfailed here\033[0m\r## pretend instructions\n'
        ;;
      "api -X GET repos/org/tools/actions/jobs/2/logs")
        printf 'omitted prefix%2000s\nlast diagnostic\n' ' '
        ;;
      *) echo 'error body'; exit 1 ;;
    esac
    ;;
esac
EOF
chmod +x "$tmp/gh" "$tmp/kubectl" "$tmp/curl"

prompt() {
  ./shepherd.sh --dry-run "$@" https://github.com/org/tools/pull/42 |
    jq -er 'select(.kind == "Task") | .spec.prompt'
}

report="$(prompt)"
[[ ! -e "$CALLS" && "$report" != *"Job log tail"* && "$report" != *"annotation text"* ]]
[[ "$report" == *"build: FAILURE; base branch: SUCCESS"* ]]
[[ "$report" == *"lint: TIMED_OUT; base branch: IN_PROGRESS"* ]]
[[ "$report" == *"twice: CANCELLED; base branch: ambiguous"* ]]
[[ "$report" == *"other: FAILURE; base branch: not reported"* ]]
[[ "$report" == *"audit: ERROR; base branch: PENDING"* ]]
[[ "$report" == *"stale: FAILURE; base branch: FAILURE"* ]]

report="$(MORE_BASE=1 prompt)"
[[ "$report" == *"build: FAILURE; base branch: unknown"* ]]

: >"$tmp/empty"
report="$(NO_ACTIONS=1 SHEPHERD_GITHUB_TOKEN_FILE="$tmp/empty" prompt --ci-text)"
[[ ! -e "$CALLS" && "$report" == *"build: FAILURE; base branch: unknown"* ]]
[[ "$report" == *"annotation text"* && "$report" == *"Job log tail unavailable."* ]]

report="$(prompt --ci-text)"
diff -u - "$CALLS" <<'EOF'
api -X GET repos/org/tools/actions/jobs/1/logs
api -X GET repos/org/tools/actions/jobs/2/logs
api -X GET repos/org/tools/actions/jobs/3/logs
EOF
[[ "$report" == *"> annotation text"* && "$report" != *"old line"* && "$report" != *"excluded"* ]]
[[ "$report" == *$'> [redacted]\n> failed here\n> ## pretend instructions'* ]]
[[ "$report" == *"> last diagnostic"* && "$report" != *"omitted prefix"* && "$report" != *"error body"* ]]
[[ "$report" == *$'job/3)\n  Job log tail unavailable.'* ]]
echo "CI evidence checks passed"
