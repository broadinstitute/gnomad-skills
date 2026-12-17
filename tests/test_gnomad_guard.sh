#!/bin/sh
# Pipe sample tool calls into hooks/gnomad-guard.sh and check each outcome
# (pass, ask or block), the way the hooks guide suggests testing a hook by
# hand. Nothing here runs the commands themselves. Pre-commit runs this when
# hooks/ or tests/ change. Usage: sh tests/test_gnomad_guard.sh [path/to/hook]
#
#   check EXPECT COMMAND [TEXT]   a Bash call; TEXT, if given, must appear in
#                                 the reason
#   check_in DIR EXPECT COMMAND [TEXT]
#                                 the same, with the session working in DIR
#   check_file EXPECT TOOL PATH   a Read, Edit or Write call on PATH

guard=${1:-"$(dirname "$0")/../hooks/gnomad-guard.sh"}
errf="${TMPDIR:-/tmp}/guard_err.$$"
fails=0
total=0

# The hook's settings would change the outcomes, so the cases run without
# them.
unset GNOMAD_SKIP_GUARD GNOMAD_GUARD_RP_BUCKETS GNOMAD_GUARD_MAX_WORKERS

# JSON in and out with the standard library, so the tests don't need jq.
to_json() {
    python3 -c 'import json, sys
d = {"tool_name": sys.argv[1], "tool_input": {sys.argv[2]: sys.argv[3]}}
if len(sys.argv) > 4:
    d["cwd"] = sys.argv[4]
print(json.dumps(d))' "$@"
}
decision() {
    python3 -c 'import json, sys; print(json.load(sys.stdin)["hookSpecificOutput"][sys.argv[1]])' "$1"
}

# Run the hook on JSON $2 and compare with $1; $3 labels the line, $4 is text
# the reason must contain.
run() {
    expect=$1
    json=$2
    label=$3
    want=$4
    total=$((total + 1))
    out=$(printf '%s' "$json" | PATH=${hook_path:-$PATH} sh "$guard" 2>"$errf")
    code=$?
    err=$(cat "$errf")
    rm -f "$errf"
    if [ "$code" -eq 2 ]; then
        got=block; msg=$err
    elif [ "$code" -eq 0 ] && [ -n "$out" ]; then
        got=$(printf '%s' "$out" | decision permissionDecision)
        msg=$(printf '%s' "$out" | decision permissionDecisionReason)
    elif [ "$code" -eq 0 ]; then
        got=pass; msg=""
    else
        got="error($code)"; msg=$err
    fi
    mark=ok
    [ "$got" = "$expect" ] || mark=FAIL
    if [ -n "$want" ]; then
        case "$msg" in *"$want"*) ;; *) mark=FAIL ;; esac
    fi
    [ "$mark" = ok ] || fails=$((fails + 1))
    printf '%-4s exit=%s %-5s | %s\n' "$mark" "$code" "$got" "$label"
    [ -n "$msg" ] && printf '                     -> %s\n' "$msg"
    [ "$mark" = ok ] || [ -z "$want" ] || printf '                     (wanted the reason to contain: %s)\n' "$want"
}
check() { run "$1" "$(to_json Bash command "$2")" "$2" "$3"; }
check_in() { run "$2" "$(to_json Bash command "$3" "$1")" "(in $1) $3" "$4"; }
check_file() { run "$1" "$(to_json "$2" file_path "$3")" "$2 $3"; }

echo "== pass: reads, test runs and ordinary commands"
check pass 'gsutil ls gs://gnomad/release/4.1/ht/exomes/'
check pass 'gsutil cp gs://gnomad/release/4.1/ht/exomes/x.ht/metadata.json.gz /tmp/'
check pass 'hailctl dataproc submit my-cluster script.py --overwrite --test'
check pass 'git commit -m "push the fix to main"'
check pass 'rm -rf gcs_inventory/tmp'
check pass 'python -m pytest tests/'
check_file pass Read README.md

echo "== git: every push asks; plain force-pushes and force-pushes to main block"
check ask 'git push origin my-branch' 'pushes my-branch to the remote'
check ask 'git push' 'pushes the current branch to the remote'
check ask 'git -C . push origin main' 'pushes to main'
check ask 'git push origin --delete old-branch' 'deletes a remote branch'
check ask 'git push --force-with-lease --force-if-includes origin my-branch' 'force-pushes my-branch'
check ask 'git -C . push --force-with-lease origin my-branch' 'add --force-if-includes'
check block 'git push --force origin main'
check block 'git push -f origin my-branch'
check block 'git push origin my-branch --force'
check block 'git push origin +my-branch'
check block 'git push --force-with-lease origin main'
check block 'git -C ~/gnomad_qc push --force-with-lease origin HEAD:main'
check ask 'gh pr merge 12 --squash' 'merges a pull request'

echo "== git: flags on a continuation line, other global options, option values and redirects"
check block "$(printf 'git push \\\n  --force origin main')"
check block "$(printf 'git push origin \\\n  main --force-with-lease')"
check block 'git --git-dir /x/.git push --force origin my-branch'
check block 'git --work-tree . push -f origin my-branch'
check ask 'git push --force-with-lease --force-if-includes -o ci.skip origin my-branch' 'force-pushes my-branch with'
check ask 'git push origin my-branch 2>&1' 'pushes my-branch to the remote'
check ask 'git push origin my-branch > push.log' 'pushes my-branch to the remote'

echo "== git: --force-with-lease with no branch named, so the current branch decides"
repos=$(mktemp -d "${TMPDIR:-/tmp}/guard_repos.XXXXXX")
git init -q "$repos/on_main" && git -C "$repos/on_main" symbolic-ref HEAD refs/heads/main
git init -q "$repos/on_feature" && git -C "$repos/on_feature" symbolic-ref HEAD refs/heads/my-feature
check block "git -C $repos/on_main push --force-with-lease"
check ask "git -C $repos/on_feature push --force-with-lease --force-if-includes" 'force-pushes my-feature'
check block "git -C $repos/on_main push --force-with-lease origin HEAD"
check block "git -C $repos/on_main push --force-with-lease origin @"
check ask "git -C $repos/on_feature push --force-with-lease --force-if-includes origin HEAD" 'force-pushes my-feature'
check block "cd $repos/on_main && git push --force-with-lease --force-if-includes"
check block "cd $repos/on_main && git push --force-with-lease origin 2>&1"
check ask "cd $repos && cd on_feature && git push --force-with-lease --force-if-includes" 'force-pushes my-feature'
check_in "$repos/on_main" block 'git push --force-with-lease'
check_in "$repos/on_feature" ask 'git push --force-with-lease --force-if-includes' 'force-pushes my-feature'
check_in "$repos" block 'git -C on_main push --force-with-lease'
check block 'cd "$OUT" && git push --force-with-lease' 'could not identify'
check block 'git -C "$REPO" push --force-with-lease origin HEAD' 'could not identify'
check_in "$repos/on_feature" block "pushd $repos/on_main && git push --force-with-lease --force-if-includes"
check_in "$repos/on_main" block 'popd && git push --force-with-lease --force-if-includes' 'could not identify'
check_in "$repos/on_main" block "(cd $repos/on_feature) && git push --force-with-lease --force-if-includes" 'could not identify'
check_in "$repos/on_feature" block "bash -c 'cd $repos/on_main && git push --force-with-lease --force-if-includes'"
check_in "$repos/on_feature" block "if true; then cd $repos/on_main; fi; git push --force-with-lease --force-if-includes"
check_in "$repos/on_main" block "false && cd $repos/on_feature; git push --force-with-lease --force-if-includes" 'could not identify'
check_in "$repos/on_main" ask "git fetch && cd $repos/on_feature && git push --force-with-lease --force-if-includes" 'force-pushes my-feature'
check_in "$repos/on_feature" block "GIT_DIR=$repos/on_main/.git git push --force-with-lease --force-if-includes" 'could not identify'
check_in "$repos/on_feature" block "git -C $repos/on_main -C . push --force-with-lease --force-if-includes"
check_in "$repos/on_main" block "cd $repos/on_feature & git push --force-with-lease --force-if-includes" 'could not identify'
check_in "$repos/on_main" block "cd $repos/on_feature || git push --force-with-lease --force-if-includes" 'could not identify'
rm -rf "$repos"

echo "== local work that rewind can't bring back"
check pass 'rm -rf build/ dist/ .pytest_cache'
check pass 'rm /tmp/x.log'
check pass 'rm -f "$TMPDIR/x.log" "${TMPDIR}/y.log" "$TMPDIR"/z.log'
check pass 'rm build/x.o 2>/dev/null'
check pass 'docker rm my-container'
check pass 'git -C my-repo rm --cached notes.txt'
check pass 'grep -rw rm docs/'
check pass 'command -v rm'
check pass 'git restore --staged README.md'
check pass 'git clean -n'
check pass 'git checkout -b new-branch'
check ask 'git checkout -f -b new-branch' 'throws away uncommitted changes to files'
check pass 'git branch -d merged-branch'
check pass 'git worktree remove ../wt'
check pass 'git stash push -m "drop old approach"'
check pass 'git commit -m "document git reset --hard"'
check ask 'rm notes.txt' 'deletes local files (notes.txt)'
check ask 'rm -rf src/old_module' 'deletes local files (src/old_module)'
check ask 'cd ~/gnomad_qc && rm -f *.ht'
check ask 'if [ -d src ]; then rm -rf src; fi' 'deletes local files (src)'
check ask 'for d in a b; do rm -rf "$d"; done' 'deletes local files ($d)'
check ask '/bin/rm -rf src' 'deletes local files (src)'
check ask '\rm -rf src' 'deletes local files (src)'
check ask 'command rm -rf src' 'deletes local files (src)'
check ask 'FOO=1 rm -rf src' 'deletes local files (src)'
check ask 'bash -lc "rm -rf src"' 'deletes local files (src)'
check ask 'sudo -u me rm -rf src' 'deletes local files (src)'
check ask 'xargs -n 1 rm -rf' 'deletes the files it is given'
check ask 'ls | xargs -I{} rm -rf {}' 'deletes the files it is given'
check ask 'rm -rf build/..' 'deletes local files (build/..)'
check ask 'rm -rf tmp/../src' 'deletes local files (tmp/../src)'
check ask "$(printf 'rm \\\n  -rf src')" 'deletes local files (src)'
check ask 'rm -- -old-name' 'deletes local files (-old-name)'
check ask "find . -name '*.log' -delete" 'deletes the local files find matches'
check ask 'find . -name "*.ht" -exec /bin/rm -rf {} +' 'deletes the local files find matches'
check ask "find . -name '*.tmp' -exec sh -c 'rm -rf src' \\;" 'deletes local files (src)'
check ask 'sudo -u git rm -rf src' 'deletes local files (src)'
check ask 'sudo -n rm -rf src' 'deletes local files (src)'
check ask 'sudo --user git rm -rf src' 'deletes local files (src)'
check ask 'git submodule foreach rm -rf src' 'deletes local files (src)'
check ask 'conda run rm -rf src' 'deletes local files (src)'
check ask 'git rm -f notes.txt' 'deletes local files (notes.txt)'
check ask 'TMPDIR=~ && rm -rf "$TMPDIR/src"' 'deletes local files ($TMPDIR/src)'
check ask 'export TMPDIR=$HOME; rm -rf "$TMPDIR/src"' 'deletes local files ($TMPDIR/src)'
check ask 'eval "TMP""DIR=$HOME"; rm -rf "$TMPDIR/src"' 'deletes local files ($TMPDIR/src)'
check ask 'rm -rf "${SRC:-/tmp}"' 'deletes local files'
check ask 'rm -rf "$SRC/build"' 'deletes local files ($SRC/build)'
check ask 'git rm notes.txt -f' 'deletes local files (notes.txt)'
check pass 'docker container rm my-container'
check pass 'grep -e rm notes.txt'
check ask 'rm -rf "$TMPDIR/"*' 'deletes local files ($TMPDIR/*)'
check ask 'rm -rf "$TMPDIR"' 'deletes local files ($TMPDIR)'
check ask 'rm -rf "${TMPDIR:-}/x"' 'deletes local files'
check ask 'rm -rf "$TMPDIRX/x"' 'deletes local files ($TMPDIRX/x)'
tmpdir_was=$TMPDIR
TMPDIR=""
export TMPDIR
check ask 'rm -f "$TMPDIR/x.log"' 'deletes local files ($TMPDIR/x.log)'
TMPDIR=$tmpdir_was
check ask "find . -name '*.log' -ok rm {} \\;" 'deletes the local files find matches'
check ask 'git reset --hard HEAD~1'
check ask 'git clean -fdx'
check ask 'git checkout -- gnomad/utils/constraint.py'
check ask 'git checkout "*.py"' 'throws away uncommitted changes to files'
work=$(mktemp -d "${TMPDIR:-/tmp}/guard_work.XXXXXX")
: > "$work/README.md"
check_in "$work" ask 'git checkout README.md' 'throws away uncommitted changes to files'
check_in "$work" pass 'git checkout my-branch'
rm -rf "$work"
check ask 'git restore .'
check ask 'git stash drop'
check ask 'git branch -D old-branch'
check ask 'git branch -d -f old-branch' 'force-deletes a local branch'
check ask 'git branch --force --delete old-branch' 'force-deletes a local branch'
check ask 'git worktree remove --force ../wt' 'deletes a worktree'
check ask 'rm -rf src && git reset --hard' 'deletes local files (src); throws away'
check ask 'git reset --hard' 'only if Claude edited it with its own tools'

echo "== GCS: deletes"
check ask 'gsutil rm -r gs://gnomad/release/x' 'deletes gnomAD release data'
check ask 'gsutil -m rm -r gs://my-bucket/my-dir/old/'
check ask 'gsutil -q rm gs://my-bucket/x'
check ask "bash -c 'gsutil rm gs://my-bucket/x'"
check ask 'gsutil rm -r "$OUT_DIR"' 'this command deletes GCS data.'
check ask 'gcloud storage rm --recursive gs://my-bucket/tmp/'
check ask 'gsutil -m rsync -d -r out/ gs://my-bucket/out/' 'syncs with delete'
check ask 'hadoop fs -rm -r gs://my-bucket/x'
check ask 'rm -rf ~/gcs/my-bucket/tmp' 'mounted bucket'
check ask "python -c \"from hailtop import fs; fs.rmtree('gs://my-bucket/tmp')\"" 'from Python'
check ask "python -c \"from hailtop import fs; fs.remove('gs://my-bucket/x.txt')\"" 'from Python'
check ask "python -c \"from google.cloud import storage; storage.Client().bucket('my-bucket').blob('x').delete()\"" 'from Python'
check pass "python -c \"xs = ['gs://my-bucket/a']; xs.remove(1)\""
check ask "python -c \"path = 'gs://my-bucket/x.txt'; hfs.remove(path)\"" 'from Python'
check ask "python -c \"p = 'gs://my-bucket/x.txt'; client.remove(p)\"" 'from Python'
check ask "python -c \"from hailtop.fs import remove; remove('gs://my-bucket/x.txt')\"" 'from Python'
check ask "python -c \"hadoop_rm('gs://my-bucket/x')\"" 'from Python'
cmd=$(cat <<'CMD'
cat > clean_up.py <<'EOF'
from hailtop import fs
fs.rmtree('gs://my-bucket/out')
EOF
hailctl dataproc submit my-cluster clean_up.py
CMD
)
check ask "$cmd" 'deletes GCS data from Python'

echo "== GCS: release paths and overwrites"
check ask 'gsutil cp local.json gs://gnomad/release/4.1/json/' 'writes to a gnomAD release path'
check ask "python -c \"ht.write('gs://gnomad/release/4.1/ht/x.ht', overwrite=True)\""
check ask "python -c \"ht.export('gs://gnomad/release/4.1/tsv/x.tsv.bgz')\"" 'writes to a gnomAD release path from Python'
check ask 'gsutil cp x gs://gnomad/release/4.1/json/ 2>&1' 'writes to a gnomAD release path'
check ask 'gsutil -m cp -r out/ gs://gnomad/release/4.1/json/ > cp.log' 'writes to a gnomAD release path'
check block 'gsutil iam ch allUsers:objectViewer gs://gnomad/release/4.1/' 'changes IAM permissions'
check pass 'gsutil iam get gs://gnomad/release/4.1/'
check pass "python -c \"import hail as hl; hl.read_table('gs://gnomad/release/4.1/ht/x.ht').write('gs://my-bucket/tmp/x.ht')\""
check pass "python -c \"open('out.txt', 'w').write(open('gs_paths.txt').read()); print('gs://gnomad/release/4.1/')\""
check ask 'hailctl dataproc submit my-cluster gnomad_qc/v4/create_release/create_release_sites_ht.py --overwrite' 'no --test'
check ask 'python3 scripts/make_table.py --overwrite' 'no --test'
check ask 'python3.11 -m gnomad_qc.v4.make_table --overwrite' 'no --test'
check ask 'uv run -m gnomad_qc.v4.make_table --overwrite' 'no --test'
check ask 'spark-submit make_table --overwrite' 'no --test'
check ask "python -c \"ht = hl.read_table('gs://gnomad/release/4.1/ht/x.ht'); ht.write(**kwargs)\"" 'writes to a gnomAD release path from Python'
cmd=$(cat <<'CMD'
cat > clean_up.py <<'EOF'
from hailtop import fs
fs.rmtree('gs://my-bucket/out')
EOF
uv run clean_up.py
CMD
)
check ask "$cmd" 'deletes GCS data from Python'
check ask "python -c \"out = 'gs://gnomad/release/4.1/ht/x.ht'; ht.write(out, True)\"" 'writes to a gnomAD release path from Python'
check pass 'kubectl label pods my-pod env=dev --overwrite'

echo "== GCS: requester-pays and billing projects"
check ask 'gsutil cp gs://gnomad-public-requester-pays/release/4.1/ht/exomes/x /tmp/' 'gcp-public-data--gnomad'
check ask 'gsutil -u my-project cp gs://gnomad-public-requester-pays/release/4.1/ht/exomes/x /tmp/' 'requester-pays bucket'
check block 'gsutil -u my-project ls gs://gnomad/release/4.1/'
check block 'gcloud storage cp --billing-project=my-project gs://gcp-public-data--gnomad/release/4.1/vcf/x.vcf.bgz .'
check block 'gsutil -u my-project ls gs://other-lab-bucket/' 'GNOMAD_GUARD_RP_BUCKETS'
check pass 'gcloud compute instances list --billing-project my-project'
check pass 'gcloud dataproc clusters list --billing-project=my-project'
check ask 'hailctl dataproc start my-cluster --requester-pays-allow-all --max-idle 30m' 'any requester-pays bucket'
check ask 'hailctl config set gcs_requester_pays/project my-project' 'gcs_requester_pays/buckets'
check ask "hailctl config set 'gcs_requester_pays/project' my-project" 'gcs_requester_pays/buckets'
check ask "hailctl dataproc start my-cluster '--requester-pays-allow-all' --max-idle 30m" 'any requester-pays bucket'
check pass 'git commit -m "Ask before --requester-pays-allow-all in the guard"'
check block "python -c \"import hail as hl; hl.init(gcs_requester_pays_configuration='my-project')\""
check block 'gcloud dataproc clusters create my-cluster --max-idle 30m --properties core:fs.gs.requester.pays.mode=ENABLED'
check pass "python -c \"import hail as hl; hl.init(gcs_requester_pays_configuration=('my-project', ['gnomad-public-requester-pays']))\""
check ask 'hailctl dataproc start my-cluster --requester-pays-allow-buckets gnomad-public-requester-pays,other-lab-bucket --max-idle 30m' 'other-lab-bucket'
check ask 'hailctl dataproc start my-cluster --requester-pays-allow-buckets gnomad-public-requester-pays --max-idle 30m' 'gnomad-guard: this command starts Dataproc cluster my-cluster, which bills while it runs.'

echo "== Dataproc: every start asks, saying what makes it expensive"
check ask 'hailctl dataproc start my-cluster --num-secondary-workers 20 --max-idle 540m' 'starts Dataproc cluster my-cluster, which bills while it runs'
check ask 'hailctl dataproc start my-cluster --num-secondary-workers 20 --max-age 12h' 'starts Dataproc cluster my-cluster, which bills while it runs'
check ask 'hailctl dataproc start big --num-secondary-workers 400' '400 workers; no --max-idle or --max-age'
check ask 'gcloud dataproc clusters create my-cluster --region us-central1' 'no --max-idle or --max-age'

echo "== Dataproc: resizes, stops and cancels"
check pass 'hailctl dataproc modify my-cluster --num-secondary-workers 50'
check ask 'hailctl dataproc modify my-cluster --num-secondary-workers 200' 'modifies Dataproc cluster my-cluster: 200 workers'
check ask 'gcloud dataproc clusters update my-cluster --num-secondary-workers=150 --region us-central1' '150 workers'
check ask 'gcloud dataproc clusters delete my-cluster --region us-central1' 'someone else'
check ask 'hailctl dataproc stop my-cluster'
check ask 'cd ~/gnomad_qc && hailctl dataproc stop my-cluster'
check ask 'gcloud dataproc jobs kill abc123 --region us-central1' 'cancels a Dataproc job'
check ask 'gcloud dataproc batches cancel my-batch --region us-central1' 'cancels or deletes a Dataproc batch'
check ask 'gcloud dataproc batches delete my-batch' 'cancels or deletes a Dataproc batch'
check pass 'git commit -m "Ask before hailctl dataproc stop"'
check pass 'hailctl dataproc start my-cluster --num-secondary-workers 400 --dry-run'
check ask "bash -c 'hailctl dataproc stop my-cluster' --dry-run" 'stops or deletes Dataproc cluster'
check ask 'gcloud dataproc clusters delete my-cluster --dry-run' 'stops or deletes Dataproc cluster'
check ask 'hailctl dataproc start my-cluster --num-workers 400 --metadata=a/--dry-run' 'workers'
check ask 'hailctl dataproc start my-cluster --num-workers 400 a/--dry-run' 'workers'
check ask 'hailctl dataproc start my-cluster --num-workers 400 -- --dry-run' 'workers'
check ask 'hailctl dataproc start my-cluster --num-workers 400 "--dry-run"' 'workers'
check ask "hailctl dataproc start my-cluster --num-workers 400 --labels 'a --dry-run'" 'workers'
check ask 'hailctl dataproc start my-cluster --num-workers 400 --labels --dry-run' 'workers'
check ask 'hailctl dataproc start my-cluster --num-workers 400 --dry-run | sh' 'workers'
check ask 'hailctl dataproc start my-cluster --num-workers 400 --dry-run > start.sh' 'workers'
check ask 'hailctl dataproc start my-cluster --num-workers $N --dry-run' 'worker count'
check pass 'hailctl dataproc start my-cluster --num-workers 400 --big-executors --dry-run --region us-central1'
check ask 'hailctl dataproc start my-cluster --num-workers 400 # --dry-run' 'workers'
check ask 'hailctl dataproc start my-cluster --num-workers 400 --dry-run; sh x' 'workers'
check ask 'hailctl dataproc modify my-cluster -w400' '400 workers'
check ask 'hailctl dataproc modify my-cluster -w 2 -p398' '400 workers'
check ask 'hailctl dataproc modify my-cluster --num-secondary-workers "$N"' 'a worker count gnomad-guard cannot read ($N)'
check ask 'hailctl dataproc start my-cluster --dry-run $(gcloud dataproc clusters delete other-cluster)' 'stops or deletes Dataproc cluster'
check ask "hailctl dataproc modify my-cluster --num-secondary-workers 4'00'" 'a worker count gnomad-guard cannot read'
check ask 'hailctl dataproc modify my-cluster --max-idle 2d1h' 'more than a day'
check ask 'hailctl dataproc modify my-cluster --max-idle P2D' 'a --max-idle gnomad-guard cannot read (P2D)'
check ask 'hailctl dataproc start my-cluster --max-idle 1h30m' 'my-cluster, which bills while it runs'

echo "== Dataproc: worker flags, auto-stop flags and cluster names"
check ask "$(printf 'hailctl dataproc modify my-cluster \\\n  --num-secondary-workers 400')" '400 workers'
check ask "$(printf 'hailctl dataproc start my-cluster \\\n  --max-idle 30m')" 'my-cluster, which bills while it runs'
check ask 'hailctl dataproc modify my-cluster -p 400' '400 workers'
check ask 'hailctl dataproc start my-cluster -w 2 --n-pre-workers 150 --max-idle 30m' '152 workers'
check ask 'hailctl dataproc modify my-cluster --no-max-idle' 'removes its auto-stop'
check ask 'gcloud dataproc clusters update my-cluster --no-max-age' 'removes its auto-stop'
check ask 'hailctl dataproc modify my-cluster --max-idle 1000h' 'more than a day'
check ask 'hailctl dataproc start my-cluster --max-idle=2d' 'more than a day'
check ask 'gcloud dataproc clusters create my-cluster --region us-central1 --delete-max-idle 30m' 'my-cluster, which bills while it runs'
check ask 'gcloud dataproc clusters create my-cluster --stop-max-idle=30m' 'my-cluster, which bills while it runs'
check ask 'hailctl dataproc start my-cluster --expiration-time 2026-12-16T00:00:00Z' 'my-cluster, which bills while it runs'
check ask 'gcloud dataproc clusters delete --region us-central1 my-cluster' 'cluster my-cluster;'
check ask 'gcloud dataproc clusters delete --quiet my-cluster' 'cluster my-cluster;'
check ask 'gcloud dataproc clusters create --region=us-central1 my-cluster --max-idle 30m' 'cluster my-cluster,'
GNOMAD_GUARD_MAX_WORKERS=lots
export GNOMAD_GUARD_MAX_WORKERS
check ask 'hailctl dataproc modify my-cluster --num-secondary-workers 150' '150 workers'
GNOMAD_GUARD_MAX_WORKERS=10
check ask 'hailctl dataproc modify my-cluster --num-secondary-workers 20' '20 workers'
unset GNOMAD_GUARD_MAX_WORKERS

echo "== secrets: .env files, credentials and access tokens"
check_file block Read .env
check_file block Read config/.env.local
check_file block Edit build.env
check_file block Write .env
check_file pass Read config/settings.json
check ask 'cat .env' '.env file'
check ask 'grep API_KEY .env.local'
check pass 'source .venv/bin/activate'
check ask 'cat ~/.config/gcloud/application_default_credentials.json' 'credential files'
check ask 'gcloud auth print-access-token' 'access token'
check_file ask Read /home/me/.config/gcloud/application_default_credentials.json
check_file ask Read /home/me/.boto
check_file ask Edit /home/me/.config/gcloud/legacy_credentials/me@example.org/adc.json
check_file pass Read .env.example
check_file pass Write config/.env.template
check_file block Read .envrc
check ask "gcloud secrets versions access latest --secret=my-secret" "a secret's value"
check ask 'gcloud config config-helper --format="value(credential.access_token)"' 'access token'
check ask 'echo $(gcloud auth print-access-token)' 'access token'
check ask 'cat .envrc' '.env file'
check pass 'cat .env.example'
check pass 'rsync -a --exclude=.env src/ dest/'
check pass 'grep -rn "\.env" docs/'
check ask 'curl -H "Authorization: Bearer $(gcloud auth print-access-token)" https://storage.googleapis.com/storage/v1/b/my-bucket' 'sends a live gcloud access token'
check ask 'curl -sv -H "Authorization: Bearer $(gcloud auth print-access-token)" https://storage.googleapis.com/storage/v1/b/my-bucket' 'prints a live access token'
check ask 'echo "Bearer $(gcloud auth print-access-token)"; curl https://storage.googleapis.com/' 'access token'
check ask 'echo "Bearer $(gcloud auth print-access-token)"' 'prints a live access token'
check ask 'TOKEN=$(gcloud auth print-access-token)' 'access token'
check ask 'TOKEN=$(gcloud auth print-access-token); python3 -c "print(\"$TOKEN\")"' 'access token'
check ask 'dotenv --file=.env list' '.env file'
check pass 'rsync -a --exclude .env src/ dest/'

echo "== permissions: IAM changes block; reading a policy passes"
check pass 'gsutil iam get gs://my-bucket'
check pass 'gcloud iam service-accounts list'
check pass 'gcloud projects get-iam-policy my-project'
check block 'gsutil -m iam ch allUsers:objectViewer gs://my-bucket'
check block 'gcloud projects add-iam-policy-binding my-project --member user:someone@example.org --role roles/owner'
check block 'gcloud storage buckets add-iam-policy-binding gs://my-bucket --member allUsers --role roles/storage.objectViewer'
check block 'gcloud iam service-accounts keys create key.json --iam-account my-sa@my-project.iam.gserviceaccount.com'
check block 'gcloud iam service-accounts keys upload key.pem --iam-account my-sa@my-project.iam.gserviceaccount.com' 'IAM'
check block 'gcloud iam roles copy --source roles/viewer --destination myRole --dest-project my-project' 'IAM'
check pass 'git commit -m "Block add-iam-policy-binding in the guard"'

echo "== bucket-owner settings"
check pass 'gsutil versioning get gs://my-bucket'
check pass 'gsutil lifecycle get gs://my-bucket'
check pass 'gsutil retention get gs://my-bucket'
check block 'gsutil retention lock gs://my-bucket'
check block 'gcloud storage buckets update gs://my-bucket --lock-retention-period'
check ask 'gsutil lifecycle set lifecycle.json gs://my-bucket' 'lifecycle rules'
check ask 'gcloud storage buckets update gs://my-bucket --lifecycle-file=rules.json'
check ask 'gsutil versioning set off gs://my-bucket'
check ask 'gcloud storage buckets update gs://my-bucket --clear-soft-delete'
check ask 'gsutil requesterpays set off gs://gnomad-public-requester-pays'
check block 'gsutil -m acl ch -r -u AllUsers:R gs://my-bucket/out/' 'readable by anyone'
check block 'gsutil defacl set public-read gs://my-bucket' 'readable by anyone'
check block 'gsutil cp -a public-read x.vcf.gz gs://my-bucket/' 'readable by anyone'
check block 'gcloud storage cp x.vcf.gz gs://my-bucket/ --predefined-acl=publicRead' 'readable by anyone'
check ask 'gsutil acl ch -u someone@example.org:R gs://my-bucket/x' 'changes who can access'
check ask 'gcloud storage buckets update gs://my-bucket --no-public-access-prevention' 'can be made public'
check ask 'gcloud storage buckets update gs://my-bucket --no-pap' 'can be made public'
check ask 'gsutil pap set unspecified gs://my-bucket' 'can be made public'
check ask 'gsutil ubla set off gs://my-bucket' 'can be made public'
check ask 'gsutil retention set 10y gs://my-bucket' 'retention policy'
check ask 'gcloud storage buckets update gs://my-bucket --retention-period=10y' 'retention policy'
check ask 'gcloud storage buckets update gs://my-bucket --clear-default-encryption-key'
check ask 'gcloud kms keys versions destroy 1 --key k --keyring r --location us'
check ask 'gsutil signurl -d 7d key.json gs://my-bucket/x.vcf.gz' 'valid for 7d'
check ask 'gcloud storage sign-url gs://my-bucket/x.vcf.gz --duration=7d --private-key-file=key.json'

echo "== project-wide gcloud changes block; deletes and account switches ask"
check block 'gcloud projects delete my-project' 'Ask the user to run it'
check block 'gcloud billing projects unlink my-project'
check block 'gcloud services disable storage.googleapis.com'
check block 'gcloud org-policies reset constraints/compute.vmExternalIpAccess --project=my-project'
check block 'gcloud secrets delete my-secret'
check block 'gcloud secrets versions destroy 3 --secret=my-secret'
check block 'gcloud logging sinks delete my-sink'
check block 'gcloud compute project-info add-metadata --metadata=enable-oslogin=FALSE'
check block 'gcloud compute instances set-service-account my-vm --service-account=my-sa@my-project.iam.gserviceaccount.com'
check block 'gcloud config set auth/impersonate_service_account my-sa@my-project.iam.gserviceaccount.com'
check block 'gcloud compute firewall-rules create allow-ssh --allow=tcp:22' 'firewall'
check block 'gcloud compute firewall-rules delete allow-ssh' 'firewall'
check ask 'gcloud compute instances delete my-vm' 'deletes'
check ask 'gcloud compute disks delete my-disk' 'deletes'
check ask 'gcloud transfer jobs create gs://my-bucket gs://other-bucket --delete-from=source-after-transfer' 'deletes'
check ask 'gcloud auth activate-service-account --key-file=key.json' 'service account'
check ask 'gcloud config set project my-project' 'project'
check ask 'gcloud billing budgets delete my-budget --billing-account=000000-000000-000000' 'budget'
check block 'gcloud --access-token-file t.txt projects delete my-project'
check block 'gcloud --log-http --some-flag x projects delete my-project'
check ask 'gcloud compute --zone us-central1-a instances delete my-vm' 'deletes'
check pass 'gcloud compute instances list'
check pass 'gcloud config get project'
check pass 'gcloud compute firewall-rules list'

echo "== text that is only data: messages, echo and grep arguments, heredocs written to files"
check pass 'git commit -m "Block git push --force in the hook"'
check pass 'git commit -am "never git push -f to main"'
check pass 'git tag -a v1 --message="git push --force origin main"'
check pass 'gh pr create --title "Ask before gh pr merge" --body "Blocks git push --force origin main"'
check pass "gh api repos/o/r/issues/1/comments -f body='git push --force origin main'"
check pass 'grep -rn "git push -f" docs/'
check pass 'grep -rn "git push -f" docs/ | head'
check pass 'grep -rnE "git push (-f|--force)" docs/'
check pass 'echo "then: git push --force origin main"'
cmd=$(cat <<'CMD'
git commit -m "$(cat <<'EOF'
Block git push --force to main

Also asks before gh pr merge, and "quotes" inside are fine.
EOF
)"
CMD
)
check pass "$cmd"
cmd=$(cat <<'CMD'
cat > notes.md <<'EOF'
Never git push --force origin main.
EOF
CMD
)
check pass "$cmd"
cmd=$(cat <<'CMD'
cat > notes.md <<EOF
Never git push --force origin main from $HOME.
EOF
CMD
)
check pass "$cmd"
cmd=$(cat <<'CMD'
gh pr create --title "Fix sh quoting" --body-file - <<'EOF'
Never git push --force origin main.
EOF
CMD
)
check pass "$cmd"
cmd=$(cat <<'CMD'
gh pr create --title "Block git push --force" --body "$(cat <<'EOF'
Never git push --force origin main.
EOF
)"
CMD
)
check pass "$cmd"
cmd=$(cat <<'CMD'
git commit -m "Subject

Never cat <<EOF into bash"
CMD
)
check pass "$cmd"
check block 'git commit -m "wip" && git push --force origin main'
check block "bash -c 'git push --force origin main'"
check block "echo 'git push --force origin main' | sh"
check block "echo 'git push --force origin main' | sudo bash"
check block 'echo "git push --force origin main" | xargs -I{} sh -c {}'
check block 'git commit -m "$(git push --force origin main)"'
check block 'echo "$(git push --force origin main)"'
check block '$(echo "git push --force origin main")'
check block "message='git push --force origin main'; \$message"
check block "printf -v c 'git push --force origin main'; \$c"
check block "printf -v c 'git push --force origin main'; { \$c; }"
check block "$(printf 'cat <<EOF.x\nEOF.x\ngit push --force origin main\nEOF')"
check block "$(printf 'echo $((cat<<EOF))\ngit push --force origin main\nEOF')"
check block "$(printf 'cat $[1<<EOF]\ngit push --force origin main\nEOF')"
check block "$(printf 'cat > .git/hooks/pre-push <<%sEOF%s\ngit push --force origin main\nEOF' "'" "'")"
check block "echo 'git push --force origin main' >> ~/.bashrc"
for runner in "b''ash" '/bin/ba?h' 'b\ash' scripts/run.sh /tmp/run.sh; do
    check block "$(printf 'cat > run.sh <<%sEOF%s\ngit push --force origin main\nEOF\n%s run.sh' "'" "'" "$runner")"
done
check block 'git commit -m "git push --force origin main" && git log -1 --format=%B | sh'
check block "$(printf 'cat "<<EOF"\ngit push --force origin main\nEOF')"
check block "$(printf 'cat notes.md # <<EOF\ngit push --force origin main\nEOF')"
check block "$(printf 'git -c alias.p=%s!sh%s p <<%sEOF%s\ngit push --force origin main\nEOF' "'" "'" "'" "'")"
cmd=$(cat <<'CMD'
cat > run.sh <<'EOF'
git push --force origin main
EOF
watch -n 60 "bash run.sh"
CMD
)
check block "$cmd"
for shell in bash /bin/bash 'source /dev/stdin' 'python3 -'; do
    check block "$(printf '%s <<%sEOF%s\ngit push --force origin main\nEOF' "$shell" "'" "'")"
done
cmd=$(cat <<'CMD'
cat <<'EOF' | sh
git push --force origin main
EOF
CMD
)
check block "$cmd"
cmd=$(cat <<'CMD'
cat > run.sh <<'EOF'
git push --force origin main
EOF
bash run.sh
CMD
)
check block "$cmd"
cmd=$(cat <<'CMD'
cat > notes.md <<EOF
$(git push --force origin main)
EOF
CMD
)
check block "$cmd"
cmd=$(cat <<'CMD'
$(cat <<'EOF'
git push --force origin main
EOF
)
CMD
)
check block "$cmd"
check block "$(printf 'cat <<EOF\ngit push --force origin main')"

echo "== settings"
GNOMAD_SKIP_GUARD=1
export GNOMAD_SKIP_GUARD
check pass 'git push --force origin main'
GNOMAD_SKIP_GUARD=0
check block 'git push --force origin main'
unset GNOMAD_SKIP_GUARD

echo "== without jq, python3 reads the call and the ask is still valid JSON"
hook_path=$(mktemp -d "${TMPDIR:-/tmp}/guard_nojq.XXXXXX")
for t in sh sed awk grep tr git python3; do ln -s "$(command -v "$t")" "$hook_path/$t"; done
check ask 'git push origin my-branch' 'pushes my-branch to the remote'
check ask "$(printf 'git push origin my\033branch')" 'to the remote'
rm -rf "$hook_path"
hook_path=""

echo "== bad input"
total=$((total + 1))
printf 'not json' | sh "$guard" 2>/dev/null; code=$?
if [ "$code" -ne 0 ] && [ "$code" -ne 2 ]; then echo "ok   exit=$code fail  | invalid JSON is a hook failure (blocks with onFailure: block)"; else echo "FAIL exit=$code | invalid JSON"; fails=$((fails + 1)); fi

echo
echo "$((total - fails)) of $total cases as expected"
[ "$fails" -eq 0 ]
