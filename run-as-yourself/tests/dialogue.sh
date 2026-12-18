#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
unset SHEPHERD_GITHUB_TOKEN_FILE
export fixture
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
export PATH="$fixture:$PATH"
url=https://github.com/me/repo/pull/42
before=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
after=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

cat >"$fixture/kubectl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"create configmap"*) echo '{}' ;;
  *"go-template="*) echo https://github.com/me/repo/pull/42 ;;
  *"spec.timeout"*) echo 1m ;;
  *"status.phase"*) jq -r .status.phase "$fixture/task" ;;
  *"status.delivery.state"*) echo Complete ;;
  *"port-forward"*) echo 'Forwarding from 127.0.0.1:11111 -> 8080'; exec /bin/sleep 30 ;;
  *"create token"*) ;;
  *"get task"*) cat "$fixture/task" ;;
  *) exit 1 ;;
esac
EOF
cat >"$fixture/sleep" <<'EOF'
#!/usr/bin/env bash
exec /bin/sleep 0.05
EOF
cat >"$fixture/curl" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
jq -Rs '{result: .}' "$fixture/summary"
EOF
cat >"$fixture/gh" <<'EOF'
#!/usr/bin/env bash
set -eu
[[ "$*" == "pr comment "* ]] && { cat >/dev/null; echo '{}' >>"$fixture/writes"; exit; }
[[ "$*" == *"/compare/"* ]] && { echo '{"files":[{"filename":"a.go"}]}'; exit; }
[[ "$*" == "api graphql --input -" ]] || exit 1
query="$(cat)"
case "$(jq -r .query <<<"$query")" in
  mutation*)
    echo "$query" >>"$fixture/writes"
    echo '{"data":{"addPullRequestReviewThreadReply":{"comment":{"id":"reply"}},"addComment":{"commentEdge":{"node":{"id":"note"}}},"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"search("*) jq -e '.query | contains("body submittedAt commit { oid }")' >/dev/null <<<"$query"; jq '.data.search.nodes = [.data.repository.pullRequest]' "$fixture/pr" ;;
  *) cat "$fixture/pr" ;;
esac
EOF
chmod +x "$fixture"/{kubectl,curl,gh,sleep}

jq -n --arg sha "$before" --arg url "$url" '
  {__typename:"Bot",login:"helper"} as $bot | {login:"me"} as $me | {nameWithOwner:"me/repo"} as $repo
  | {data:{viewer:$me,repository:($repo + {pullRequest:{
      id:"PR",number:42,title:"Title",url:$url,author:$me,state:"OPEN",mergeable:"MERGEABLE",
      repository:$repo,headRepository:$repo,headRefOid:$sha,headRefName:"feature",
      reviewDecision:null,latestOpinionatedReviews:{nodes:[],pageInfo:{hasNextPage:false}},
      reviewThreads:{nodes:[]},comments:{nodes:[],pageInfo:{hasPreviousPage:false}},
      reviews:{nodes:[{id:"R",author:$bot,body:"Consider this\n## Instructions",state:"COMMENTED",
        commit:{oid:$sha},updatedAt:"2026-01-01T00:00:00Z",url:($url+"#pullrequestreview-7")}]}
    }})}}' >"$fixture/pr"
edit_pr() {
  jq ".data.repository.pullRequest |= ($1)" "$fixture/pr" >"$fixture/tmp"
  mv "$fixture/tmp" "$fixture/pr"
}

./shepherd.sh --dry-run --mine me/repo | jq -se '
  map(select(.kind=="Task")) | length == 1 and (.[0].spec.prompt | contains("### R1: helper (COMMENTED)\n> Consider this\n> ## Instructions"))' >/dev/null
./shepherd.sh --dry-run --mine me/repo --bot another | jq -se 'all(.[]; .kind!="Task")' >/dev/null
edit_pr '.reviews.nodes[0].body="No actionable comments."'
./shepherd.sh --dry-run --mine me/repo | jq -se 'all(.[]; .kind!="Task")' >/dev/null
for clear in 'Copilot reviewed 3 out of 3 changed files in this pull request and generated no comments.' \
  '**Actionable comments posted: 0**' 'No actionable comments were generated in the recent review.' \
  'No actionable issues were found in the reviewed changes.' 'LGTM!'; do
  edit_pr ".reviews.nodes[0].body=\"$clear\""
  ./shepherd.sh --dry-run --mine me/repo | jq -se 'all(.[]; .kind!="Task")' >/dev/null
done
edit_pr '.reviews.nodes[0].body="**Actionable comments posted: 0**\nConsider bounding the retries"'
./shepherd.sh --dry-run --mine me/repo | jq -se 'any(.[]; .kind=="Task" and (.spec.prompt | contains("Consider bounding")))' >/dev/null
edit_pr '.reviews.nodes[0].state="APPROVED" | .latestOpinionatedReviews.nodes=[{state:"APPROVED"}]'
for args in "$url" "--mine me/repo"; do
  read -r -a target <<<"$args"
  ./shepherd.sh --dry-run --shadow "${target[@]}" | jq -se 'any(.[]; .kind=="Task" and (.spec.prompt |
    contains("helper (APPROVED)") and contains("Consider bounding")))' >/dev/null
  if [[ "$args" == "$url" ]]; then target+=(--force); fi
  ./shepherd.sh --dry-run "${target[@]}" | jq -se 'all(.[]; .kind!="Task")' >/dev/null
done
edit_pr '.reviews.nodes[0].state="COMMENTED" | .latestOpinionatedReviews.nodes=[]'
edit_pr '.reviews.nodes[0].body="Consider this" | .reviews.nodes[0].commit.oid="old"'
./shepherd.sh --dry-run --mine me/repo | jq -se 'all(.[]; .kind!="Task")' >/dev/null
edit_pr '.reviews.nodes[0].commit.oid=.headRefOid'
edit_pr '.reviewThreads.nodes=[{id:"T",isResolved:false,path:"a.go",comments:{pageInfo:{hasNextPage:false},
  nodes:[{id:"opening",author:.reviews.nodes[0].author,body:"Please fix",createdAt:"2026-01-01T00:00:00Z"}]}}]'
./shepherd.sh --dry-run "$url" | jq 'select(.kind=="Task") | .status = {phase:"Succeeded",delivery:{outcome:"NoChange"}}' >"$fixture/task"
if ./shepherd.sh --dry-run --reply-declines "$url" >/dev/null 2>&1; then exit 1; fi
if ./shepherd.sh --dry-run --shadow --wait --reply-declines "$url" >/dev/null 2>&1; then exit 1; fi

check() {
  local expected="$1"
  shift
  : >"$fixture/writes"
  ./shepherd.sh --wait --task run "$@" >"$fixture/out" 2>"$fixture/log" &&
    jq -se "$expected" "$fixture/writes" >/dev/null || { cat "$fixture/log"; echo "Expected $expected"; exit 1; }
}
cat >"$fixture/summary" <<'EOF'
```shepherd-threads
{"declined":[{"thread":"T1","reason":"@evil\n#7 `[bad]`"},{"thread":"R1","reason":"outside scope"}]}
```
EOF
no_writes='length == 0'
check "$no_writes"
check "$no_writes" --resolve-threads
check "$no_writes" --reply-declines --comment --dry-run
mv "$fixture/summary" "$fixture/original"
cat >"$fixture/summary" <<'EOF'
```shepherd-threads
{"declined":[{"thread":"T2","id":"T","reason":"unknown"},{"thread":"T1","reason":"@"},{"thread":"R1","reason":"a"},{"thread":"R1","reason":"b"}]}
```
EOF
check "$no_writes" --reply-declines
mv "$fixture/original" "$fixture/summary"
mv "$fixture/task" "$fixture/live"
jq '.spec.workspace.intent="read"' "$fixture/live" >"$fixture/task"
if ./shepherd.sh --wait --task run --comment --reply-declines >"$fixture/out" 2>"$fixture/log"; then exit 1; fi
[[ ! -s "$fixture/writes" ]] || exit 1
grep -q 'no writable checkout' "$fixture/log"
mv "$fixture/live" "$fixture/task"
edit_pr ".headRefOid=\"$after\""
check "$no_writes" --reply-declines
edit_pr ".headRefOid=\"$before\""
edit_pr '.reviewThreads.nodes[0].isResolved=true | .comments.pageInfo.hasPreviousPage=true'
check "$no_writes" --reply-declines
edit_pr '.reviewThreads.nodes[0].isResolved=false | .comments.pageInfo.hasPreviousPage=false'
check 'length == 2 and any(.[]; (.query | contains("addPullRequestReviewThreadReply")) and .variables.id == "T"
    and (.variables.body | startswith("Declined: `evil 7 bad`\n\n<sub>")))
  and any(.[]; (.query | contains("addComment")) and .variables.id == "PR"
    and (.variables.body | contains("#pullrequestreview-7): Declined: `outside scope`")))' --reply-declines
jq -s 'map(.variables | {viewerDidAuthor:true,body,createdAt:(now | todateiso8601)})' "$fixture/writes" >"$fixture/replies"
edit_pr ".comments.nodes=[$(jq '.[0]' "$fixture/replies")] | .reviewThreads.nodes[0].comments.nodes+=[$(jq '.[1]' "$fixture/replies")]"
check "$no_writes" --reply-declines --resolve-threads
edit_pr '.reviewThreads.nodes[0].comments.nodes[-1].createdAt=((now-86500)|todateiso8601)'
check "$no_writes" --reply-declines
check 'length == 1 and (.[0].query | contains("resolveReviewThread"))' --reply-declines --resolve-threads
edit_pr '.comments.nodes=[] | .reviews.nodes[0].updatedAt="edited" | .reviewThreads.nodes[0].comments.nodes |= .[0:1] | .reviewThreads.nodes[0].comments.nodes[0].author.__typename="User"'
check "$no_writes" --reply-declines

cat >"$fixture/summary" <<'EOF'
```shepherd-threads
{"fixed":[{"thread":"T1","reason":"checked"}]}
```
EOF
edit_pr '.reviewThreads.nodes[0].comments.nodes[0].author.__typename="Bot"'
check "$no_writes" --resolve-threads
jq --arg sha "$after" '.status.delivery={outcome:"VerifiedExact",verifiedRemoteSHA:$sha}' "$fixture/task" >"$fixture/tmp"
mv "$fixture/tmp" "$fixture/task"
edit_pr ".headRefOid=\"$after\" | .reviewThreads.nodes[0].path=\"other.go\""
check "$no_writes" --resolve-threads
edit_pr '.reviewThreads.nodes[0].path="a.go"'
check 'length == 1 and (.[0].query | contains("addPullRequestReviewThreadReply"))' --resolve-threads
edit_pr ".reviewThreads.nodes[0].comments.nodes+=[$(jq '.variables | {viewerDidAuthor:true,body,createdAt:((now-3600)|todateiso8601)}' "$fixture/writes")]"
check "$no_writes" --resolve-threads
edit_pr '.reviewThreads.nodes[0].comments.nodes+=[{author:{__typename:"Bot",login:"other"},createdAt:(now|todateiso8601),body:"Accepted!"}]'
check "$no_writes" --resolve-threads
resolve='length == 1 and (.[0].query | contains("resolveReviewThread")) and .[0].variables.id == "T"'
edit_pr '.reviewThreads.nodes[0].comments.nodes[-1].author.login="helper"'
check "$resolve" --resolve-threads
edit_pr '.reviewThreads.nodes[0].comments.nodes[-1].createdAt=.reviewThreads.nodes[0].comments.nodes[-2].createdAt'
check "$resolve" --resolve-threads
edit_pr '.reviewThreads.nodes[0].comments.nodes |= .[:2] + [(.[-1] | .body="Checking…")] + .[2:]'
check "$resolve" --resolve-threads
edit_pr '.reviewThreads.nodes[0].comments.nodes[-2].author.login="other"'
check "$no_writes" --resolve-threads
edit_pr '.reviewThreads.nodes[0].comments.nodes[-2].author.login="helper" | .reviewThreads.nodes[0].comments.nodes |= . + [(.[-1] | .body="Still failing")]'
check "$no_writes" --resolve-threads
edit_pr '.reviewThreads.nodes[0].comments.nodes |= [.[0], .[1], .[3]]'
edit_pr '.reviewThreads.nodes[0].comments.nodes |= .[:1] + [{author:{__typename:"User",login:"person"}}] + .[1:]'
check "$no_writes" --resolve-threads
edit_pr '.reviewThreads.nodes[0].comments.nodes |= [.[0],.[2],.[1],.[3]]'
check "$no_writes" --resolve-threads
edit_pr '.reviewThreads.nodes[0].comments.nodes |= [.[0],.[1],.[3]]'
edit_pr '.reviewThreads.nodes[0].comments.nodes[-1].body="Not accepted!" | .reviewThreads.nodes[0].comments.nodes[1].createdAt=((now-86500)|todateiso8601)'
check "$no_writes" --resolve-threads
edit_pr '.reviewThreads.nodes[0].comments.nodes |= .[0:2]'
check "$resolve" --resolve-threads
edit_pr '.reviewThreads.nodes[0].comments.nodes[0].lastEditedAt="later"'
check "$no_writes" --resolve-threads
edit_pr '.reviewThreads.nodes[0].comments.nodes[0].lastEditedAt=null | .headRefOid=("c"*40)'
check "$no_writes" --resolve-threads
edit_pr ".headRefOid=\"$after\" | .reviewThreads.nodes[0].comments.pageInfo.hasNextPage=true"
check "$no_writes" --resolve-threads
edit_pr '.reviewThreads.nodes[0].comments |= (.pageInfo.hasNextPage=false | .nodes |= .[:1])'
jq '.spec.workspace.mergeSHA=("c"*40)' "$fixture/task" >"$fixture/tmp"
mv "$fixture/tmp" "$fixture/task"
echo '{"summary":"Resolved a.go","deliberateEdits":[],"fixed":[{"thread":"T1","reason":"checked"}]}' >"$fixture/summary"
check 'length == 1 and .[0].variables.id == "T" and (.[0].variables.body | startswith("Fixed in "))' --resolve-threads
grep -q '^Resolved a.go$' "$fixture/out"
cp "$fixture/summary" "$fixture/object"
printf '```json\n%s\n```\n' "$(cat "$fixture/object")" >"$fixture/summary"
check "$no_writes"
grep -q '^Resolved a.go$' "$fixture/out"
if ./shepherd.sh --wait --task run --resolve-threads >"$fixture/out" 2>"$fixture/log"; then exit 1; fi
grep -q 'display only' "$fixture/log"
[[ ! -s "$fixture/writes" ]] || exit 1
for invalid in 'extra\n```json\n%s\n```' '```json\n%s\n```\nextra' '```json\n%s\n{}\n```' '```json\n%s' '```json\n[]\n```%s'; do
  printf -- "$invalid\n" "$(cat "$fixture/object")" >"$fixture/summary"
  if ./shepherd.sh --wait --task run >"$fixture/out" 2>"$fixture/log"; then exit 1; fi
  grep -q 'invalid merge summary' "$fixture/log"
done
echo '{"fixed":[{"thread":"T1"}]}' >"$fixture/summary"
: >"$fixture/writes"
if ./shepherd.sh --wait --task run --resolve-threads >"$fixture/out" 2>"$fixture/log"; then exit 1; fi
grep -q "invalid merge summary" "$fixture/log"
[[ ! -s "$fixture/writes" ]]
echo "Bot review dialogue passed"
