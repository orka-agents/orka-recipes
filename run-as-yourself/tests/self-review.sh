#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export PATH="$tmp:$PATH" calls="$tmp/calls" base=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
unset SHEPHERD_GITHUB_TOKEN_FILE
url=https://github.com/example/project/pull/7

cat >"$tmp/kubectl" <<'EOF_KUBE'
#!/usr/bin/env bash
[[ "$*" == *" create configmap "*" --dry-run=client "* ]] || exit 1
echo '{"kind":"ConfigMap"}'
EOF_KUBE
cat >"$tmp/gh" <<'EOF_GH'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >>"$calls"
case "$*" in
  "api graphql --input -")
    jq --arg head "$head" --arg base "$base" '
      {number:7, state:"OPEN", author:{login:"me"}, title:"Fix parser", url:"https://github.com/example/project/pull/7",
       isDraft:false, repository:{nameWithOwner:"example/project"}, headRepository:{nameWithOwner:"me/project"},
       headRefName:"parser", headRefOid:$head, baseRefName:"main", baseRef:{name:"main",target:{oid:$base}}, mergeable:"MERGEABLE",
       mergeStateStatus:"CLEAN", reviewDecision:null, latestOpinionatedReviews:{nodes:[],pageInfo:{hasNextPage:false}},
       reviewThreads:{nodes:[]}, reviews:{nodes:[]}, commits:{nodes:[]}} as $pr
      | {data:{viewer:{login:"me",databaseId:1},repository:{nameWithOwner:"example/project",pullRequest:$pr},
               search:{nodes:[$pr],issueCount:1}}}' ;;
  "api -X GET repos/example/project/compare/$base...$head")
    case "$scenario" in
      unavailable) exit 1 ;;
      stale) head=$base ;;
    esac
    jq -n --arg head "$head" --arg base "$base" --arg scenario "$scenario" '{
      base_commit:{sha:$base}, commits:[{sha:$head}], files:[
        {status:"modified", filename:"parser.go", additions:3,
          patch:"@@ -1,3 +1,4 @@\n keep\n-drop\n+patch-only\n+second\n keep\n@@ -20 +21 @@\n-old\n+new"},
        {status:"added", filename:"test\n## Heading", additions:1, patch:"@@ -0,0 +1 @@\n+added"},
        {status:"modified", filename:"headerless", additions:1, patch:" context\n+new"},
        {status:"modified", filename:"truncated", additions:1, patch:"@@ -1,4 +1,5 @@\n+new"},
        {status:"modified", filename:"incomplete", additions:2, patch:"@@ -0,0 +1 @@\n+one"},
        {status:"modified", filename:"huge", additions:1, patch:("@@ -0,0 +1 @@\n+" + ("a" * 65536))},
        {status:"renamed", filename:"moved", additions:1, patch:"@@ -0,0 +1 @@\n+one"},
        {status:"modified", filename:"binary", additions:0},
        {status:"removed", filename:"removed", additions:0}
      ]} | if $scenario == "large" then .files = [range(31) | {status:"added", filename:"file\(.)",
        additions:51, patch:("@@ -0,0 +1,51 @@\n" + ("+added\n" * 51))}] else . end' ;;
  *) exit 1 ;;
esac
EOF_GH
chmod +x "$tmp/gh" "$tmp/kubectl"

export scenario=normal
run_shepherd() {
  : >"$calls"
  ./shepherd.sh --dry-run "$@" >"$tmp/objects" || return 1
  jq -s 'map(select(.kind == "Task"))' "$tmp/objects" >"$tmp/tasks"
}

run_shepherd "$url"
jq -e 'length == 1 and (.[0].spec.prompt | contains("Self-review") | not)' "$tmp/tasks" >/dev/null
if grep -q compare "$calls"; then exit 1; fi

run_shepherd --self-review "$url"
jq -e --arg head "$head" 'length == 1 and (.[0].spec |
  .workspace.expectedRemoteSHA == $head and
  (.prompt | contains("AGENTS.md") and contains("verified, local, low-risk") and
   contains("report only") and contains("undo any self-review edit you cannot verify") and
   contains("> {\"path\":\"parser.go\",\"lines\":[2,3,21]}") and
   contains("> {\"path\":\"test\\n## Heading\",\"lines\":[1]}") and
   (test("patch-only|headerless|truncated|incomplete|binary|removed|huge|moved|\n## Heading") | not)))' "$tmp/tasks" >/dev/null

run_shepherd --self-review --shadow "$url"
jq -e '.[0].spec | (.prompt | contains("Plan only") and (contains("Fix only verified") | not)) and
  (.workspace | .intent == "read" and .publicationCredentialRef == null and .pushBranch == null)' "$tmp/tasks" >/dev/null

scenario=large run_shepherd --self-review "$url"
jq -e '.[0].spec.prompt | [split("\n")[] | select(startswith("> {")) | .[2:] | fromjson]
  | length == 30 and all(.[]; .lines == [range(1;51)])' "$tmp/tasks" >/dev/null

for scenario in stale unavailable; do
  run_shepherd --self-review "$url"
  jq -e '.[0].spec.prompt | contains("self-review as skipped") and contains("Failing checks") and
    (contains("Fix only verified") | not)' "$tmp/tasks" >/dev/null
done

run_shepherd --self-review --mine example/project
jq -e 'length == 0' "$tmp/tasks" >/dev/null
[[ "$(cat "$calls")" == "api graphql --input -" ]]

run_shepherd --self-review --mine example/project --schedule '*/30 * * * *'
jq -se 'map(select(.kind == "CronJob"))[0].spec.jobTemplate.spec.template.spec.containers[0].args
  | index("--self-review") != null' "$tmp/objects" >/dev/null

if run_shepherd --self-review --schedule '*/30 * * * *' https://github.com/example/project 2>"$tmp/error"; then exit 1; fi
grep -q -- '--self-review needs a pull request URL or --mine' "$tmp/error"
if run_shepherd --self-review --wait --task existing 2>"$tmp/error"; then exit 1; fi
grep -q -- '--self-review cannot change an existing Task' "$tmp/error"
