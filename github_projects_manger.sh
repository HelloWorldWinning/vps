#!/usr/bin/env bash
# Interactive manager for personal repositories on github.com. Bash 4+.
set +x
set +a
umask 077
export LC_ALL=C
for tool in curl jq git mktemp; do
    command -v "$tool" >/dev/null || { echo "Missing dependency: $tool" >&2; exit 1; }
done
start_dir=$PWD
owner=HelloWorldWinning
tmp=$(mktemp -d) || exit 1
tmp=$(cd -- "$tmp" && pwd -P) || exit 1
trap 'rm -rf -- "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
unset session_token
login=
answer=
declare -A cache
ask() { printf '%s' "$1"; IFS= read -r answer || exit 0; }
valid_owner() { [[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]]; }
valid_repo() {
    [[ $1 =~ ^[a-zA-Z0-9._-]{1,100}$ && $1 != . && $1 != .. && ${1,,} != .git ]]
}
new_token() {
    login=
    cache=()
    printf 'GitHub token (hidden, Enter cancels): '
    IFS= read -rs session_token || exit 0
    printf '\n'
    [[ -n $session_token ]]
}
# HTTP status, body and headers are separate so callers can handle 404/422.
request() {
    local mode=$1 method=$2 path=$3 payload=${4-}
    local -a args=(-q -sS --connect-timeout 10 --max-time 60
        -X "$method" -H 'Accept: application/vnd.github+json'
        -D "$tmp/headers" -o "$tmp/body" -w '%{http_code}')
    [[ $method == POST ]] && args+=(-H 'Content-Type: application/json' --data-binary "$payload")
    if [[ $mode == auth ]]; then
        [[ $session_token =~ ^[A-Za-z0-9_.-]+$ ]] || { status=401; return 0; }
        status=$(printf 'Authorization: Bearer %s\n' "$session_token" |
            curl "${args[@]}" -H @- "https://api.github.com$path")
    else
        status=$(env -u GH_TOKEN curl "${args[@]}" "https://api.github.com$path")
    fi
}
http_error() {
    printf 'GitHub HTTP %s: %s\n' "$status" "$(jq -r '(.message // "Unexpected response") + (if .errors then " " + (.errors|tojson) else "" end)' "$tmp/body" 2>/dev/null)" >&2
    awk 'tolower($1) ~ /^(retry-after:|x-ratelimit-reset:|x-ratelimit-remaining:)$/ {print}' "$tmp/headers" >&2
}
auth() {
    [[ -n $login ]] && return 0
    if [[ ! ${session_token+x} ]]; then session_token=${GH_TOKEN-}; fi
    while :; do
        [[ -n $session_token ]] || new_token || return 1
        request auth GET /user || return 1
        case $status in
            200) login=$(jq -er '.login | strings' "$tmp/body") && valid_owner "$login" && return 0
                 login=; return 1 ;;
            401) echo 'Token rejected.'; new_token || return 1 ;;
            *) http_error; return 1 ;;
        esac
    done
}
get() {
    local mode=$1 path=$2
    while :; do
        [[ $mode == public ]] || auth || return 1
        request "$mode" GET "$path" || return 1
        [[ $mode == auth && $status == 401 ]] || return 0
        echo 'Token expired or rejected.'
        new_token || return 1
    done
}
destination() {
    local name=$1 parent
    while :; do
        ask "Clone parent [$start_dir] (:back cancels): "
        [[ $answer != :back ]] || return 1
        parent=${answer:-$start_dir}
        case $parent in '~') parent=$HOME ;; '~/'*) parent="$HOME/${parent:2}" ;; esac
        [[ $parent == /* ]] || parent="$start_dir/$parent"
        mkdir -p -- "$parent" || continue
        parent=$(cd -- "$parent" && pwd -P) || continue
        target="${parent%/}/$name"
        if [[ -e $target || -L $target ]]; then echo "Already exists: $target"; continue; fi
        if [[ ! -w $parent ]]; then echo "Cannot write to $parent"; continue; fi
        return 0
    done
}
cat > "$tmp/askpass" <<'PASS'
#!/bin/sh
case "$1" in
    "Username for 'https://github.com':"*) printf '%s\n' "$CLONE_LOGIN" ;;
    "Password for 'https://"${CLONE_LOGIN}"@github.com':"*) printf '%s\n' "$CLONE_TOKEN" ;;
    *) exit 1 ;;
esac
PASS
chmod 700 "$tmp/askpass" || exit 1
clone_repo() {
    local full=$1 mode=$2 prompt=/bin/false
    local secret= account=
    if [[ $mode == auth ]]; then
        auth || return 1
        prompt=$tmp/askpass; secret=$session_token; account=$login
    fi
    printf 'Cloning https://github.com/%s into %s\n' "$full" "$target"
    # Reserve the destination atomically, including against another manager.
    mkdir -- "$target" || return 1
    if (cd -- "$tmp" && env -u GH_TOKEN GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
        GIT_TERMINAL_PROMPT=0 GIT_ASKPASS="$prompt" CLONE_TOKEN="$secret" CLONE_LOGIN="$account" \
        git -c credential.helper= -c http.followRedirects=false clone -- "https://github.com/$full.git" "$target"); then
        printf 'Ready: %s\n' "$target"
    else
        rmdir -- "$target" 2>/dev/null || :
        printf 'Clone failed. Retry from menu 5: %s\n' "$full" >&2
        return 1
    fi
}
create_repo() {
    local name full private desc payload created_login
    auth || return
    if [[ ${owner,,} != "${login,,}" ]]; then
        ask "Browsing $owner. Create under authenticated account $login? [y/N]: "
        [[ ${answer,,} == y ]] || return
    fi
    created_login=$login
    while :; do
        ask 'New repository name (Enter returns): '; name=$answer
        [[ -n $name ]] || return
        valid_repo "$name" || { echo 'Use 1-100 letters, digits, dots, underscores or hyphens.'; continue; }
        full="$created_login/$name"
        get auth "/repos/$full" || return
        [[ $created_login == "$login" ]] || { echo 'Account changed. Restart creation.'; return; }
        case $status in
            200|301) echo "Name already in use: $full"; continue ;;
            404) break ;;
            *) http_error; return ;;
        esac
    done
    ask 'Description (optional): '; desc=$answer
    while :; do
        ask 'Visibility [private/public, default private]: '
        case ${answer,,} in ''|private) private=true; break ;; public) private=false; break ;; esac
    done
    destination "$name" || return
    printf 'Repository: %s | private=%s\nDescription: %s\nLocal path: %s\n' "$full" "$private" "$desc" "$target"
    ask 'Create and clone? [y/N]: '; [[ ${answer,,} == y ]] || return
    payload=$(jq -cn --arg name "$name" --arg description "$desc" --argjson private "$private" \
        '{name:$name,description:$description,private:$private}') || return
    if ! request auth POST /user/repos "$payload" || [[ $status == 5?? ]]; then
        echo 'Create outcome uncertain. Checking GitHub before any retry.'
        if get auth "/repos/$full" && [[ $status == 200 ]]; then echo "Repository now exists: https://github.com/$full (use menu 5 to clone)."
        else echo "Could not confirm creation of $full."; fi
        cache=(); return
    fi
    if [[ $status != 201 ]]; then
        http_error
        if [[ $status == 401 ]]; then new_token || return; echo 'Restart creation with the replacement token.'; fi
        return
    fi
    echo "Created: https://github.com/$full"
    cache=()
    if [[ $private == true ]]; then clone_repo "$full" auth; else clone_repo "$full" public; fi
}
load_list() {
    local mode=$1 page=1 path base key="$1/$owner"
    [[ $mode == public ]] || auth || return 1
    [[ -z ${cache[$key]-} ]] || return 0
    base="/users/$owner/repos?type=owner"
    [[ $mode == public ]] || base='/user/repos?visibility=all&affiliation=owner,collaborator,organization_member'
    : > "$tmp/rows"
    local original_login=$login
    while :; do
        path="$base&sort=pushed&direction=desc&per_page=100&page=$page"
        get "$mode" "$path" || return 1
        if [[ $mode == auth && $login != "$original_login" ]]; then echo 'Account changed. Reload list.'; return 1; fi
        [[ $status == 200 ]] || { http_error; return 1; }
        jq -ce 'if type=="array" then . else error("Invalid list") end' "$tmp/body" >/dev/null || return 1
        jq -c --arg owner "$owner" '.[] | select((.owner.login|ascii_downcase)==($owner|ascii_downcase)) |
            {name,full_name,private,pushed_at,description}' "$tmp/body" >> "$tmp/rows" || return 1
        grep -iq '^link:.*rel="next"' "$tmp/headers" || break
        ((page++))
    done
    cache[$key]=$(jq -sc '.' "$tmp/rows") || return 1
}
browse() {
    local mode=$1 query=${2-} only_private=false rows count idx name full vis
    while :; do
        load_list "$mode" || { echo 'Complete repository list unavailable.'; return; }
        rows=$(jq -c --arg q "$query" --argjson p "$only_private" \
            '[.[] | select((.name|ascii_downcase|contains($q|ascii_downcase)) and (( $p | not ) or .private))]' \
            <<< "${cache[$mode/$owner]}") || return
        count=$(jq length <<< "$rows")
        printf '\n%s repositories matching "%s" (private-only=%s)\n' "$count" "$query" "$only_private"
        jq -r 'to_entries[] | [.key+1,.value.full_name,(if .value.private then "private" else "public" end),
            (.value.pushed_at // "-"),((.value.description // "")[:70])] | @tsv' <<< "$rows"
        ask 'Number to clone | f filter | p toggle private-only | r refresh | Enter back: '
        case $answer in
            '') return ;;
            f) ask 'Name contains: '; query=$answer ;;
            p) if [[ $mode == public ]]; then echo 'Use menu 3 for private repositories.'
               elif [[ $only_private == true ]]; then only_private=false; else only_private=true; fi ;;
            r) unset 'cache[$mode/$owner]' ;;
            *) [[ $answer =~ ^[1-9][0-9]{0,8}$ ]] && ((answer <= count)) || continue
               idx=$((answer-1))
               IFS=$'\t' read -r name full vis < <(jq -r --argjson i "$idx" '.[$i] | [.name,.full_name,(if .private then "auth" else "public" end)]|@tsv' <<< "$rows")
               destination "$name" && clone_repo "$full" "$vis"
               return ;;
        esac
    done
}
choose_mode() {
    ask 'Include private repositories? [y/N]: '
    mode=public
    [[ ${answer,,} != y ]] || mode=auth
}
direct_clone() {
    local full name mode
    ask 'Repository name, owner/repo or GitHub HTTPS URL: '
    full=$answer
    if [[ $full == https://github.com/* ]]; then
        full=${full#https://github.com/}; full=${full%/}; full=${full%.git}
        [[ $full == */* ]] || { echo 'Expected an owner and repository in URL.'; return; }
    fi
    [[ $full == */* ]] || full="$owner/$full"
    name=${full#*/}
    valid_owner "${full%%/*}" && valid_repo "$name" || { echo 'Invalid repository.'; return; }
    choose_mode
    if [[ $mode == auth ]]; then
        get auth "/repos/$full" || return
        [[ $status == 200 ]] || { http_error; return; }
        [[ $(jq -r '.private' "$tmp/body") == true ]] || mode=public
    fi
    destination "$name" && clone_repo "$full" "$mode"
}
while :; do
    printf '\nGitHub user: %s | Default clone parent: %s\n' "$owner" "$start_dir"
    printf '%s\n' '1  List public repositories' '2  Search repositories by name' \
        '3  List repositories including private' '4  Create and clone' '5  Clone repository' \
        '6  Change browsing user' '7  Replace session token' '0  Exit'
    ask '> '
    case $answer in
        1) browse public ;;
        2) ask 'Name contains: '; query=$answer; choose_mode; browse "$mode" "$query" ;;
        3) browse auth ;;
        4) create_repo ;;
        5) direct_clone ;;
        6) ask 'GitHub user [HelloWorldWinning]: '; candidate=${answer:-HelloWorldWinning}
           if valid_owner "$candidate"; then owner=$candidate; cache=(); else echo 'Invalid user.'; fi ;;
        7) new_token && auth ;;
        0) exit 0 ;;
        *) echo 'Choose a menu number.' ;;
    esac
done
