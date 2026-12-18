#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/fixture.bash

pr '.commits.nodes[0].commit |= (.message="Original" | .statusCheckRollup={state:"FAILURE",contexts:{nodes:[
  {__typename:"CheckRun",name:"unit",conclusion:"FAILURE",detailsUrl:"old",checkSuite:{app:{slug:"ci"},workflowRun:{workflow:{id:"w"}}}},
  {__typename:"StatusContext",context:"lint",state:"ERROR"},
  {__typename:"StatusContext",context:"docs",state:"SUCCESS"}
]}})'
cp "$fixture/pr" "$fixture/recheck"
run "$url"
jq -e '(.spec.workspace.commitMessage | contains("Orka-Shepherd:") | not) and
  (.metadata.annotations["orka-run-as-yourself/failures"] | fromjson ==
    [["CheckRun","unit","ci","w"],["StatusContext","lint",null,null]])' "$fixture/task" >/dev/null
mv "$fixture/task" "$fixture/first"

run --dry-run --automation-trailer --signoff "$url"
jq -se 'any(.[]; .kind=="Task" and (.spec.workspace.commitMessage |
  contains("\n\nOrka-Shepherd: automated\nSigned-off-by: me <")))' "$fixture/out" >/dev/null
run --dry-run --automation-trailer --mine org/repo --schedule '*/30 * * * *'
jq -se 'any(.[]; .kind=="CronJob" and (.spec.jobTemplate.spec.template.spec.containers[0].args |
  index("--automation-trailer") != null))' "$fixture/out" >/dev/null
for mode in --shadow --task --schedule; do
  args=("$mode" "$url")
  if [[ "$mode" == --schedule ]]; then args=(--schedule '*/30 * * * *' https://github.com/org/repo); fi
  if ./shepherd.sh --dry-run --automation-trailer --wait "${args[@]}" >"$fixture/out" 2>"$fixture/log"; then exit 1; fi
  grep -q -- '--automation-trailer needs' "$fixture/log"
done

jq '{items:[. + {status:{phase:"Succeeded",delivery:{outcome:"VerifiedExact",verifiedRemoteSHA:("c"*40)}}}]}' \
  "$fixture/first" >"$fixture/history"
cp "$fixture/history" "$fixture/tasks"
update() {
  jq ".data.repository.pullRequest |= ($1)" "$fixture/pr" >"$fixture/recheck"
  cp "$fixture/recheck" "$fixture/pr"
}
update '.headRefOid=("d"*40) | .commits.nodes[0].commit.statusCheckRollup.contexts.nodes |=
  [.[0] + {detailsUrl:"new"}, .[2] + {state:"FAILURE"}]'
cp "$fixture/pr" "$fixture/complete"
update '.commits.nodes[0].commit.statusCheckRollup.contexts |= (.pageInfo.hasNextPage=true | .nodes |= .[1:])'
run --force "$url"
[[ ! -e "$fixture/task" ]] || exit 1
grep -q 'incomplete CI results' "$fixture/log"
cp "$fixture/complete" "$fixture/pr"
cp "$fixture/complete" "$fixture/recheck"
for change in 'del(.metadata.annotations["orka-run-as-yourself/failures"])' \
  '.metadata.annotations["orka-run-as-yourself/failures"]="broken"' \
  '.metadata.annotations["orka-run-as-yourself/failures"]="[null]"'; do
  jq ".items[0] |= ($change)" "$fixture/history" >"$fixture/tasks"
  run --force "$url"
  [[ ! -e "$fixture/task" ]] || exit 1
  grep -q 'unknown failure history' "$fixture/log"
done
run --shadow "$url"
mv "$fixture/task" "$fixture/read"
update '.commits.nodes[0].commit.statusCheckRollup |= (.state="SUCCESS" | .contexts.nodes=[])'
run "$url"
mv "$fixture/task" "$fixture/clean"
cp "$fixture/complete" "$fixture/pr"
cp "$fixture/complete" "$fixture/recheck"
jq '.items[0].metadata.annotations["orka-run-as-yourself/failures"]="[]"' "$fixture/history" >"$fixture/tasks"
run "$url"
mv "$fixture/task" "$fixture/known"
cp "$fixture/history" "$fixture/tasks"
run --force "$url"
[[ ! -e "$fixture/task" ]] || exit 1
grep -q 'previous shepherd commit' "$fixture/log"
jq '.data |= {viewer,search:{nodes:[.repository.pullRequest]}}' "$fixture/pr" >"$fixture/list"
run --mine org/repo
[[ ! -e "$fixture/task" ]] || exit 1
grep -q 'previous shepherd commit' "$fixture/log"
run --shadow "$url"
jq -e '.spec.workspace.intent == "read"' "$fixture/task" >/dev/null
mv "$fixture/task" "$fixture/shadow"
update '.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[0].checkSuite.workflowRun.workflow.id="another"'
run "$url"
mv "$fixture/task" "$fixture/different"
update '.commits.nodes[0].commit.statusCheckRollup.contexts.nodes=[{__typename:"StatusContext",context:"lint",state:"FAILURE"}]'
run "$url"
[[ ! -e "$fixture/task" ]] || exit 1
grep -q 'previous shepherd commit' "$fixture/log"

for change in '.status.delivery.outcome="NoChange"' '.metadata.annotations["orka-run-as-yourself/pull-request"]="another"' \
  '.metadata.labels["orka-run-as-yourself/mode"]="shadow"'; do
  jq ".items[0] |= ($change)" "$fixture/history" >"$fixture/tasks"
  run "$url"
  mv "$fixture/task" "$fixture/allowed"
done
echo '{"items":[]}' >"$fixture/tasks"
for marker in "Prepared by an Orka agent Task." "Orka-Shepherd: automated"; do
  update ".commits.nodes[0].commit.message=\"Message\\n\\n$marker\""
  run --force "$url"
  [[ ! -e "$fixture/task" ]] || exit 1
  grep -q 'already pushed this head' "$fixture/log"
done
echo "Automated commit checks passed."
