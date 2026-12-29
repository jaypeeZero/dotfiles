# shellcheck shell=bash
# Behavior tests for the `ollama_proxy` section of setup.sh, and for the script
# it keeps running. launchctl and caddy are stand-ins, so nothing on this
# machine is loaded or started. Run from the repo root:
#   bash tests/ollama-proxy.test.sh
set -u

here="$(cd "$(dirname "$0")" && pwd)"
repo="$here/.."

[ "$(uname -s)" = Darwin ] || { printf 'skip all (launchd is macOS only)\n'; exit 0; }

fix="$(mktemp -d)"
trap 'rm -rf "$fix"' EXIT

fails=0
check() {
    if [ "$3" = "$2" ]; then
        printf 'ok %s\n' "$1"
    else
        printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"
        fails=$((fails + 1))
    fi
}

# new_machine <name> -> a DF checkout, a HOME, and stand-ins under $fix/<name>
new_machine() {
    local root="$fix/$1"
    mkdir -p "$root/df/bin" "$root/df/launchd" "$root/df/bash_includes" "$root/home/.config/caddy" "$root/stand-ins"
    touch "$root/home/.config/caddy/ollama-gateway.Caddyfile"
    cp "$repo/bin/ollama-gateway-proxy" "$root/df/bin/"
    cp "$repo/launchd/local.ollama-gateway-proxy.plist" "$root/df/launchd/"

    # Loaded means the file $root/loaded exists; $root/refuse makes loading fail,
    # and $root/silent makes the proxy never answer.
    cat > "$root/stand-ins/launchctl" <<EOF
#!/bin/sh
case "\$1" in
    print) [ -e "$root/loaded" ] ;;
    bootstrap) [ ! -e "$root/refuse" ] && touch "$root/loaded" && echo loaded >> "$root/loads" ;;
    bootout) rm "$root/loaded" ;;
esac
EOF
    cat > "$root/stand-ins/nc" <<EOF
#!/bin/sh
[ -e "$root/loaded" ] && [ ! -e "$root/silent" ]
EOF
    printf '#!/bin/sh\n' > "$root/stand-ins/sleep"
    cat > "$root/stand-ins/caddy" <<EOF
#!/bin/sh
echo "token=\$OLLAMA_GATEWAY_TOKEN other=\${OTHER_KEY:-none}"
EOF
    chmod +x "$root"/stand-ins/*
}

in_machine() {
    local root="$fix/$1"
    shift
    env -u OLLAMA_GATEWAY_TOKEN DF="$root/df" HOME="$root/home" PATH="$root/stand-ins:$PATH" "$@"
}

run_section() {
    in_machine "$1" bash "$repo/setup.sh" --headless ollama_proxy >"$fix/$1.log" 2>&1
}

agent() { printf '%s/home/Library/LaunchAgents/local.ollama-gateway-proxy.plist' "$fix/$1"; }
exists() { if [ -e "$1" ] || [ -L "$1" ]; then echo yes; else echo no; fi; }

new_machine ok
printf 'export OTHER_KEY=private\nexport OLLAMA_GATEWAY_TOKEN=lamp-oil\n' > "$fix/ok/df/bash_includes/env.bash"
run_section ok
check "with the token set, exit 0" "0" "$?"
check "the agent is a link to the repo file" \
    "$fix/ok/df/launchd/local.ollama-gateway-proxy.plist" "$(readlink "$(agent ok)")"
check "the agent is loaded" "yes" "$(exists "$fix/ok/loaded")"
check "the token is never printed" "no" "$(grep -q lamp-oil "$fix/ok.log" && echo yes || echo no)"
rm "$(agent ok)"
run_section ok
check "a missing link is put back, and announced first" "yes yes" \
    "$(exists "$(agent ok)") $(grep -q "→ link" "$fix/ok.log" && echo yes || echo no)"
run_section ok
check "second run exits 0" "0" "$?"
check "second run does not load it again" "1" "$(wc -l < "$fix/ok/loads" | tr -d ' ')"

check "caddy gets the token from env.bash, and no other key" \
    "token=lamp-oil other=none" "$(in_machine ok "$fix/ok/df/bin/ollama-gateway-proxy")"
printf 'export OLLAMA_GATEWAY_TOKEN=newer\n' > "$fix/ok/home/.secrets"
check "a token in .secrets wins over env.bash, as in a shell" \
    "token=newer other=none" "$(in_machine ok "$fix/ok/df/bin/ollama-gateway-proxy")"

new_machine no-token
run_section no-token
check "without a token, exit 0" "0" "$?"
check "without a token, nothing is linked" "no" "$(exists "$(agent no-token)")"
check "without a token, the variable to set is named" "yes" \
    "$(grep -q OLLAMA_GATEWAY_TOKEN "$fix/no-token.log" && echo yes || echo no)"

new_machine shell-only
in_machine shell-only env OLLAMA_GATEWAY_TOKEN=lamp-oil \
    bash "$repo/setup.sh" --headless ollama_proxy >"$fix/shell-only.log" 2>&1
check "a token only this terminal has does not count" "no" "$(exists "$(agent shell-only)")"

new_machine no-caddyfile
printf 'export OLLAMA_GATEWAY_TOKEN=lamp-oil\n' > "$fix/no-caddyfile/df/bash_includes/env.bash"
rm "$fix/no-caddyfile/home/.config/caddy/ollama-gateway.Caddyfile"
run_section no-caddyfile
check "without the Caddyfile, nothing is linked" "no" "$(exists "$(agent no-caddyfile)")"
check "without the Caddyfile, the missing file is named" "yes" \
    "$(grep -q ollama-gateway.Caddyfile "$fix/no-caddyfile.log" && echo yes || echo no)"

new_machine silent
printf 'export OLLAMA_GATEWAY_TOKEN=lamp-oil\n' > "$fix/silent/df/bash_includes/env.bash"
touch "$fix/silent/silent"
run_section silent
check "a proxy that never answers fails the section" "1" "$?"
check "a proxy that never answers is unloaded and unlinked" "no no" \
    "$(exists "$fix/silent/loaded") $(exists "$(agent silent)")"

new_machine refused
printf 'export OLLAMA_GATEWAY_TOKEN=lamp-oil\n' > "$fix/refused/df/bash_includes/env.bash"
touch "$fix/refused/refuse"
run_section refused
check "a refused load fails the section" "1" "$?"
check "a refused load leaves no link behind" "no" "$(exists "$(agent refused)")"

new_machine taken
printf 'export OLLAMA_GATEWAY_TOKEN=lamp-oil\n' > "$fix/taken/df/bash_includes/env.bash"
mkdir -p "$fix/taken/home/Library/LaunchAgents"
printf 'mine\n' > "$(agent taken)"
run_section taken
check "a real file in the way fails the section" "1" "$?"
check "a real file in the way is kept" "mine" "$(cat "$(agent taken)")"

if [ "$fails" -gt 0 ]; then
    printf '%s test(s) failed\n' "$fails"
    exit 1
fi
