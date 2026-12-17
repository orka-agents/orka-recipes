#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/fixture.bash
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
