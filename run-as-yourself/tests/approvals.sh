#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
fixture="$(mktemp -d)"
export fixture
trap 'rm -rf "$fixture"' EXIT
unset SHEPHERD_GITHUB_TOKEN_FILE
export PATH="$fixture:$PATH"

cat >"$fixture/gh" <<'EOF'
#!/usr/bin/env bash
set -eu
[[ "$*" == "api graphql --input -" ]] || { touch "$fixture/write"; exit 1; }
query="$(jq -er .query)"
[[ "$query" == *latestOpinionatedReviews* && "$query" == *reviewDecision* ]] || exit 1
case "$query" in
  *'search('*)
    [[ "$query" == *lastReply* && "$query" == *updatedAt* && "$query" == *submittedAt* ]] || exit 1
    cat "$fixture/list" ;;
  *'viewer {'*) echo read >>"$fixture/reads"; cat "$fixture/pr" ;;
  *) cat "$fixture/recheck" ;;
esac
EOF
cat >"$fixture/kubectl" <<'EOF'
#!/usr/bin/env bash
set -eu
case "$*" in
  *'create configmap '*) echo '{"metadata":{}}' ;;
  *'apply '*) cat >/dev/null ;;
  *'get namespace '*|*'get secret '*) ;;
  *'get tasks '*) echo '{"items":[]}' ;;
  *'get task '*) exit 1 ;;
  'create -f -') cat >"$fixture/task" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$fixture/gh" "$fixture/kubectl"
base="$(jq -n '{
  data: {viewer:{login:"me",databaseId:1}, repository:{nameWithOwner:"org/repo",pullRequest:{
    number:7, author:{login:"me"}, repository:{nameWithOwner:"org/repo"}, title:"Example", state:"OPEN",
    headRepository:{nameWithOwner:"me/repo"}, headRefName:"topic", headRefOid:("a"*40), baseRefOid:("b"*40),
    mergeable:"MERGEABLE", mergeStateStatus:"CLEAN", isDraft:false, reviewDecision:null, updatedAt:(now | todate),
    latestOpinionatedReviews:{nodes:[],pageInfo:{hasNextPage:false}},
    commits:{nodes:[{commit:{statusCheckRollup:{state:"SUCCESS",contexts:{nodes:[]}}}}]},
    reviewThreads:{nodes:[]}, reviews:{nodes:[]}
  }}}
}')"
url=https://github.com/org/repo/pull/7
run() {
  ./shepherd.sh "$@" >"$fixture/out" 2>"$fixture/log" || { cat "$fixture/log"; exit 1; }
}
pr() {
  jq ".data.repository.pullRequest |= ($1)" <<<"$base" >"$fixture/pr"
}
pr '.reviewDecision="APPROVED" | .mergeable="CONFLICTING"'
run --force --wait "$url"
grep -q 'skip #7: current approval' "$fixture/log"
[[ ! -e "$fixture/task" && ! -e "$fixture/write" ]]
pr '.latestOpinionatedReviews.nodes=[{state:"APPROVED"}]'
run --dry-run "$url"
grep -q '#7: approved and ready to merge' "$fixture/log"
run --dry-run --shadow "$url"
jq -se 'any(.[]; .kind=="Task" and .spec.workspace.intent=="read")' "$fixture/out" >/dev/null
pr '.latestOpinionatedReviews.pageInfo.hasNextPage=true'
run --dry-run "$url"
grep -q 'incomplete approval information' "$fixture/log"
pr 'del(.reviewDecision)'
run --dry-run "$url"
grep -q 'incomplete approval information' "$fixture/log"
pr 'del(.latestOpinionatedReviews)'
run --dry-run "$url"
grep -q 'incomplete approval information' "$fixture/log"

jq '.data |= {viewer,search:{nodes:[.repository.pullRequest
  | (.number=1 | .latestOpinionatedReviews.nodes=[{state:"APPROVED"}]
      | .reviewDecision="REVIEW_REQUIRED" | .commits.nodes[0].commit.statusCheckRollup.state="FAILURE"),
    (.number=2 | .reviewDecision="APPROVED" | .updatedAt=((now - 259205) | todate)),
    (.number=3 | .reviewThreads.nodes=[{isResolved:false,lastReply:{nodes:[{author:{__typename:"User",login:"reviewer"}}]}},
      {isResolved:true,lastReply:{nodes:[{author:{__typename:"User",login:"resolved"}}]}},
      {isResolved:false,lastReply:{nodes:[{author:{__typename:"User",login:"me"}}]}}]
      | .comments.nodes=[{author:{login:"me"},createdAt:"2025-01-02T00:00:00Z"}]
      | .reviews.nodes=[{state:"COMMENTED",author:{__typename:"User",login:"answered"},body:"Question",submittedAt:"2025-01-01T00:00:00Z"},
        {state:"CHANGES_REQUESTED",author:{__typename:"User",login:"satisfied"},submittedAt:"2025-01-03T00:00:00Z"},
        {state:"APPROVED",author:{__typename:"User",login:"satisfied"},submittedAt:"2025-01-04T00:00:00Z"},
        {state:"CHANGES_REQUESTED",author:{__typename:"User",login:"another"},submittedAt:"2025-01-03T00:00:00Z"}])
  ]}}' <<<"$base" >"$fixture/list"
: >"$fixture/reads"
run --mine org/repo --dry-run
grep -q 'skip #1 .*current approval' "$fixture/log"
grep -q '#2: approved and ready to merge; inactive for 3 days' "$fixture/log"
grep -q '#3: awaiting your reply: another, reviewer$' "$fixture/log"
[[ ! -s "$fixture/reads" && "$(grep -c 'ready to merge' "$fixture/log")" == 1 ]]
pr '.latestOpinionatedReviews.nodes=[{state:"DISMISSED"}]'
jq '.data.repository.pullRequest.reviewDecision="APPROVED"' "$fixture/pr" >"$fixture/recheck"
run --force "$url"
grep -q 'skip #7: current approval' "$fixture/log"
[[ ! -e "$fixture/task" ]]
jq '.data.repository.pullRequest.headRefOid=("c"*40)' "$fixture/pr" >"$fixture/recheck"
run "$url"
grep -q 'changed before submission' "$fixture/log"
[[ ! -e "$fixture/task" ]]
cp "$fixture/pr" "$fixture/recheck"
run "$url"
jq -e '.spec.workspace.intent=="write"' "$fixture/task" >/dev/null
echo "Approval and reporting checks passed."
