#!/bin/sh
# gnomad-guard: a Claude Code PreToolUse hook that stops the gnomAD repos'
# riskiest commands before they run.
#
# What it is: Claude Code runs this script before every tool call that a
# repo's settings point it at. It gets the call as JSON on stdin and answers
# in one of three ways:
#   block  exit 2, with the reason on stderr. The call doesn't run, and Claude
#          sees the reason.
#   ask    exit 0, printing a JSON "ask" decision. You get a permission prompt
#          that shows the reason, and the call runs only if you say yes.
#   pass   exit 0 with no output. The normal permission rules decide.
# It never runs, edits or deletes anything itself: it only reads the call.
#
# How it reads a command: it first leaves out text that is only data (see
# "Leave out what is only data"), then splits the command at ; && || | & and
# drops quotes, so each part is checked on its own and wrappers like
# `bash -c 'git push --force'` or `git -C dir push` are still seen. It matches
# the command text, so it's a seatbelt, not a sandbox: a script that deletes
# data by itself isn't seen.
#
# The rules are in sections below, one per area. Each says what it catches and
# why, and every rule has cases in tests/test_gnomad_guard.sh, which pre-commit
# runs. The areas are listed in README.md, "Hooks".
#
# Try it:
#   echo '{"tool_name":"Bash","tool_input":{"command":"git push origin main --force"}}' | sh hooks/gnomad-guard.sh; echo $?
#
# Settings (environment variables):
#   GNOMAD_SKIP_GUARD=1        turn the hook off.
#   GNOMAD_GUARD_RP_BUCKETS    more requester-pays buckets, as a regex: a|b.
#   GNOMAD_GUARD_MAX_WORKERS   cluster size that asks first (default 100).

[ "$GNOMAD_SKIP_GUARD" = 1 ] && exit 0
# A cluster size that isn't a number falls back to 100.
max_workers=${GNOMAD_GUARD_MAX_WORKERS:-100}
case $max_workers in '' | *[!0-9]*) max_workers=100 ;; esac

# ---------------------------------------------------------------------------
# Read the tool call
# ---------------------------------------------------------------------------
# The fields we need: the tool's name, a Bash command, a file tool's path, and
# the session's working directory. jq reads them if it's installed, and
# python3 otherwise. If neither can read the JSON, exit 1: a hook error, which
# "onFailure": "block" turns into a blocked call rather than an unchecked one.
input=$(sed '')
if command -v jq >/dev/null 2>&1; then
    field() { printf '%s' "$input" | jq -r "$1 // empty"; }
elif command -v python3 >/dev/null 2>&1; then
    field() {
        printf '%s' "$input" | python3 -c 'import json, sys
d = json.load(sys.stdin)
for k in sys.argv[1].lstrip(".").split("."):
    d = d.get(k) if isinstance(d, dict) else None
print("" if d is None else d)' "$1"
    }
else
    echo "gnomad-guard needs jq or python3 to read the tool call" >&2
    exit 1
fi
tool=$(field .tool_name) || exit 1
path=$(field .tool_input.file_path) || exit 1
cmd=$(field .tool_input.command) || exit 1
cwd=$(field .cwd) || exit 1


# ---------------------------------------------------------------------------
# How to answer
# ---------------------------------------------------------------------------
#   block REASON  exit 2, with the reason on stderr for Claude.
#   ask REASON    print a JSON "ask" decision, whose reason the user sees in
#                 the permission prompt, and exit.
block() {
    echo "Blocked by gnomad-guard: $1." >&2
    exit 2
}
ask() {
    if command -v jq >/dev/null 2>&1; then
        jq -cn --arg r "gnomad-guard: $1." \
            '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: $r}}'
    else
        # A control character from the command (a carriage return, an
        # escape) would make the JSON invalid, and an answer Claude Code can't
        # read lets the call through, so they're dropped.
        esc=$(printf '%s' "gnomad-guard: $1." | tr -d '\000-\037' | sed 's/\\/\\\\/g; s/"/\\"/g')
        printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"%s"}}\n' "$esc"
    fi
    exit 0
}

# ---------------------------------------------------------------------------
# Secrets: Read, Edit and Write on .env and credential files
# ---------------------------------------------------------------------------
# A .env file can hold API keys and passwords, and anything Claude reads goes
# into the transcript. So reading, editing or overwriting .env, .env.local,
# .envrc or build.env is blocked; ask the user for the value you need instead.
# Templates meant to be committed (.env.example, .env.sample, .env.template)
# pass. gcloud's and gsutil's credential files (application default
# credentials, legacy_credentials, credentials.db, access_tokens.db, .boto)
# ask, as reading them with cat does.
case ${path##*/} in
    .env.example | .env.sample | .env.template) ;;
    .env | .env.* | *.env | .envrc)
        block "$tool on $path, a .env file, which can hold secrets. Ask the user for what you need from it"
        ;;
esac
case /$path in
    */application_default_credentials.json | */credentials.db | */access_tokens.db | */.boto | */legacy_credentials/*)
        ask "$tool on $path opens a cloud credential file, and what Claude reads goes into the transcript"
        ;;
esac
# Everything below is about Bash commands; any other call passes.
[ -n "$cmd" ] || exit 0

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
# Reasons pile up in $blocks and $asks, each added once, and are reported at
# the end. Any block wins over any ask.
blocks=""
asks=""
add_block() {
    case "$blocks" in *"$1"*) ;; *) blocks="${blocks:+$blocks; }$1" ;; esac
}
add_ask() {
    case "$asks" in *"$1"*) ;; *) asks="${asks:+$asks; }$1" ;; esac
}

# Tests on the part of the command being checked, $s (padded with a space at
# each end, so every word has a space on both sides):
#   has PATTERN   the part matches an extended regex
#   tok WORDS     one of WORDS (a|b|c) appears as a whole word: bare, after a
#                 path (/usr/bin/gsutil) or a backslash (\rm), but not at the
#                 end of a URL (gs://bucket/rm)
#   gitcmd SUBS   it's `git SUB` with only options in between (git -C dir,
#                 git -c k=v, git --git-dir dir)
# Every grep starts a process, which adds up over a long command, so tok and
# gitcmd first check with the shell's own matching that one of the words is
# there at all. Most parts of most commands name none of them. tok also keeps
# its answers for the part, since many rules ask about the same words
# (gsutil, gcloud).
has() { printf '%s' "$s" | grep -Eq -- "$1"; }
mentions() {
    _found=""
    _ifs=$IFS
    IFS='|'
    for _w in $1; do
        case $s in *"$_w"*) _found=1; break ;; esac
    done
    IFS=$_ifs
    [ -n "$_found" ]
}
word_start='[[:space:]](\\|[^[:space:]:]*/)?'
tok() {
    mentions "$1" || return 1
    case $tok_yes in *"<$1>"*) return 0 ;; esac
    case $tok_no in *"<$1>"*) return 1 ;; esac
    if has "$word_start($1)[[:space:]]"; then
        tok_yes="$tok_yes<$1>"
        return 0
    fi
    tok_no="$tok_no<$1>"
    return 1
}
gitcmd() {
    mentions git && mentions "$1" \
        && has "${word_start}git([[:space:]]+((-[cC]|--git-dir|--work-tree|--namespace|--config-env)[[:space:]]+[^[:space:]]+|--?[[:alnum:]][[:alnum:]-]*(=[^[:space:]]*)?))*[[:space:]]+($1)[[:space:]]"
}

# Set by a local delete, so the reason adds once what rewind can bring back.
lost_note=""

# The first gs:// path in a string, to name it in the reason: " (gs://...)",
# or nothing when there's none (a variable, or a path from a pipe).
gs_path() {
    case $1 in *gs://*) ;; *) return 0 ;; esac
    printf '%s' "$1" | awk '{
        if (match($0, /gs:\/\/[^ \t"\047(),]+/)) { printf " (%s)", substr($0, RSTART, RLENGTH); exit }
    }'
}

# Where gnomAD releases live, in all three buckets.
release='gs://(gnomad|gnomad-public-requester-pays|gcp-public-data--gnomad)/release'

# Requester-pays buckets bill the reader, so reading one needs a billing
# project. Passing a billing project for any other bucket bills us for requests
# we would not otherwise pay for.
rp_names="gnomad-public-requester-pays${GNOMAD_GUARD_RP_BUCKETS:+|$GNOMAD_GUARD_RP_BUCKETS}"
rp_bucket="gs://($rp_names)"
bill_other="passes a billing project for a bucket gnomad-guard doesn't know is requester-pays, which bills our project for requests we would not otherwise pay for. If the bucket is requester-pays, add it to GNOMAD_GUARD_RP_BUCKETS; otherwise drop -u / --billing-project"
bill_all="bills a project for every bucket, not just requester-pays ones, so ordinary reads and writes start costing us. Name the requester-pays buckets instead"
read_rp="reads the requester-pays bucket, which bills your project; read gs://gcp-public-data--gnomad instead"

# gsutil's own -u (its billing project) comes before the subcommand. A later
# -u, as in `gsutil acl ch -u user:R`, belongs to the subcommand.
gsutil_billing() {
    printf '%s' "$s" | awk '{
        for (i = 1; i <= NF; i++) if ($i ~ /(^|\/)gsutil$/) break
        for (i++; i <= NF; i++) {
            if ($i == "-u") { found = 1; exit }
            if ($i == "-o" || $i == "-h") { i++; continue }
            if ($i !~ /^-/) exit
        }
    } END { exit !found }'
}

# `gcloud storage buckets update`, which changes a bucket's settings.
bucket_update() { tok 'gcloud' && tok 'storage' && tok 'buckets' && tok 'update'; }

# The words of the gcloud command in $s that aren't options or the values
# of common ones, padded with spaces: `gcloud --project p compute instances
# delete vm --zone z` gives " compute instances delete vm ". alpha and beta
# are left out.
gcloud_words() {
    printf '%s' "$s" | awk '{
        for (i = 1; i <= NF; i++) if ($i ~ /(^|\/)gcloud$/) break
        if (i > NF) exit
        for (i++; i <= NF; i++) {
            if ($i ~ /^--(project|account|configuration|verbosity|format|impersonate-service-account|billing-project|flags-file|flatten|trace-token|access-token-file|zone|region|location|filter|limit|sort-by|page-size|member|role|metadata|service-account|scopes|key-file)$/) { i++; continue }
            if ($i ~ /^-/ || $i ~ /^(alpha|beta)$/) continue
            printf " %s", $i
        }
        print " "
    }'
}

# The cluster a Dataproc command in $s names: the first word after start,
# create, modify, update, stop or delete that isn't an option or an option's
# value (--region us-central1).
cluster_name() {
    printf '%s' "$s" | awk '{
        for (i = 1; i <= NF; i++) if ($i ~ /^(start|create|modify|update|stop|delete)$/) break
        for (i++; i <= NF; i++) {
            if ($i ~ /^-/) {
                if ($i !~ /=/ && $i !~ /^(-q|--quiet|--async|--dry-run|--single-node|--enable-component-gateway|--debug-mode|--requester-pays-allow-all|--big-executors|--update-hail-version|--no-[a-z-]+)$/) i++
                continue
            }
            print $i
            exit
        }
    }'
}

# The absolute form of directory $1, relative to directory $2. Prints nothing
# and fails when it can't be followed: a variable, cd -, or a relative path
# from an unknown place.
abs_dir() {
    _d=$1
    case $_d in
        "~") _d=$HOME ;;
        "~/"*) _d="$HOME/${_d#\~/}" ;;
        '$HOME') _d=$HOME ;;
        '$HOME/'*) _d="$HOME/${_d#\$HOME/}" ;;
    esac
    case $_d in
        '' | -* | *'$'* | *'`'*) return 1 ;;
        /*) printf '%s' "$_d" ;;
        *) [ -n "$2" ] || return 1; printf '%s/%s' "$2" "$_d" ;;
    esac
}

tab=$(printf '\t')
nl='
'

# ---------------------------------------------------------------------------
# Leave out what is only data
# ---------------------------------------------------------------------------
# A commit message that says "git push --force" isn't a force-push, so before
# the checks:
#   - A line that ends in a backslash is joined to the next one, so a flag on
#     a continuation line is checked with its command.
#   - A heredoc's lines are left out when they're only text: its << is outside
#     quotes, comments and arithmetic, and its end marker is a plain word; it
#     feeds cat, tee, git, gh, jq, wc, sort, head or tail, not as a $( ) that
#     is run as a command; its end marker is quoted or its lines have no $(
#     or backticks; and the command runs no code (see runs below). If its end
#     marker never comes, it isn't left out.
#   - Unless the command runs code, or has a $( or backticks outside a
#     message, quoted text is blanked when it's a message: after --message,
#     --title, --body, --notes or --subject, after git's or gh's -m, -t or -b,
#     or as an argument body=, title= or message= (not a shell variable). So
#     is quoted text given to echo, printf or grep. Blanking stops at a $( or
#     backtick inside double quotes, which runs.
clean=$(printf '%s\n' "$cmd" | awk '
# s without the quoted text of its messages: after -m, -t, -b, --message,
# --title, --body, --notes or --subject, or an argument body=, title= or
# message=, up to a $( or backtick other than $(cat <<. Sets subst when what
# is left has $(, a backtick, <( or >( outside single quotes; bare to s
# without any quoted text; and words to what is left without its quotes and
# backslashes, with ; & | ( ) { } < > and backticks inside quotes made _.
function skel(s,   i, c, d, st, msg, out) {
    st = 0; out = ""; subst = 0; bare = ""; words = ""
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1); d = substr(s, i + 1, 1)
        if (!st && c != sq && c != dq) bare = bare c
        if (st == 1 && c != sq) { if (!msg) { out = out c; words = words lit(c) }; continue }
        if (c == "\\") { if (!msg) { out = out c d; words = words lit(d) }; i++; continue }
        if (st == 2 && c != dq) {
            if ((c == "`" || (c == "$" && d == "(")) && !(msg && substr(s, i) ~ /^\$\([ \t]*cat[ \t]+<</)) {
                msg = 0; subst = 1
            }
            if (!msg) { out = out c; words = words lit(c) }
            continue
        }
        if (st) { st = 0; out = out (msg ? " " : c); if (msg) words = words " "; continue }
        if (c == sq || c == dq) {
            st = (c == sq) ? 1 : 2
            msg = (out ~ /(^|[ \t])(-m|-am|-t|-b|--message|--title|--body|--notes|--subject)[ \t]+$/ \
                || out ~ /--(message|title|body|notes|subject)=$/ \
                || out ~ /[ \t]-[A-Za-z-]+[ \t]+(body|title|message)=$/)
            if (!msg) out = out c
            continue
        }
        if (c == "`" || (d == "(" && (c == "$" || c == "<" || c == ">"))) subst = 1
        out = out c; words = words c
    }
    return out
}
function lit(c) { return index(";&|(){}<>`", c) ? "_" : c }
# Whether s runs code: names a shell, an interpreter, source, eval or xargs
# (even as b''ash or b\ash); runs a path (./script, /tmp/x.sh), . file, a
# $variable, a globbed name (/bin/ba?h) or watch, timeout, su, script, flock,
# parallel, make, crontab, spark-submit, hailctl or gcloud submit, or uv,
# poetry, pipenv, pdm, hatch or conda run as a command; gives git a -c
# setting that runs something (an alias, a pager, an editor...);
# names a file that git or a shell runs later (.git/hooks, .git/config,
# .gitconfig, .bashrc...); or pipes into anything but a text tool.
function runs(s,   t, pc, np, j, w, nw, k, x, rest, p) {
    s = skel(s)
    t = s; gsub(/["\047\\]/, "", t)
    if (t ~ /(^|[^A-Za-z0-9_.-])(bash|sh|zsh|dash|ksh|fish|ssh|source|eval|exec|xargs|python[0-9.]*|ipython|Rscript|perl|ruby|node)([^A-Za-z0-9_.-]|$)/) return 1
    if (tolower(t) ~ /(-c|--config-env)[= \t]+[^ \t]*(alias\.|pager|sshcommand|editor|fsmonitor|hookspath|textconv|external|askpass|proxycommand|program)/) return 1
    if (tolower(t) ~ /\.git\/(hooks|config)|hookspath|gitconfig|\.(bash|zsh|ksh)rc|\.(bash_)?profile|\.z(profile|env|login)/) return 1
    np = split(words, pc, /[;&|(){}`]/)
    for (j = 1; j <= np; j++) {
        nw = split(pc[j], w, /[ \t]+/)
        for (k = 1; k <= nw; k++) {
            x = w[k]
            if (x == "" || x ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || x ~ /^(then|do|else|elif|if|while|until|sudo|env|command|builtin|nohup|time|nice|!)$/) continue
            if (x ~ /^\$|^\.$|[\/*?]/ || (x ~ /\[/ && x !~ /^\[\[?$/)) return 1
            sub(/^.*\//, "", x)
            if (x ~ /^(watch|timeout|su|script|flock|parallel|make|crontab)$/) return 1
            if (x ~ /^(hailctl|gcloud)$/ && pc[j] ~ /[ \t]submit([ \t]|$)/) return 1
            if (x ~ /^(uv|poetry|pipenv|pdm|hatch|conda|mamba|micromamba)$/ && pc[j] ~ /[ \t]run([ \t]|$)/) return 1
            if (x ~ /^(spark-submit|pyspark)$/) return 1
            break
        }
    }
    rest = bare
    while ((p = index(rest, "|")) > 0) {
        rest = substr(rest, p + 1)
        if (substr(rest, 1, 1) == "|") { rest = substr(rest, 2); continue }
        x = rest
        sub(/^&?[ \t]*/, "", x); sub(/[ \t;&|()].*$/, "", x); sub(/^.*\//, "", x)
        if (x !~ /^(head|tail|wc|sort|uniq|less|more|cut|grep|egrep|fgrep|rg|jq|column|cat|tee|nl|fold|fmt|tr|git|gh)$/) return 1
    }
    return 0
}
# l with its quoted text and comments turned into "_", keeping its length, so
# a << in them is not taken for a heredoc. Quotes and $( ) carry over from one
# command line to the next in ms, mdep and mstk.
function mask(l,   i, c, d, r, len) {
    r = ""; len = length(l)
    for (i = 1; i <= len; i++) {
        c = substr(l, i, 1); d = substr(l, i + 1, 1)
        if (ms == 1) { if (c == sq) ms = 0; r = r "_"; continue }
        if (c == "\\") { r = r (i < len ? "__" : "_"); i++; continue }
        if (ms == 2) {
            if (c == dq) ms = 0
            else if (c == "$" && d == "(") { mstk[++mdep] = 2; ms = 0; r = r "$("; i++; continue }
            r = r "_"; continue
        }
        if (c == sq) { ms = 1; r = r "_"; continue }
        if (c == dq) { ms = 2; r = r "_"; continue }
        if (c == "(") mstk[++mdep] = 0
        else if (c == ")" && mdep > 0) ms = mstk[mdep--]
        else if (c == "#" && (i == 1 || substr(l, i - 1, 1) ~ /[ \t;&|(]/)) {
            for (; i <= len; i++) r = r "_"
            break
        }
        r = r c
    }
    return r
}
# The command a heredoc feeds, from the text t before its <<: "!" when it is
# in a $( ) that is run as a command, and otherwise the first word after the
# last ( | ; & or backtick that is not an assignment or a wrapper.
function feeds(t,   pre, w, nw, k, x) {
    if (match(t, /\$\([^()]*$/)) {
        pre = substr(t, 1, RSTART - 1)
        sub(/.*[(|;&`{]/, "", pre); gsub(/[ \t"]/, "", pre)
        if (pre == "") return "!"
    }
    sub(/.*[(|;&`{]/, "", t)
    nw = split(t, w, /[ \t]+/)
    for (k = 1; k <= nw; k++) {
        x = w[k]; gsub(sq, "", x); gsub(dq, "", x)
        if (x == "" || x ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || x ~ /^(sudo|env|nohup|time|command|builtin|nice|then|do|else|!)$/) continue
        sub(/^.*\//, "", x)
        return x
    }
    return ""
}
function end_word() {
    if (w == "") return
    if (at_cmd && w !~ /^[A-Za-z_][A-Za-z0-9_]*=/ \
        && w !~ /^(sudo|env|nohup|time|command|builtin|exec|nice|if|then|do|else|elif|while|until|!)$/) {
        cmd_word = w
        sub(/^.*\//, "", cmd_word)
        at_cmd = 0
    }
    prev = w
    w = ""
}
function is_data() {
    if (risky) return 0
    if (w == "" && prev ~ /^--(message|title|body|notes|subject)$/) return 1
    if (w == "" && prev ~ /^-(m|am|t|b)$/ && cmd_word ~ /^(git|gh)$/) return 1
    if (w ~ /^--(message|title|body|notes|subject)=$/) return 1
    if (w ~ /^(body|title|message)=$/ && !at_cmd) return 1
    if (cmd_word ~ /^(echo|printf|grep|egrep|fgrep|rg)$/) return 1
    return 0
}
{ sub(/\r$/, ""); line[++n] = $0 }
END {
    sq = sprintf("%c", 39)
    dq = "\""

    # By line: join continuations, and mark each line as a command line
    # (own 0) or a line of heredoc own[k], ending with its end marker.
    m = 0; cur = ""; cont = 0; in_body = 0; nd = 0; hd = 0; last = 0; cmds = ""
    ms = 0; mdep = 0
    for (i = 1; i <= n; i++) {
        l = line[i]
        if (in_body) {
            t = l
            if (h_strip[hd]) sub(/^\t+/, "", t)
            out[++m] = l; own[m] = hd
            if (t != h_delim[hd]) { if (l ~ /\$\(|`/) h_subst[hd] = 1; continue }
            h_done[hd] = 1
            if (hd < last) hd++; else in_body = 0
            continue
        }
        cur = cont ? cur " " l : l
        if (match(l, /\\+$/) && RLENGTH % 2 == 1) { sub(/\\$/, "", cur); cont = 1; continue }
        cont = 0
        out[++m] = cur; own[m] = 0
        # The heredocs this line starts: <<WORD, <<-WORD, <<"WORD", <<\WORD,
        # or WORD in single quotes, with the << outside quotes and comments.
        first = nd + 1; mk = mask(cur); pos = 1
        while ((p = index(substr(mk, pos), "<<")) > 0) {
            p += pos - 1; pos = p + 2
            seen = cmds substr(cur, 1, p - 1)
            rest = substr(cur, p + 2)
            if (substr(rest, 1, 1) == "<") { pos++; continue }
            # In (( )), $(( )) or $[ ], << is a shift.
            if (substr(mk, 1, p - 1) ~ /\(\(|\$\[/) continue
            strip = 0
            if (substr(rest, 1, 1) == "-") { strip = 1; rest = substr(rest, 2) }
            sub(/^[ \t]*/, "", rest)
            # The end marker is the whole word, and only WORD, \WORD, or WORD
            # in quotes is taken: with any other word (EOF.x, E"O"F) the lines
            # are checked as commands.
            if (!match(rest, /^[^ \t;&|<>()]+/)) continue
            wd = substr(rest, 1, RLENGTH)
            quoted = (wd !~ /^[A-Za-z_][A-Za-z0-9_]*$/)
            if (quoted && wd !~ /^(\\[A-Za-z_][A-Za-z0-9_]*|"[A-Za-z_][A-Za-z0-9_]*"|\047[A-Za-z_][A-Za-z0-9_]*\047)$/) continue
            gsub(/["\047\\]/, "", wd)
            nd++
            h_delim[nd] = wd; h_strip[nd] = strip
            h_quoted[nd] = quoted; h_feed[nd] = feeds(seen)
        }
        cmds = cmds cur ";"
        if (nd >= first) { in_body = 1; hd = first; last = nd }
    }

    # Which heredocs are only text, and leave those out.
    code = runs(cmds)
    k2 = 0
    for (k = 1; k <= m; k++) {
        d = own[k]
        if (d && h_done[d] && !code && h_feed[d] ~ /^(cat|tee|git|gh|jq|wc|sort|head|tail)$/ \
            && (h_quoted[d] || !h_subst[d])) continue
        kept[++k2] = out[k]
        all = all kept[k2] ";"
    }
    m = k2
    risky = runs(all) || subst

    # By character: blank the quoted text that is only data.
    state = 0; blank = 0; w = ""; prev = ""; at_cmd = 1; cmd_word = ""
    for (i = 1; i <= m; i++) {
        l = kept[i]; r = ""; len = length(l)
        for (j = 1; j <= len; j++) {
            c = substr(l, j, 1)
            if (state == 1) {
                if (c == sq) { state = 0; r = r c } else r = r (blank ? " " : c)
                continue
            }
            if (state == 2) {
                if (c == "\\" && j < len) { r = r (blank ? "  " : c substr(l, j + 1, 1)); j++; continue }
                if (c == "`" || (c == "$" && substr(l, j + 1, 1) == "(")) blank = 0
                if (c == dq) { state = 0; r = r c } else r = r (blank ? " " : c)
                continue
            }
            if (c == "\\" && j < len) { w = w c substr(l, j + 1, 1); r = r c substr(l, j + 1, 1); j++; continue }
            if (c == sq || c == dq) { blank = is_data(); state = (c == sq) ? 1 : 2; r = r c; continue }
            if (c == " " || c == "\t") { end_word(); r = r c; continue }
            if (index(";&|()`", c)) { end_word(); at_cmd = 1; cmd_word = ""; r = r c; continue }
            w = w c; r = r c
        }
        if (state == 0) { end_word(); at_cmd = 1; cmd_word = ""; print r }
        else if (blank) printf "%s ", r
        else print r
    }
}')
[ -n "$clean" ] || { echo "gnomad-guard could not read the command" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Checks on the whole command
# ---------------------------------------------------------------------------
# A few rules look at the whole command, before it's split, because they need
# the quotes and parentheses: Python one-liners and settings. Text that is
# only data is already left out, so a commit message about them passes.
raw=$(printf '%s' "$clean" | tr '\n\t' '  ')

# GCS from Python: deleting (hailtop.fs rmtree or remove, an fs.rm, a blob's
# delete, a remove of a gs:// path or a variable, or a hadoop_rm, which Hail
# doesn't have but a script may define), writing to a release path (a write,
# checkpoint or export whose path is a release path, or isn't a literal gs://
# path after a release path is named), and reading the requester-pays bucket.
case $raw in
    *gs://* | *lob*)
        if printf '%s' "$raw" | grep -Eq 'delete_blob|[Bb]lob[^;]*\.delete\(' \
            || { case $raw in *gs://*) true ;; *) false ;; esac \
                && printf '%s' "$raw" | grep -Eq "rmtree\(|\.rm\(|hadoop_rm\(|fs\.remove\(|remove\([[:space:]]*(['\"]gs://|[A-Za-z_])"; }; then
            add_ask "deletes GCS data from Python$(gs_path "$raw")"
        fi
        ;;
esac
case $raw in
    *gs://*)
        writes='(\.write|\.checkpoint|\.export[_a-z]*|export_[a-z]+|write_expression|write_matrix_tables)\('
        if printf '%s' "$raw" | grep -Eq "$writes[^)]*$release|$release.*$writes[[:space:]]*([^'\"[:space:]]|['\"]([^g]|g[^s]))"; then
            add_ask "writes to a gnomAD release path from Python$(gs_path "$raw")"
        fi
        if printf '%s' "$raw" | grep -Eq "$rp_bucket" \
            && printf '%s' "$raw" | grep -Eq 'read_table\(|read_matrix_table\(|read_vds\(|import_vcf\('; then
            add_ask "$read_rp"
        fi
        ;;
esac

# Settings that bill a project for every bucket: Hail's
# gcs_requester_pays_configuration given a project alone (a tuple with a bucket
# list is fine), and the GCS connector's ENABLED mode (AUTO and CUSTOM are
# fine). Ask before hailctl's --requester-pays-allow-all, which sets AUTO, so
# jobs can read any requester-pays bucket and bill it to your project, and
# before hailctl config set gcs_requester_pays/project, which bills every
# bucket unless gcs_requester_pays/buckets names the requester-pays ones.
case $raw in
    *requester*)
        if printf '%s' "$raw" | grep -Eq "gcs_requester_pays_configuration[[:space:]]*=[[:space:]]*['\"]|fs\.gs\.requester\.pays\.mode=ENABLED"; then
            add_block "$bill_all"
        fi
        if printf '%s' "$raw" | grep -Eq "[[:space:]]['\"]?--requester-pays-allow-all(['\"[:space:]=]|\$)"; then
            add_ask "lets the cluster read any requester-pays bucket, billed to your project; name the buckets with --requester-pays-allow-buckets instead"
        fi
        if printf '%s' "$raw" | grep -Eq "hailctl[[:space:]]+config[[:space:]]+set[[:space:]]+['\"]?gcs_requester_pays/project"; then
            add_ask "sets Hail's requester-pays project, which bills it for every bucket unless gcs_requester_pays/buckets names the requester-pays ones"
        fi
        ;;
esac

# Cloud credential files: printing one puts a live credential in the
# transcript.
case $raw in *credentials* | *access_tokens* | *.boto*)
    if printf '%s' "$raw" | grep -Eq 'application_default_credentials\.json|legacy_credentials|credentials\.db|access_tokens\.db|\.boto([[:space:]]|$)'; then
        add_ask "reads cloud credential files"
    fi
    ;;
esac

# gcloud auth print-access-token (or print-identity-token, or config-helper)
# prints a live token, and gcloud secrets versions access a secret's value.
# A token used in a request header (Bearer $(gcloud auth print-access-token))
# isn't printed unless the command is verbose, but it still asks, saying
# where it goes: telling a safe destination from an unsafe one would take a
# full curl and URL parser.
case $clean in *gcloud*)
    case $clean in *print-access-token* | *print-identity-token* | *config-helper* | *secrets*)
        shown=$(printf '%s\n' "$clean" | awk '{
            t = $0
            if (gsub(/Bearer[ \t]+\$\(gcloud[ \t]+auth[ \t]+(application-default[ \t]+)?print-access-token\)/, "", t)) {
                if (t ~ /(^|[^A-Za-z0-9_.\/-])curl[ \t]/ \
                    && t !~ /[ \t](--verbose|--trace[a-z-]*|--libcurl|-[A-Za-z]*v[A-Za-z]*)([ \t=]|$)/) print "bearer"
                else print "token"
            }
            if (t ~ /print-(access|identity)-token|config-helper/) print "token"
            if (t ~ /secrets[ \t]+versions[ \t]+access/) print "secret"
        }')
        case $shown in
            *token*) add_ask "prints a live access token into the transcript" ;;
            *bearer*) add_ask "sends a live gcloud access token with a request; check where it goes" ;;
        esac
        case $shown in *secret*) add_ask "prints a secret's value into the transcript" ;; esac
        ;;
    esac
    ;;
esac

# ---------------------------------------------------------------------------
# Split the command and check each part
# ---------------------------------------------------------------------------
# One part per line: $( and backticks become spaces, ${VAR} becomes $VAR, a
# quote before / * or ? is dropped (so "$DIR"/x stays one word), other quotes
# and brackets become spaces, and the command is cut at && || ; | &.
# Each part starts with the operator before it (; for the first part of a
# line) and a tab.
segs=$(printf '%s\n' "$clean" | tr '\t' ' ' \
    | sed -e 's/\$(/ /g; s/\${\([A-Za-z_][A-Za-z0-9_]*\)\(:-[^}]*\)\{0,1\}}/$\1\2/g' \
        -e "s/[\"']\([/*?]\)/\1/g" \
    | tr "\`\"'(){}" '       ' \
    | awk '{
        op = ";"; rest = $0
        while (match(rest, /&&|\|\||;|\||&/)) {
            printf "%s\t%s\n", op, substr(rest, 1, RSTART - 1)
            op = substr(rest, RSTART, RLENGTH); rest = substr(rest, RSTART + RLENGTH)
        }
        printf "%s\t%s\n", op, rest
    }')
# A command that splits into nothing means a tool is missing: fail, so that
# "onFailure": "block" stops the call instead of letting it through.
[ -n "$segs" ] || { echo "gnomad-guard could not split the command" >&2; exit 1; }

# Where each part runs: the session's directory, moved by each cd or pushd
# that can be followed. After one that can't (cd "$DIR", popd, a cd inside
# bash -c or after then or ||), it's unknown: empty. A cd after && may not
# have run, so only the parts joined to it by && are known to run there. When
# any cd is in a subshell, ( cd dir ) or $(cd dir), no cd can be followed,
# since the parts are split without knowing which are inside it.
here=${cwd:-$PWD}
cd_maybe=""
cd_last=""
sub_cd=""
case $clean in
    *cd*)
        printf '%s' "$clean" | grep -Eq '(\(|`)[[:space:]]*(cd|pushd|popd)([[:space:]]|$)' && sub_cd=1
        ;;
esac

old_ifs=$IFS
IFS=$nl
set -f
for seg in $segs; do
    IFS=$old_ifs
    op=${seg%%"$tab"*}
    seg=${seg#*"$tab"}
    s=" $seg "
    tok_yes=""
    tok_no=""
    if [ -n "$cd_maybe" ] && [ "$op" != "&&" ]; then
        here=""
        cd_maybe=""
    fi
    # A cd followed by & or | ran in a subshell, and one followed by || failed
    # if the next part runs.
    if [ -n "$cd_last" ]; then
        case $op in "&" | "|" | "||") here="" ;; esac
        cd_last=""
    fi
    # The gs:// path to name in a reason, and what kind of data it holds.
    p=""
    rel=""
    what="GCS data"
    case $s in
        *gs://*)
            if mentions 'gsutil|gcloud|hadoop|hdfs'; then
                p=$(gs_path "$s")
                has "$release" && rel=1 && what="gnomAD release data"
            fi
            ;;
    esac

    # -----------------------------------------------------------------------
    # Git: pushes and merges
    # -----------------------------------------------------------------------
    # Every push asks, because it publishes commits; the reason says which
    # kind of push it is.
    #   - A plain force-push (--force, -f, --mirror, or a +branch refspec)
    #     overwrites the remote without checking what's there: block.
    #   - --force-with-lease refuses if the remote has commits you haven't
    #     fetched, so it's the safe way to fix up your own branch: ask, and
    #     suggest --force-if-includes, which stops a background fetch from
    #     letting the lease through. A force-push to main is blocked, and so
    #     is one whose branch can't be worked out (HEAD, or no branch named,
    #     in a repo named by a variable or after cd -).
    #   - Pushing to main, or deleting a remote branch: ask, saying so.
    if gitcmd 'push'; then
        asks_before=$asks
        # The refspecs after the remote name; none means the current branch.
        # Option values (-o ci.skip, --repo url) and redirects (2>&1,
        # > push.log) aren't refspecs.
        refs=$(printf '%s' "$s" | awk '{
            for (i = 1; i <= NF; i++) if ($i == "push") break
            n = 0
            for (i++; i <= NF; i++) {
                if ($i ~ /^[0-9]*[<>]/) { if ($i ~ /^[0-9]*(>|>>|<|<>|>\|)$/) i++; continue }
                if ($i ~ /^(-o|--push-option|--repo|--receive-pack|--exec)$/) { i++; continue }
                if ($i ~ /^-/) continue
                if (++n > 1) printf "%s%s", (n > 2 ? " " : ""), $i
            }
        }')
        pushed=""
        if has '[[:space:]](--force|--mirror|-[[:alnum:]]*f[[:alnum:]]*)[[:space:]]|[[:space:]]\+[^[:space:]]+'; then
            add_block "a plain force-push overwrites the remote without checking what is there. On your own branch use --force-with-lease --force-if-includes, or ask the user to run it"
            pushed=1
        elif has '[[:space:]]--force-with-lease(=[^[:space:]]*)?[[:space:]]'; then
            pushed=1
            # With no refspec, or HEAD, the branch is the current one in the
            # repo being pushed: git -C dir or --git-dir dir, from where this
            # part runs.
            case " $refs " in
                "  " | *" HEAD "* | *" @ "*)
                    # Each -C moves from the last, as in git. GIT_DIR
                    # anywhere in the command names a repo that can't be
                    # worked out.
                    opts=$(printf '%s' "$s" | awk '{
                        for (i = 1; i < NF; i++) {
                            if ($i == "push") break
                            if ($i == "-C") print "C:" $(i + 1)
                            if ($i == "--git-dir") print "G:" $(i + 1)
                            if ($i ~ /^--git-dir=/) print "G:" substr($i, 11)
                        }
                    }')
                    dir=$here
                    g_dir=""
                    case $clean in *GIT_DIR*) dir="" ;; esac
                    IFS=$nl
                    for o in $opts; do
                        case $o in
                            C:*) [ -n "$dir" ] && dir=$(abs_dir "${o#C:}" "$dir") ;;
                            G:*) g_dir=${o#G:} ;;
                        esac
                    done
                    IFS=$old_ifs
                    if [ -n "$g_dir" ] && [ -n "$dir" ]; then
                        g_dir=$(abs_dir "$g_dir" "$dir") || dir=""
                    fi
                    branch=""
                    if [ -n "$dir" ]; then
                        branch=$(git -C "$dir" ${g_dir:+--git-dir "$g_dir"} symbolic-ref --short -q HEAD 2>/dev/null)
                    fi
                    if [ -z "$refs" ]; then
                        refs=$branch
                    else
                        refs=$(printf '%s' "$refs" | awk -v b="$branch" '{
                            for (i = 1; i <= NF; i++) if ($i == "HEAD" || $i == "@") $i = (b == "" ? "?" : b)
                            print
                        }')
                    fi
                    ;;
            esac
            case " $refs " in
                "  " | *" ? "*)
                    add_block "force-pushes a branch gnomad-guard could not identify (HEAD, or no branch named, in a repo set by a variable or after cd -). Name the branch: git push --force-with-lease --force-if-includes origin my-branch"
                    ;;
                *[[:space:]:/]main" "* | *[[:space:]:/]master" "*)
                    add_block "force-push to main rewrites shared history. Ask the user to run it"
                    ;;
                *)
                    why="force-pushes $refs with --force-with-lease, rewriting its history on the remote"
                    has '[[:space:]]--force-if-includes[[:space:]]' \
                        || why="$why; add --force-if-includes so a background fetch can't let the lease through"
                    add_ask "$why"
                    ;;
            esac
        fi
        if has '[[:space:]:/](main|master)[[:space:]]'; then
            add_ask "pushes to main"
        fi
        if has '[[:space:]](--delete|-d)[[:space:]]|[[:space:]]:[^[:space:]]+'; then
            add_ask "deletes a remote branch"
        fi
        # An ordinary push, with no reason above: still ask.
        if [ -z "$pushed" ] && [ "$asks" = "$asks_before" ]; then
            [ -n "$refs" ] || refs="the current branch"
            add_ask "pushes $refs to the remote, which publishes the commits"
        fi
    fi

    # Merging a pull request is the step a reviewer should take.
    if tok 'gh' && tok 'pr' && tok 'merge'; then
        add_ask "merges a pull request"
    fi

    # -----------------------------------------------------------------------
    # Local work that rewind can't bring back
    # -----------------------------------------------------------------------
    # Claude Code's rewind brings a file back only if Claude edited it with its
    # own tools in this session, so a shell command that deletes or resets
    # other files can lose work for good. These ask first, and the reason
    # says so:
    #   - rm of anything but scratch folders (tmp, temp, caches, build, dist,
    #     something named under $TMPDIR when it's set and the command doesn't
    #     set it), whatever comes before it (sudo, xargs, bash -c, find -exec
    #     sh -c, git submodule foreach, then, FOO=1, /bin/rm). A path through
    #     .. or with any other variable in it isn't scratch, and neither is
    #     $TMPDIR itself or $TMPDIR/*, which is /* when it's unset. rm as a subcommand (gsutil rm, docker rm, git
    #     rm without -f) or an argument (grep rm, command -v rm) isn't a
    #     delete.
    #   - find -delete, or find -exec, -execdir or -ok rm
    #   - git reset --hard, git clean -f (not -n, a dry run), a git checkout
    #     of files (-f, --, ., a wildcard, or a name that is a file where git
    #     runs), git restore (not just --staged), git switch
    #     --discard-changes, git worktree remove --force
    #   - git stash drop or clear, and a forced git branch delete (-D, -d -f,
    #     --delete --force), which lose commits rather than files
    if tok 'rm'; then
        # "rm", the number of targets, and the ones that aren't scratch.
        # $TMPDIR is scratch only when it's set here and the command can't
        # set it: no TMPDIR other than $TMPDIR (TMP""DIR counts), no eval or
        # source.
        tmpset=${TMPDIR:+1}
        printf '%s' "$clean" | tr -d "\"'\\\\" \
            | grep -Eq '(^|[^${A-Za-z0-9_])TMPDIR|(^|[^A-Za-z0-9_])(eval|source)([^A-Za-z0-9_]|$)' && tmpset=""
        rm_out=$(printf '%s' "$s" | awk -v tmpd="${TMPDIR:-/tmp}" -v tmpset="$tmpset" '
        function scratch(p,   n, c, j) {
            if (p ~ /(^|\/)\.\.(\/|$)/) return 0
            if (p ~ /^\$TMPDIR([^A-Za-z0-9_]|$)/) return (tmpset && p ~ /^\$TMPDIR\/[^\/*?[$]/)
            if (index(p, "$")) return 0
            if (index(p, tmpd "/") == 1) return 1
            n = split(p, c, "/")
            for (j = 1; j <= n; j++)
                if (c[j] ~ /^(tmp|temp|__pycache__|\.pytest_cache|\.mypy_cache|\.ruff_cache|build|dist|node_modules|.*\.egg-info)$/) return 1
            return 0
        }
        {
            # Each rm, unless it belongs to the word before it (skipping
            # options and their values): a subcommand (gsutil rm, docker rm,
            # git rm without -f) or an argument (grep rm, command -v rm).
            # find -exec rm is left to the find rule.
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^-(exec|execdir|ok|okdir)$/) { i++; continue }
                if ($i !~ /^\\?([^:]*\/)?rm$/) continue
                j = i - 1; v = 0
                while (j >= 1) {
                    if ($j ~ /^-/) { if ($j ~ /^-[vV]$/) v = 1; j--; continue }
                    if (j > 1 && $(j - 1) ~ /^-/ && $(j - 1) !~ /=/) { j -= 2; continue }
                    break
                }
                x = (j >= 1) ? $j : ""; sub(/^.*\//, "", x)
                if (x == "git") {
                    for (k = i + 1; k <= NF && $k != "--"; k++) if ($k ~ /^(-[A-Za-z]*f[A-Za-z]*|--force)$/) x = ""
                }
                if (x ~ /^(gsutil|storage|docker|podman|container|image|npm|pnpm|yarn|brew|git|grep|egrep|fgrep|rg|man|which|type|alias|help|whatis)$/ \
                    || (x == "command" && v)) continue
                break
            }
            if (i > NF) exit
            n = 0; opts = 1; out = ""
            for (i++; i <= NF; i++) {
                t = $i
                if (opts && t == "--") { opts = 0; continue }
                if (opts && t ~ /^-/) continue
                if (t ~ /^[0-9]*[<>]/) { if (t ~ /^[0-9]*(>|>>|<|<>|>\|)$/) i++; continue }
                if (t == "\\" || t == "+") continue
                n++
                if (!scratch(t)) out = out (out == "" ? "" : " ") t
            }
            printf "rm\t%d\t%s", n, out
        }')
        case $rm_out in
            rm"$tab"0"$tab"*)
                add_ask "deletes the files it is given"
                lost_note=1
                ;;
            rm"$tab"*)
                rm_kept=${rm_out#rm"$tab"*"$tab"}
                if [ -n "$rm_kept" ]; then
                    add_ask "deletes local files ($rm_kept)"
                    lost_note=1
                fi
                ;;
        esac
    fi
    if tok 'find' && has '[[:space:]](-delete|-(exec|execdir|ok|okdir)[[:space:]]+(\\|[^[:space:]]*/)?rm)[[:space:]]'; then
        add_ask "deletes the local files find matches"
        lost_note=1
    fi
    if gitcmd 'reset' && tok '--hard'; then
        add_ask "throws away uncommitted changes (git reset --hard)"
        lost_note=1
    fi
    if gitcmd 'clean' && has '[[:space:]]-[[:alnum:]]*f[[:alnum:]]*[[:space:]]|[[:space:]]--force[[:space:]]' \
        && ! has '[[:space:]](-[[:alnum:]]*n[[:alnum:]]*|--dry-run)[[:space:]]'; then
        add_ask "deletes untracked files (git clean)"
        lost_note=1
    fi
    discard=""
    if gitcmd 'checkout'; then
        if has '[[:space:]](--|\.|-f|--force)[[:space:]]'; then
            discard=1
        elif ! has '[[:space:]](-b|-B|--orphan)[[:space:]]'; then
            # The names after checkout, after a line with git -C's directory.
            co=$(printf '%s' "$s" | awk '{
                for (i = 1; i <= NF && $i != "checkout"; i++) if ($i == "-C") c = $(i + 1)
                printf "C:%s\n", c
                for (i++; i <= NF; i++) {
                    if ($i ~ /^[0-9]*[<>]/) { if ($i ~ /^[0-9]*(>|>>|<|<>|>\|)$/) i++; continue }
                    if ($i !~ /^-/) print $i
                }
            }')
            base=$here
            IFS=$nl
            for f in $co; do
                case $f in
                    C:) ;;
                    C:*) base=$(abs_dir "${f#C:}" "$here") ;;
                    *'*'* | *'?'* | *'['*) discard=1 ;;
                    /*) [ -e "$f" ] && discard=1 ;;
                    *) [ -n "$base" ] && [ -e "$base/$f" ] && discard=1 ;;
                esac
            done
            IFS=$old_ifs
        fi
    fi
    if [ -n "$discard" ] \
        || { gitcmd 'restore' && { ! tok '--staged|-S' || tok '--worktree|-W'; }; } \
        || { gitcmd 'switch' && has '[[:space:]](-f|--force|--discard-changes)[[:space:]]'; }; then
        add_ask "throws away uncommitted changes to files"
        lost_note=1
    fi
    if gitcmd 'worktree' && tok 'remove' && has '[[:space:]](--force|-[[:alnum:]]*f[[:alnum:]]*)[[:space:]]'; then
        add_ask "deletes a worktree, even with changes that aren't committed"
        lost_note=1
    fi
    if gitcmd 'stash' && tok 'drop|clear'; then
        add_ask "deletes stashed changes"
    fi
    if gitcmd 'branch' && has '[[:space:]](--delete|-[[:alnum:]]*[dD][[:alnum:]]*)[[:space:]]' \
        && has '[[:space:]](--force|-[[:alnum:]]*[fD][[:alnum:]]*)[[:space:]]'; then
        add_ask "force-deletes a local branch, even with commits that aren't merged anywhere"
    fi

    # -----------------------------------------------------------------------
    # GCS: deletes, release paths and overwrites
    # -----------------------------------------------------------------------
    # Deleting GCS data can't be undone: gsutil rm or rb, gcloud storage rm,
    # hadoop fs -rm, rsync with -d (which deletes whatever the source lacks),
    # and rm -r on a bucket mounted with gcsfuse.
    if { tok 'gsutil' && tok 'rm|rb'; } || { tok 'gcloud' && tok 'storage' && tok 'rm|delete'; } \
        || { tok 'hadoop|hdfs' && tok '-rm|-rmr|-rmdir'; }; then
        add_ask "deletes $what$p"
    fi
    if { tok 'gsutil' && tok 'rsync' && has '[[:space:]]-[[:alnum:]]*d[[:alnum:]]*[[:space:]]'; } \
        || { tok 'gcloud' && tok 'storage' && tok 'rsync' && has '--delete-unmatched-destination-objects'; }; then
        add_ask "syncs with delete, removing $what missing from the source$p"
    fi
    if tok 'rm' && has '[[:space:]](-[[:alnum:]]*[rR][[:alnum:]]*|--recursive)[[:space:]]' \
        && has '[[:space:]]([^[:space:]]*/)?(gcs|gcsfuse|gcs-fuse)(/[^[:space:]]*)?[[:space:]]'; then
        add_ask "runs a recursive rm on a mounted bucket"
    fi

    # Writing to a gnomAD release path with gsutil or gcloud: a cp or rsync
    # whose destination (the last word that isn't an option or a redirect)
    # is a release path, or mv, setmeta, rewrite or compose on one, or acl or
    # iam set or ch. Reading from a release path passes.
    case $s in
        *gs://*)
            if [ -n "$rel" ] && tok 'gsutil|gcloud'; then
                dest=$(printf '%s' "$s" | awk -v r="^$release" '{
                    for (i = 1; i <= NF; i++) {
                        if ($i ~ /^[0-9]*[<>]/) { if ($i ~ /^[0-9]*(>|>>|<|<>|>\|)$/) i++; continue }
                        if ($i !~ /^-/) d = $i
                    }
                } END { if (d ~ r) print 1 }')
                if tok 'mv|setmeta|rewrite|compose' || { tok 'acl|iam' && tok 'set|ch'; } \
                    || { tok 'cp|rsync' && [ -n "$dest" ]; }; then
                    add_ask "writes to a gnomAD release path$p"
                fi
            fi
            ;;
    esac

    # In our pipeline scripts, --overwrite without --test replaces production
    # Tables; with --test it writes to a temp bucket. kubectl's, helm's and
    # oc's --overwrite pass.
    if tok '--overwrite' && ! tok 'kubectl|helm|oc' \
        && ! has '[[:space:]]--(test|use-test-dataset|test-[[:alnum:]-]+)([[:space:]=])'; then
        add_ask "passes --overwrite with no --test, which can replace production Tables"
    fi

    # -----------------------------------------------------------------------
    # GCS: requester-pays and billing projects
    # -----------------------------------------------------------------------
    # A billing project (gsutil -u, or --billing-project on gsutil, gcloud
    # storage or a command naming a gs:// path) is only for requester-pays
    # buckets. With one named, it's how you read it: ask, and point to the
    # free mirror. With none named, it only costs us: block. Copying from
    # the requester-pays bucket without one asks too. --billing-project on
    # other gcloud commands (compute, dataproc) passes.
    billing=""
    if tok 'gsutil' && gsutil_billing; then
        billing=1
    elif mentions '--billing-project' && has '[[:space:]]--billing-project([[:space:]=])'; then
        case $s in
            *gs://*) billing=1 ;;
            *) { tok 'gsutil' || { tok 'gcloud' && tok 'storage'; }; } && billing=1 ;;
        esac
    fi
    if [ -n "$billing" ]; then
        if has "$rp_bucket"; then
            add_ask "$read_rp"
        else
            add_block "$bill_other"
        fi
    else
        case $s in
            *gs://*) has "$rp_bucket" && tok 'cp|rsync|cat|du' && add_ask "$read_rp" ;;
        esac
    fi
    # hailctl --requester-pays-allow-buckets names the buckets to bill for:
    # fine for requester-pays buckets, ask for any other.
    if mentions '--requester-pays-allow-buckets' && has '[[:space:]]--requester-pays-allow-buckets([[:space:]=])'; then
        other=$(printf '%s' "$s" | awk -v rp="^($rp_names)$" '{
            for (i = 1; i <= NF; i++) {
                v = ""
                if ($i == "--requester-pays-allow-buckets") v = $(i + 1)
                else if ($i ~ /^--requester-pays-allow-buckets=/) v = substr($i, 32)
                n = split(v, b, ",")
                for (j = 1; j <= n; j++) if (b[j] !~ rp) { printf "%s%s", sep, b[j]; sep = ", " }
            }
        }')
        [ -n "$other" ] && add_ask "bills a project for buckets gnomad-guard doesn't know are requester-pays ($other); on any other bucket that only costs us"
    fi

    # -----------------------------------------------------------------------
    # Dataproc clusters and jobs
    # -----------------------------------------------------------------------
    # We share clusters, so stopping or deleting one can kill someone else's
    # job: hailctl dataproc stop, gcloud dataproc clusters stop or delete,
    # deployctl dataproc-cluster stop. Cancelling a job, a Dataproc batch or
    # a Hail Batch asks too. hailctl's --dry-run only prints the gcloud
    # command, so it passes when the whole command is plain words (letters,
    # digits and . _ / = : , @ + -, so nothing can run, hide or be commented
    # out inside it, and the printed command can't be piped to a shell),
    # hailctl is the part's command, and --dry-run is a word of its own
    # before any --, not the value of an option before it (--labels
    # --dry-run).
    dry=""
    case $clean in *[!A-Za-z0-9_./=:,@+\ -]*) ;; *)
        mentions '--dry-run' && printf '%s\n' "$s" | awk '{
            for (i = 1; i <= NF; i++) {
                if ($i == "--") exit 1
                if ($i == "--dry-run") {
                    p = $(i - 1)
                    exit (p ~ /^-/ && p !~ /=/ && p !~ /^(-q|--quiet|--async|--single-node|--enable-component-gateway|--debug-mode|--requester-pays-allow-all|--big-executors|--update-hail-version|--no-[a-z-]+)$/)
                }
            }
            exit 1
        }' && dry=check ;;
    esac
    if [ -n "$dry" ]; then
        dry=""
        set -- $seg
        while case $1 in *=*) true ;; *) false ;; esac; do shift; done
        [ "${1##*/}" = hailctl ] && dry=1
    fi
    if mentions 'dataproc' && [ -z "$dry" ]; then
        if { tok 'gcloud' && tok 'dataproc' && tok 'clusters' && tok 'delete|stop'; } \
            || { tok 'hailctl' && tok 'dataproc' && tok 'stop'; } \
            || { tok 'deployctl' && tok 'dataproc-cluster' && tok 'stop'; }; then
            name=$(cluster_name)
            add_ask "stops or deletes Dataproc cluster ${name:-?}; someone else's job may be running on it"
        fi
        if tok 'gcloud' && tok 'dataproc' && tok 'jobs' && tok 'kill|delete'; then
            add_ask "cancels a Dataproc job"
        fi
        if tok 'gcloud' && tok 'dataproc' && tok 'batches' && tok 'cancel|delete'; then
            add_ask "cancels or deletes a Dataproc batch"
        fi
    fi
    if tok 'hailctl' && tok 'batch' && tok 'cancel|delete'; then
        add_ask "cancels a Hail Batch"
    fi

    # A cluster bills from the moment it starts, so every start asks
    # (hailctl dataproc start, gcloud dataproc clusters create). The reason
    # names what makes this one expensive:
    #   - $max_workers or more workers in all: --num-workers,
    #     --num-secondary-workers, --num-preemptible-workers, and hailctl's
    #     --n-workers, --n-pre-workers, -w and -p
    #   - non-preemptible secondary workers
    #   - no auto-stop: none of --max-idle, --max-age or --expiration-time,
    #     with or without gcloud's delete- or stop- in front
    #   - a --max-idle over a day
    # A change (hailctl dataproc modify, gcloud dataproc clusters update) asks
    # only for those, or for removing an auto-stop (--no-max-idle,
    # --no-max-age). An autoscaling policy's maximum lives in the policy, so
    # it isn't seen here.
    starting=""
    resizing=""
    if mentions 'dataproc' && [ -z "$dry" ]; then
        { tok 'hailctl' && tok 'dataproc' && tok 'start'; } \
            || { tok 'gcloud' && tok 'dataproc' && tok 'clusters' && tok 'create'; } && starting=1
        { tok 'hailctl' && tok 'dataproc' && tok 'modify'; } \
            || { tok 'gcloud' && tok 'dataproc' && tok 'clusters' && tok 'update'; } && resizing=1
    fi
    if [ -n "$starting$resizing" ]; then
        name=$(cluster_name)
        hc=""
        tok 'hailctl' && hc=1
        # The total workers, a tab, a --max-idle over a day, if any, a tab,
        # and the values it can't read: a worker count that isn't a number
        # ($N, or 4'00', split in two), or a --max-idle that isn't a run of
        # numbers and units (2d1h). hailctl's -w and -p can have the value
        # attached (-w400).
        sizes=$(printf '%s' "$s" | awk -v hc="$hc" '{
            for (i = 1; i <= NF; i++) {
                n = split($i, kv, "=")
                key = kv[1]
                v = (n > 1 ? kv[2] : $(i + 1))
                after = (n > 1 ? $(i + 1) : $(i + 2))
                if (hc && $i ~ /^-[wp]./) { key = substr($i, 1, 2); v = substr($i, 3); after = $(i + 1) }
                split_v = (after ~ /^[0-9]+[smhdSMHD]?$/)
                if (key ~ /^--(num-(secondary-|preemptible-)?workers|n-workers|n-pre-workers)$/ \
                    || (hc && key ~ /^-[wp]$/)) {
                    if (v ~ /^[0-9]+$/ && !split_v) t += v
                    else bad = bad (bad == "" ? "" : "; ") "a worker count gnomad-guard cannot read (" v ")"
                }
                if (key ~ /^--((delete|stop)-)?max-idle$/) {
                    if (v !~ /^([0-9]+[smhdSMHD])+$/ || split_v) {
                        bad = bad (bad == "" ? "" : "; ") "a --max-idle gnomad-guard cannot read (" v ")"
                        continue
                    }
                    x = 0; w = tolower(v)
                    while (match(w, /^[0-9]+[smhd]/)) {
                        u = substr(w, RLENGTH, 1)
                        x += substr(w, 1, RLENGTH - 1) * (u == "d" ? 86400 : u == "h" ? 3600 : u == "m" ? 60 : 1)
                        w = substr(w, RLENGTH + 1)
                    }
                    if (x > 86400) idle = v
                }
            }
            printf "%d\t%s\t%s", t, idle, bad
        }')
        workers=${sizes%%"$tab"*}
        idle=${sizes#*"$tab"}
        bad=${idle#*"$tab"}
        idle=${idle%%"$tab"*}
        cost=""
        [ "$workers" -ge "$max_workers" ] && cost="$workers workers"
        [ -n "$bad" ] && cost="${cost:+$cost; }$bad"
        has 'non-preemptible' && cost="${cost:+$cost; }non-preemptible secondary workers"
        [ -n "$idle" ] && cost="${cost:+$cost; }--max-idle $idle, more than a day"
        if [ -n "$starting" ]; then
            has '[[:space:]]--((delete|stop)-)?(max-idle|max-age|expiration-time)([[:space:]=])' \
                || cost="${cost:+$cost; }no --max-idle or --max-age, so it bills until someone stops it"
            if [ -n "$cost" ]; then
                add_ask "starts Dataproc cluster ${name:-?}: $cost"
            else
                add_ask "starts Dataproc cluster ${name:-?}, which bills while it runs"
            fi
        else
            has '[[:space:]]--no-((delete|stop)-)?(max-idle|max-age|expiration-time)[[:space:]]' \
                && cost="${cost:+$cost; }removes its auto-stop, so it bills until someone stops it"
            [ -n "$cost" ] && add_ask "modifies Dataproc cluster ${name:-?}: $cost"
        fi
    fi

    # -----------------------------------------------------------------------
    # Secrets and permissions
    # -----------------------------------------------------------------------
    # IAM decides who can read, write or delete our data, so changing it is
    # blocked: gcloud ... add-iam-policy-binding, remove-iam-policy-binding or
    # set-iam-policy (projects, buckets), gcloud iam create, delete, update,
    # enable, upload or copy (roles, service accounts, keys), gsutil iam ch or
    # set. Reading a policy (get-iam-policy, gsutil iam get) passes.
    if { tok 'gcloud' && tok 'add-iam-policy-binding|remove-iam-policy-binding|set-iam-policy'; } \
        || { tok 'gcloud' && tok 'iam' && tok 'create|delete|update|undelete|enable|disable|upload|copy'; } \
        || { tok 'gsutil' && tok 'iam' && tok 'set|ch'; }; then
        add_block "changes IAM permissions, which decide who can read, write or delete our data. Ask the user to run it"
    fi

    # A command that touches a .env file (cat .env, source .envrc) can print
    # secrets into the transcript. Templates (.env.example, .env.sample,
    # .env.template) and leaving .env out (rsync --exclude=.env) pass.
    case $s in *.env*)
        if printf '%s' "$s" \
            | sed -E 's/\.env\.(example|sample|template)([[:space:]])/\2/g; s/--(exclude|include)(=|[[:space:]]+)\.env([[:space:]])/\3/g' \
            | grep -Eq '[[:space:]/<]\.env(rc|\.[^[:space:]/]+)?[[:space:]]|[^[:space:]/]\.env[[:space:]]'; then
            add_ask "reads or changes a .env file, which can hold secrets"
        fi
        ;;
    esac

    # Project-wide changes that are hard to undo, and access changes outside
    # IAM, block: deleting a project, unlinking its billing, turning off a
    # service, org policies, deleting a secret or logs, project-wide VM
    # metadata (it can turn off OS Login or add SSH keys), the service account
    # a VM runs as, acting as a service account, and firewall rules, which
    # BITS sets up. Deleting a VM, disk or snapshot, a transfer that deletes
    # what it copied, switching gcloud's account or project, and deleting a
    # budget ask.
    if mentions 'gcloud'; then
        gb=""
        ga=""
        case $(gcloud_words) in
            *" projects delete "*) gb="deletes a Google Cloud project" ;;
            *" billing projects unlink "*) gb="unlinks a project's billing, which stops everything in it" ;;
            *" services disable "*) gb="turns off a Google Cloud service for the whole project" ;;
            *" org-policies set-policy "* | *" org-policies delete "* | *" org-policies reset "*)
                gb="changes an organization policy" ;;
            *" secrets delete "* | *" secrets versions destroy "*)
                gb="deletes a secret or a version of one, which can't be brought back" ;;
            *" logging sinks delete "* | *" logging buckets delete "* | *" logging logs delete "*)
                gb="deletes logs or where they are sent, which audits rely on" ;;
            *" compute project-info add-metadata "* | *" compute project-info remove-metadata "*)
                gb="changes project-wide VM metadata, which can turn off OS Login or add SSH keys" ;;
            *" compute instances set-service-account "*) gb="changes the service account a VM runs as" ;;
            *" config set auth/impersonate_service_account "*) gb="makes gcloud act as a service account" ;;
            *" compute firewall-rules create "* | *" compute firewall-rules update "* | *" compute firewall-rules delete "*)
                gb="changes firewall rules, which BITS sets up" ;;
            *" compute instances delete "* | *" compute disks delete "* | *" compute snapshots delete "*)
                ga="deletes a Compute Engine VM, disk or snapshot, which can't be brought back" ;;
            *" transfer jobs create "* | *" transfer jobs update "*)
                case $s in *--delete-from*) ga="sets up a transfer that deletes files after copying them" ;; esac ;;
            *" auth activate-service-account "*)
                ga="switches gcloud to a service account, so later commands run with its permissions" ;;
            *" config set project "* | *" config set core/project "*)
                ga="changes gcloud's default project, which every later command uses" ;;
            *" billing budgets delete "*) ga="deletes a billing budget, which warns us before costs run over" ;;
        esac
        [ -n "$gb" ] && add_block "$gb. Ask the user to run it"
        [ -n "$ga" ] && add_ask "$ga"
    fi

    # -----------------------------------------------------------------------
    # Bucket-owner settings
    # -----------------------------------------------------------------------
    # Settings only a bucket's owner can change, any of which can lose or
    # expose data. A retention lock can never be undone, so it blocks; the
    # rest ask, saying what the change can cost.
    b=${p# (gs://}
    b=${b%%[/)]*}
    b=${b:+gs://$b}
    if { tok 'gsutil' && tok 'retention' && tok 'lock'; } \
        || { bucket_update && has '[[:space:]]--lock-retention-period([[:space:]=])'; }; then
        add_block "locks the retention policy on ${b:-a bucket}, which can't be undone: no object can be deleted before it expires, and the bucket can't be deleted. Ask the user to run it"
    fi
    if { tok 'gsutil' && tok 'lifecycle' && tok 'set'; } \
        || { bucket_update && has '[[:space:]]--lifecycle-file([[:space:]=])'; }; then
        add_ask "sets lifecycle rules on ${b:-a bucket}, which can delete objects in the background"
    fi
    if { tok 'gsutil' && tok 'retention' && tok 'set'; } \
        || { bucket_update && has '[[:space:]]--retention-period([[:space:]=])'; }; then
        add_ask "sets a retention policy on ${b:-a bucket}: no object can be deleted or overwritten until it is that old"
    fi
    if { tok 'gsutil' && tok 'versioning' && tok 'set' && tok 'off|suspended'; } \
        || { bucket_update && has '[[:space:]](--no-versioning|--clear-soft-delete|--soft-delete-duration)([[:space:]=])'; }; then
        add_ask "turns off versioning or changes soft delete on ${b:-a bucket}, the only way back for deleted objects"
    fi
    if { tok 'gsutil' && tok 'requesterpays' && tok 'set'; } \
        || { bucket_update && has '[[:space:]]--(no-)?requester-pays([[:space:]=])'; }; then
        add_ask "changes requester-pays on ${b:-a bucket}: off means we pay for everyone's downloads, on breaks free readers"
    fi
    # Making data public blocks, as the IAM change that does the same does:
    # an ACL for allUsers or allAuthenticatedUsers, or a public-read canned
    # ACL (gsutil acl or defacl, gsutil cp -a, --predefined-acl). Other ACL
    # changes ask, and so does turning off public-access prevention or uniform
    # bucket-level access, after which objects can be made public.
    acl=""
    if { tok 'gsutil' && tok 'acl|defacl' && tok 'set|ch'; } \
        || { tok 'gcloud' && tok 'storage' && has '[[:space:]](--predefined-acl|--predefined-default-object-acl|--add-acl-grant|--acl-file|--default-object-acl-file)([[:space:]=])'; }; then
        acl=1
    fi
    if { [ -n "$acl" ] || { tok 'gsutil' && tok 'cp|mv|rsync' && has '[[:space:]]-a[[:space:]]'; }; } \
        && has '[Aa]ll[Uu]sers|[Aa]ll[Aa]uthenticated[Uu]sers|(public|authenticated)-?[Rr]ead'; then
        add_block "makes ${b:-objects} readable by anyone; internal gnomAD data must never be public. Ask the user to run it"
    elif [ -n "$acl" ]; then
        add_ask "changes who can access ${b:-a bucket}"
    fi
    if { tok 'gsutil' && tok 'set' && { { tok 'pap' && tok 'unspecified|inherited'; } || { tok 'ubla|bucketpolicyonly' && tok 'off'; }; }; } \
        || { bucket_update && has '[[:space:]](--no-public-access-prevention|--no-pap|--public-access-prevention[[:space:]=](unspecified|inherited)|--no-uniform-bucket-level-access|--no-ubla)([[:space:]=]|$)'; }; then
        add_ask "turns off public-access prevention or uniform bucket-level access on ${b:-a bucket}, so its objects can be made public"
    fi
    if { tok 'gsutil' && tok 'kms' && tok 'encryption' && has '[[:space:]]-[kd][[:space:]]'; } \
        || { bucket_update && has '[[:space:]](--default-encryption-key|--clear-default-encryption-key)([[:space:]=])'; } \
        || { tok 'gcloud' && tok 'kms' && tok 'versions' && tok 'disable|destroy'; }; then
        add_ask "changes or disables an encryption key; data under a lost key can never be read"
    fi
    # A signed URL lets anyone with the link read the object until it expires.
    if { tok 'gsutil' && tok 'signurl'; } || { tok 'gcloud' && tok 'storage' && tok 'sign-url'; }; then
        dur=$(printf '%s' "$s" | awk '{
            for (i = 1; i < NF; i++) {
                if ($i == "-d" || $i == "--duration") { print $(i + 1); exit }
                if ($i ~ /^--duration=/) { sub(/^--duration=/, "", $i); print $i; exit }
            }
        }')
        add_ask "creates a signed URL${dur:+ valid for $dur}; anyone with the link can read ${p:-the object} until it expires"
    fi

    # A cd moves where the parts after it run.
    set -- $seg
    case $1 in
        cd | pushd)
            if [ -n "$sub_cd" ] || { [ "$op" != "&&" ] && [ "$op" != ";" ]; } \
                || { [ "$1" = pushd ] && [ -z "$2" ]; }; then
                here=""
            else
                here=$(abs_dir "${2:-$HOME}" "$here")
                [ "$op" = "&&" ] && cd_maybe=1
            fi
            cd_last=1
            ;;
        popd) here="" ;;
        *)
            case $s in *" cd "* | *" pushd "* | *" popd "*) here="" ;; esac
            ;;
    esac
    IFS=$nl
done
set +f
IFS=$old_ifs

# ---------------------------------------------------------------------------
# Answer
# ---------------------------------------------------------------------------
# Any block wins over any ask; with neither, the call passes silently.
[ -n "$blocks" ] && block "$blocks"
if [ -n "$asks" ]; then
    [ -n "$lost_note" ] \
        && asks="$asks; Claude Code's rewind can bring a file back only if Claude edited it with its own tools in this session"
    ask "this command $asks"
fi
exit 0
