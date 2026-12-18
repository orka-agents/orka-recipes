#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/fixture.bash

mv "$fixture/gh" "$fixture/read-gh"
mv "$fixture/kubectl" "$fixture/read-kubectl"
cat >"$fixture/gh" <<'EOF'
#!/usr/bin/env bash
set -eu
case "$*" in
  "api graphql --input -")
    request="$(cat)"
    query="$(jq -er .query <<<"$request")"
    [[ "$query" == *'search('* || "$query" == *'baseRef { name target { ... on Commit { oid'* ]] || exit 1
    exec read-gh "$@" <<<"$request" ;;
  "api -X GET repos/"*"/compare/"*)
    [[ "$4" == *"/compare/$(jq -r '.data.repository.pullRequest | .baseRef.target.oid + "..." + .headRefOid' "$fixture/pr")" ]] || exit 1
    cat "$fixture/comparison" ;;
  "api -X POST repos/me/repo/git/refs --input -")
    echo backup >>"$fixture/order"
    cat >"$fixture/backup"
    if [[ -f "$fixture/recheck-after-backup" ]]; then cp "$fixture/recheck-after-backup" "$fixture/recheck"; fi
    [[ ! -f "$fixture/existing" ]] ;;
  "api -X GET repos/me/repo/git/ref/heads/backup/topic-aaaaaaa")
    echo verify >>"$fixture/order"
    cat "$fixture/ref" ;;
  *) touch "$fixture/write"; exit 1 ;;
esac
EOF
cat >"$fixture/kubectl" <<'EOF'
#!/usr/bin/env bash
set -eu
case "$*" in
  "create --dry-run=server --validate=strict -o json -f -")
    echo preflight >>"$fixture/order"
    jq '.spec.workspace |= (.createPR=false | walk(if type=="object" and has("name") then .key //= "token" else . end))' |
      jq "${mutation:-.}" ;;
  "create -f -") echo submit >>"$fixture/order"; cat >"$fixture/task" ;;
  *'go-template='*) echo https://github.com/me/repo/pull/7 ;;
  *'spec.timeout'*) echo 1m ;;
  *'status.phase'*) echo Succeeded ;;
  *'status.delivery.state'*) echo NoChange ;;
  *'get task run -o json') cat "$fixture/wait" ;;
  *'get task brief-'*' -o json') [[ -f "$fixture/named" ]] && cat "$fixture/named" ;;
  *'port-forward'*) exit 1 ;;
  *) exec read-kubectl "$@" ;;
esac
EOF
chmod +x "$fixture/gh" "$fixture/kubectl"
refuse() {
  local why="$1"
  shift
  if ./shepherd.sh "$@" >"$fixture/out" 2>"$fixture/log"; then cat "$fixture/log"; exit 1; fi
  grep -q -- "$why" "$fixture/log" || { cat "$fixture/log"; exit 1; }
  [[ ! -e "$fixture/task" ]]
}
input() {
  pr ".baseRefName=\"main\" | .baseRef={name:\"main\",target:{oid:.baseRefOid}} | ($1)"
  cp "$fixture/pr" "$fixture/recheck"
  jq '.data |= {viewer,search:{nodes:[.repository.pullRequest]}}' "$fixture/pr" >"$fixture/list"
  jq '.data.repository.pullRequest | {base_commit:{sha:.baseRef.target.oid},behind_by:2,commits:[{sha:.headRefOid}],
    files:[{filename:"a.go",status:"added",additions:1,patch:"@@ -0,0 +1 @@\n+added"}]}' "$fixture/pr" >"$fixture/comparison"
  : >"$fixture/order"
}
mine=https://github.com/me/repo/pull/7
for flag in --update-branch --review-brief; do
  refuse "new non-shadow Task" "$flag" --shadow "$mine"
  refuse "new non-shadow Task" "$flag" --wait --task run
  refuse "new non-shadow Task" "$flag" --schedule '*/30 * * * *' https://github.com/me/repo
  refuse "supports rebasing" "$flag" --update-strategy rebase "$mine"
  run --dry-run "$flag" --mine me/repo --schedule '*/30 * * * *'
  jq -se --arg flag "$flag" 'any(.[]; .kind=="CronJob" and
    (.spec.jobTemplate.spec.template.spec.containers[0].args | index($flag) != null))' "$fixture/out" >/dev/null
done
for flag in --comment --reply-declines --resolve-threads --update-branch --automation-trailer --signoff; do
  refuse "publishes only the brief" "$flag" --wait --review-brief "$mine"
done
input '.'
run --dry-run "$url"
jq -se 'any(.[]; .kind=="Task" and .spec.sessionRef==null and
  (.spec.workspace | .publication==null and .mergeSHA==null and .forgeCredentialRef==null))' "$fixture/out" >/dev/null
run --update-branch "$url"
grep -q 'requires a branch in your own base repository' "$fixture/log"
[[ ! -e "$fixture/task" && ! -s "$fixture/order" ]]
run --review-brief --read-with-token always --token-secret personal "$url"
[[ "$(paste -sd , "$fixture/order")" == preflight,submit ]]
jq -e '.metadata.labels["orka-run-as-yourself/mode"]=="brief" and
  .spec.agentRef.name=="pr-shepherd-brief" and .spec.sessionRef.create and .spec.sessionRef.append==false and
  (.spec.sessionRef.name | test("^brief-[0-9a-f]{48}$")) and
  (.spec.prompt | contains("entire answer is published") and contains("a.go") and
    (test("shepherd-threads|Fix only verified") | not)) and
  (.spec.workspace | .intent=="write" and .gitRepo=="https://github.com/org/repo.git" and
    .publicationGitRepo=="https://github.com/me/repo.git" and .pushBranch=="topic" and
    .ref==("a"*40) and .ref==.expectedRemoteSHA and .mergeSHA==null and
    .forgeCredentialRef.name=="personal" and .readCredentialRef.name=="personal" and
    .publicationReadCredentialRef.name=="personal" and .publicationCredentialRef.name=="personal" and
    .denyRepositoryControlPaths and .allowedPaths==[".github/workflows/orka-no-edits"] and
    .publication.comment=={source:"TaskResult",pullRequestNumber:7,maxBytes:8192})' "$fixture/task" >/dev/null
mv "$fixture/task" "$fixture/brief"
jq '{items:[.]}' "$fixture/brief" >"$fixture/tasks"
run --mine org/repo --review-brief
grep -q "already covers" "$fixture/log"
[[ ! -e "$fixture/task" ]]
run "$url"
jq -e '.spec.workspace.publication==null' "$fixture/task" >/dev/null
mv "$fixture/task" "$fixture/ordinary"
jq '.metadata.labels["orka-run-as-yourself/mode"]="brief" | {items:[.]}' "$fixture/ordinary" >"$fixture/tasks"
cp "$fixture/ordinary" "$fixture/named"
run --review-brief "$url"
jq -se '.[0].spec.sessionRef==.[1].spec.sessionRef and .[0].metadata.name!=.[1].metadata.name' \
  "$fixture/brief" "$fixture/task" >/dev/null
mv "$fixture/task" "$fixture/other-brief"
mv "$fixture/named" "$fixture/named-ordinary"
jq '.spec.sessionRef.name="unrelated" | {items:[.]}' "$fixture/brief" >"$fixture/tasks"
run --review-brief "$url"
mv "$fixture/task" "$fixture/own-brief"
jq '{items:[.]}' "$fixture/brief" >"$fixture/tasks"
input '.headRefOid=("c"*40) | .commits.nodes[0].commit.message="Orka-Shepherd: automated"'
run --mine org/repo --review-brief
jq -se '.[0].spec.sessionRef==.[1].spec.sessionRef and .[0].metadata.name!=.[1].metadata.name and
  .[1].spec.workspace.expectedRemoteSHA==("c"*40)' "$fixture/brief" "$fixture/task" >/dev/null
mv "$fixture/task" "$fixture/next"
input '.number=8'
run --review-brief https://github.com/org/repo/pull/8
jq -se '.[0].spec.sessionRef!=.[1].spec.sessionRef and .[1].spec.workspace.publication.comment.pullRequestNumber==8' \
  "$fixture/brief" "$fixture/task" >/dev/null
mv "$fixture/task" "$fixture/other"
echo '{"items":[]}' >"$fixture/tasks"
input '.mergeable="CONFLICTING"'
for mutation in 'del(.spec.workspace.publication)' 'del(.spec.workspace.allowedPaths)' '.spec.workspace.forgeCredentialRef.key="wrong"' \
  '.spec.workspace.denyRepositoryControlPaths=false' '.spec.sessionRef.name="other"'; do
  mutation="$mutation" refuse 'dropped publication fields' --review-brief "$url"
done
jq '.status.delivery={outcome:"NoChange",comment:{state:"Updated"}}' "$fixture/brief" >"$fixture/wait"
run --wait --task run
grep -q 'Review brief: Updated' "$fixture/log"
refuse 'cannot post additional' --wait --task run --comment
for state in Refused Skipped OutcomeUnknown; do
  jq --arg state "$state" '.status.delivery={outcome:"NoChange",comment:{state:$state,reason:"Blocked"}}' \
    "$fixture/brief" >"$fixture/wait"
  refuse 'could not verify review brief' --wait --task run
  grep -q "Review brief: $state (Blocked)" "$fixture/log"
done

base="$(jq '.data.repository.nameWithOwner="me/repo" | .data.repository.pullRequest.repository.nameWithOwner="me/repo"' <<<"$base")"
input '.reviewDecision="APPROVED"'
run --force --review-brief "$mine"
run --force --update-branch "$mine"
[[ ! -s "$fixture/order" && ! -e "$fixture/task" ]]
input '.'
run --dry-run --update-branch "$mine"
[[ ! -s "$fixture/order" ]]
jq -se 'any(.[]; .kind=="Task" and .spec.workspace.mergeSHA==("b"*40))' "$fixture/out" >/dev/null
mutation='del(.spec.workspace.mergeSHA)' refuse 'dropped publication fields' --update-branch "$mine"
[[ "$(cat "$fixture/order")" == preflight ]]
input '.'
jq '.data.repository.pullRequest.baseRef.target.oid=("c"*40)' "$fixture/pr" >"$fixture/recheck"
run --update-branch "$mine"
grep -q 'changed before submission' "$fixture/log"
[[ "$(cat "$fixture/order")" == preflight && ! -e "$fixture/task" ]]
for missing in 'del(.baseRef)' '.baseRef.target.oid=null' '.baseRef.name="other"'; do
  input "$missing"
  refuse 'could not verify the pull request' --update-branch "$mine"
  [[ ! -s "$fixture/order" && ! -e "$fixture/task" ]] || exit 1
done
input '.'
echo '{}' >"$fixture/comparison"
refuse 'could not verify how far' --update-branch "$mine"
[[ ! -s "$fixture/order" ]]
input '.'
echo '{"base_commit":{"sha":"wrong"},"behind_by":2}' >"$fixture/comparison"
refuse 'could not verify how far' --update-branch "$mine"
input '.'
jq -n '{base_commit:{sha:("b"*40)},behind_by:0}' >"$fixture/comparison"
run --update-branch --mine me/repo
grep -q 'already up to date' "$fixture/log"
[[ ! -s "$fixture/order" && ! -e "$fixture/task" ]]
run --update-branch "$mine"
jq -e '.spec.workspace.mergeSHA==null and .metadata.annotations["orka-run-as-yourself/backup-branch"]==null' "$fixture/task" >/dev/null
mv "$fixture/task" "$fixture/current"
input '.mergeStateStatus="DIRTY"'
jq -n '{base_commit:{sha:("b"*40)},behind_by:0}' >"$fixture/comparison"
refuse 'GitHub disagrees' --update-branch "$mine"
input '.'
jq -n '{ref:"refs/heads/backup/topic-aaaaaaa",object:{type:"commit",sha:"wrong"}}' >"$fixture/ref"
refuse 'no verified backup' --update-branch "$mine"
[[ "$(paste -sd , "$fixture/order")" == preflight,backup,verify ]]
input '.'
jq -n '{ref:"refs/heads/other",object:{type:"commit",sha:("a"*40)}}' >"$fixture/ref"
refuse 'no verified backup' --update-branch "$mine"
input '.'
jq -n '{ref:"refs/heads/backup/topic-aaaaaaa",object:{type:"commit",sha:("a"*40)}}' >"$fixture/ref"
jq '.data.repository.pullRequest.reviewDecision="APPROVED"' "$fixture/pr" >"$fixture/recheck-after-backup"
run --update-branch "$mine"
[[ "$(paste -sd , "$fixture/order")" == preflight,backup,verify && ! -e "$fixture/task" ]]
grep -q 'current approval' "$fixture/log"
mv "$fixture/recheck-after-backup" "$fixture/late"
input '.baseRef.target.oid=("e"*40)'
jq '.data.repository.pullRequest.baseRef.target.oid=("f"*40)' "$fixture/pr" >"$fixture/recheck-after-backup"
run --update-branch "$mine"
grep -q 'changed before submission' "$fixture/log"
[[ "$(paste -sd , "$fixture/order")" == preflight,backup,verify && ! -e "$fixture/task" ]] || exit 1
mv "$fixture/recheck-after-backup" "$fixture/late-base"
input '.baseRef.target.oid=("e"*40)'
run --update-branch --mine me/repo
jq -e '.spec.workspace.mergeSHA==("e"*40) and .spec.workspace.prBaseBranch=="main" and
  (.spec.prompt | contains("eeeeeeeeeeee"))' "$fixture/task" >/dev/null
[[ "$(paste -sd , "$fixture/order")" == preflight,backup,verify,submit ]] || exit 1
mv "$fixture/task" "$fixture/live-base"
for state in CLEAN BEHIND DIRTY; do
  input ".mergeStateStatus=\"$state\""
  run --update-branch --mine me/repo --signoff --automation-trailer
  [[ "$(paste -sd , "$fixture/order")" == preflight,backup,verify,submit ]]
  jq -e '.ref=="refs/heads/backup/topic-aaaaaaa" and .sha==("a"*40)' "$fixture/backup" >/dev/null
  jq -e '.metadata.annotations["orka-run-as-yourself/backup-branch"]=="backup/topic-aaaaaaa" and
    .spec.sessionRef==null and (.spec.prompt | contains("deliberateEdits") and contains("Keep all clean merges") and
      (contains("cannot resolve") | not)) and
    (.spec.workspace | .gitRepo==.publicationGitRepo and .prBaseBranch=="main" and .pushBranch=="topic" and
      .mergeSHA==("b"*40) and .expectedRemoteSHA==("a"*40) and .ref==.expectedRemoteSHA and
      (.commitMessage | startswith("Merge the base") and contains("Orka-Shepherd: automated\nSigned-off-by: ")))' \
    "$fixture/task" >/dev/null
  mv "$fixture/task" "$fixture/merge"
  touch "$fixture/existing"
done
input '.'
jq '.status.phase="Succeeded" | {items:[.]}' "$fixture/current" >"$fixture/tasks"
run --update-branch "$mine"
jq -se '.[0].metadata.name!=.[1].metadata.name and .[1].spec.workspace.mergeSHA==("b"*40)' \
  "$fixture/current" "$fixture/task" >/dev/null
mv "$fixture/task" "$fixture/after-repair"
jq '.status.phase="Failed" | {items:[.]}' "$fixture/after-repair" >"$fixture/tasks"
input '.'
run --update-branch --mine me/repo
grep -q "already covers" "$fixture/log"
[[ ! -s "$fixture/order" && ! -e "$fixture/task" ]]
input '.baseRef.target.oid=("d"*40) | .commits.nodes[0].commit.message="Orka-Shepherd: automated"'
run --update-branch --mine me/repo
jq -se '.[0].metadata.name!=.[1].metadata.name and .[1].spec.workspace.mergeSHA==("d"*40)' \
  "$fixture/after-repair" "$fixture/task" >/dev/null
mv "$fixture/task" "$fixture/new-base"
input '.commits.nodes[0].commit.message="Orka-Shepherd: automated"'
echo '{"items":[]}' >"$fixture/tasks"
jq -n '{base_commit:{sha:("b"*40)},behind_by:0}' >"$fixture/comparison"
run --update-branch --force "$mine"
grep -q "already pushed this head" "$fixture/log"
[[ ! -s "$fixture/order" && ! -e "$fixture/task" ]]
digest="$(printf 'a%.0s' {1..64})"
image="registry.orka.ai:5000/owner/checks@sha256:$digest"
input '.'
for invalid in "repo:v1" "repo:v1@sha256:$digest" "repo@sha256:${digest:1}" "repo@sha256:${digest}a" \
  "repo@sha256:A${digest:1}" "repo@sha512:$digest" "repo @sha256:$digest" "../repo@sha256:$digest" \
  "registry..invalid/repo@sha256:$digest" \
  "https://registry.orka.ai/repo@sha256:$digest" "user@registry.orka.ai/repo@sha256:$digest" \
  "registry.orka.ai/$(printf 'part/%.0s' {1..101})repo@sha256:$digest"; do
  refuse 'needs an image pinned' --toolbox "$invalid" "$mine"
done
refuse 'needs a new repair Task' --toolbox "$image" --shadow "$mine"
refuse 'needs a new repair Task' --toolbox "$image" --review-brief "$mine"
refuse 'needs a new repair Task' --toolbox "$image" --wait --task run
refuse 'needs a new repair Task' --toolbox "$image" --schedule '*/30 * * * *' https://github.com/me/repo
[[ ! -s "$fixture/order" ]]
run --dry-run --toolbox "$image" --mine me/repo --schedule '*/30 * * * *'
jq -se --arg image "$image" 'any(.[]; .kind=="CronJob" and
  (.spec.jobTemplate.spec.template.spec.containers[0].args | index(["--toolbox", $image]) != null))' "$fixture/out" >/dev/null
run --toolbox "$image" --read-with-token always --signing-key-secret signing --token-secret personal "$mine"
[[ "$(paste -sd , "$fixture/order")" == preflight,submit ]]
jq -e --arg image "$image" '.spec.sessionRef==null and (.spec.workspace |
  .intent=="write" and .ref==.expectedRemoteSHA and .ref==("a"*40) and .branch==null and .subPath==null and
  (has("publicationCredentialRef") | not) and .publication=={validation:{image:$image,publicationCredentialRef:{name:"personal"}}}
  and .readCredentialRef.name=="personal" and .publicationReadCredentialRef.name=="personal" and
  .commitSigningCredentialRef.name=="signing")' "$fixture/task" >/dev/null
mv "$fixture/task" "$fixture/validated"
jq '.metadata.name="prior" | {items:[.]}' "$fixture/validated" >"$fixture/tasks"
run --toolbox "$image" --token-secret personal "$mine"
grep -q 'already covers' "$fixture/log"
refuse 'does not establish' --toolbox "repo@sha256:$digest" --token-secret personal "$mine"
jq '.metadata.name="prior" | {items:[.]}' "$fixture/current" >"$fixture/tasks"
refuse 'does not establish' --toolbox "$image" --wait "$mine"
run --toolbox "$image" --update-branch --mine me/repo
grep -q 'does not establish' "$fixture/log"
[[ ! -e "$fixture/task" ]]
echo '{"items":[]}' >"$fixture/tasks"
for mutation in 'del(.spec.workspace.publication.validation)' '.spec.workspace.publicationCredentialRef={name:"unrestricted"}' \
  '.spec.workspace.publication.validation.image="repo:latest"' 'del(.spec.workspace.publication.validation.publicationCredentialRef)'; do
  input '.mergeStateStatus="DIRTY"'
  mutation="$mutation" refuse 'dropped publication fields' --toolbox "$image" "$mine"
  [[ "$(cat "$fixture/order")" == preflight ]]
done
input '.mergeStateStatus="BEHIND"'
run --mine me/repo --update-branch --toolbox "$image"
[[ "$(paste -sd , "$fixture/order")" == preflight,backup,verify,submit ]]
jq -e --arg image "$image" '.spec.workspace | .mergeSHA==("b"*40) and .prBaseBranch=="main" and
  .publication.validation.image==$image and .publicationCredentialRef==null' "$fixture/task" >/dev/null
mv "$fixture/task" "$fixture/checked-merge"
input '.'
jq -s '{items:[.[0],.[1]]}' "$fixture/merge" "$fixture/checked-merge" >"$fixture/tasks"
run --update-branch --toolbox "$image" "$mine"
grep -q "already covers" "$fixture/log"
[[ ! -s "$fixture/order" && ! -e "$fixture/task" ]]
refuse 'does not establish' --update-branch --toolbox "repo@sha256:$digest" "$mine"
jq '.status.phase="Succeeded" | {items:[.]}' "$fixture/validated" >"$fixture/tasks"
run --update-branch --toolbox "$image" "$mine"
jq -e --arg image "$image" '.spec.workspace | .mergeSHA==("b"*40) and .publication.validation.image==$image' "$fixture/task" >/dev/null
mv "$fixture/task" "$fixture/after-check"
echo '{"items":[]}' >"$fixture/tasks"
input '.mergeStateStatus="DIRTY"'
run --toolbox "$image" "$mine"
[[ "$(paste -sd , "$fixture/order")" == preflight,backup,verify,submit ]]
jq -e '.spec.workspace.mergeSHA==null and .metadata.annotations["orka-run-as-yourself/backup-branch"]=="backup/topic-aaaaaaa"' \
  "$fixture/task" >/dev/null
[[ ! -e "$fixture/write" ]]
echo "Publisher merge, review brief and toolbox checks passed."
