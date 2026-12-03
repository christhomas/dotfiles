#!/bin/sh
# Checks global:agents:score against fixed accounts: the account furthest behind its
# pace should go first. Then global:agents:pick and global:agents:override, which next
# uses: an --override account always goes first (with --flexible, only while it is
# usable), and stays until --remove-override. Run it with `chore global:agents:test`; it needs $CHORE_EXE.
now=$(date +%s)
fixture=$(jq -n --argjson now "$now" '{claude: {
  personal: {name: "claude-personal", config_dir: "p", email: null,
    five_hour: {used_percentage: 9, remaining_percentage: 91, reset_at: ($now + 6500)},
    seven_day: {used_percentage: 92, remaining_percentage: 8, reset_at: ($now + 85656)}},
  work: {name: "claude-work", config_dir: "w", email: null,
    five_hour: {used_percentage: 51, remaining_percentage: 49, reset_at: ($now + 7055)},
    seven_day: {used_percentage: 6, remaining_percentage: 94, reset_at: ($now + 593255)}}}}')
score() { "$CHORE_EXE" global:agents:score; }
pick() { score | "$CHORE_EXE" global:agents:pick PIN="$(jq -nc --arg o "$1" --arg f "${2:-false}" '
  if $o == "" then {} else {override: $o, flexible: ($f == "true")} end')"; }
fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got $2, want $3"; fail=1; fi; }

# 1. 2026-10-27 13:12: personal's 8% weekly with a day left is ahead of pace;
#    work's 49% five_hour refills in two hours. Work goes first.
check today "$(printf '%s' "$fixture" | score | jq -r '.[0].account')" claude-work

# 2. Quota about to expire unused goes first: 10% weekly left, an hour from reset.
check expiring "$(printf '%s' "$fixture" | jq --argjson now "$now" '
  .claude.personal.seven_day = {used_percentage: 90, remaining_percentage: 10, reset_at: ($now + 3600)}' |
  score | jq -r '.[0].account')" claude-personal

# 3. A five_hour window spent ahead of pace holds an account back even with weekly to spare.
check five_hour "$(printf '%s' "$fixture" | jq --argjson now "$now" '
  .claude.work.five_hour = {used_percentage: 85, remaining_percentage: 15, reset_at: ($now + 16000)}' |
  score | jq -r '.[0].account')" claude-personal

# 4. No reserve: a low but usable account carries no warning.
check no-reserve "$(printf '%s' "$fixture" | score | jq -r '[.[] | select(has("reserve"))] | length'):$(printf '%s' "$fixture" | score | jq -r '.[] | select(.account == "claude-personal") | .warning')" "0:no warning"

# 5. No override: the fair pick, and no override field.
check no-override "$(printf '%s' "$fixture" | pick '' | jq -r '[.account, .override // "-", .warning] | join(" | ")')" \
  "claude-work | - | no warning"

# 6. --override: the named account is taken over the fair pick.
check override "$(printf '%s' "$fixture" | pick claude-personal | jq -r '[.account, .override, .fair_pick // "-", .warning] | join(" | ")')" \
  "claude-personal | true | - | no warning"

# 7. The pin is strict: an override with no quota left is still taken, and its warning
#    says until when.
check override-spent "$(printf '%s' "$fixture" | jq --argjson now "$now" '
  .claude.personal.seven_day = {used_percentage: 100, remaining_percentage: 0, reset_at: ($now + 3600)}' |
  pick claude-personal | jq -r '.account + " | " + .warning')" \
  "claude-personal | out of quota until its reset"

# 8. --flexible: an override with no quota left is not used, and the warning says why.
check override-flexible "$(printf '%s' "$fixture" | jq --argjson now "$now" '
  .claude.personal.seven_day = {used_percentage: 100, remaining_percentage: 0, reset_at: ($now + 3600)}' |
  pick claude-personal true | jq -r '.account + " | " + .warning')" \
  "claude-work | override claude-personal not used: out of quota until its reset"

# 9. An override naming no account falls back the same way.
check override-unknown "$(printf '%s' "$fixture" | pick claude-nope | jq -r '.account + " | " + .warning')" \
  "claude-work | override claude-nope not used: no such account"

# 10-15. global:agents:override: --override is saved, strict unless --flexible, so a
#        later call without it still gets it, until --remove-override; an account that
#        does not exist is not saved; a file from before --flexible reads as strict.
dir=$(mktemp -d) || exit 1
trap 'rm -rf "$dir"' EXIT
override() { score | "$CHORE_EXE" global:agents:override OVERRIDE_FILE="$dir/override.json" "$@"; }
check override-saved "$(printf '%s' "$fixture" | override OVERRIDE=claude-personal):$(printf '%s' "$fixture" | override)" \
  '{"override":"claude-personal","flexible":false}:{"override":"claude-personal","flexible":false}'
check override-saved-flexible "$(printf '%s' "$fixture" | override OVERRIDE=claude-personal FLEXIBLE=true >/dev/null
  printf '%s' "$fixture" | override)" '{"override":"claude-personal","flexible":true}'
check override-removed "$(printf '%s' "$fixture" | override REMOVE_OVERRIDE=true):$(printf '%s' "$fixture" | override)" "{}:{}"
check override-refused "$(printf '%s' "$fixture" | override OVERRIDE=claude-nope 2>/dev/null; echo "exit $?"):$(printf '%s' "$fixture" | override)" \
  "exit 1:{}"
check flexible-alone "$(printf '%s' "$fixture" | override FLEXIBLE=true 2>/dev/null; echo "exit $?")" "exit 1"
check override-old-file "$(printf '{"override": "claude-work"}' > "$dir/override.json"
  printf '%s' "$fixture" | override)" '{"override":"claude-work","flexible":false}'

# 16-21. OpenCode pays from a balance: it is usable while there is money, listed after the
#        accounts with windows, and taken by next only when asked for.
paid=$(printf '%s' "$fixture" | jq '.opencode.openrouter = {name: "opencode-openrouter", config_dir: "o", email: null,
  usd: {balance: 12.5, today: 0, week: 0.01}}')
spent=$(printf '%s' "$paid" | jq 'del(.claude.work) | .claude.personal.seven_day.remaining_percentage = 0')
check money-last "$(printf '%s' "$paid" | score | jq -r '.[-1] | [.account, .usable, .usd.balance, .score // "-", .warning] | join(" | ")')" \
  "opencode-openrouter | true | 12.5 | - | no warning"
check money-gone "$(printf '%s' "$paid" | jq '.opencode.openrouter.usd.balance = 0' | score |
  jq -r '.[] | select(.type == "opencode") | [.usable, .warning] | join(" | ")')" "false | no money left"
check money-not-unasked "$(printf '%s' "$spent" | pick '' | jq -r '.account // .warning')" \
  "every account is out of quota; claude-personal is back: out of quota until its reset"
check money-by-type "$(printf '%s' "$paid" | score | "$CHORE_EXE" global:agents:pick WANT=opencode | jq -r .account)" opencode-openrouter
check money-by-override "$(printf '%s' "$spent" | pick opencode-openrouter | jq -r .account)" opencode-openrouter
check money-type-gone "$(printf '%s' "$paid" | jq '.opencode.openrouter.usd.balance = 0' | score |
  "$CHORE_EXE" global:agents:pick WANT=opencode | jq -r .warning)" "no money left"

# 22-25. opencode-usage, with a curl that answers from here: the balance, a key limit under
#        it, a machine without that login, and a refused request. The key stays out of the output.
mkdir "$dir/bin"
cat > "$dir/bin/curl" <<'FAKE'
#!/bin/sh
grep -q 'Bearer test-key' || exit 9
while [ $# -gt 0 ]; do
  case "$1" in -o) out=$2; shift ;; http*) url=$1 ;; esac
  shift
done
case "$url" in
  */credits) printf '%s' "${FAKE_CREDITS:-"{}"}" > "$out" ;;
  *) printf '%s' "${FAKE_KEY:-"{}"}" > "$out" ;;
esac
printf '%s' "${FAKE_STATUS:-200}"
FAKE
chmod +x "$dir/bin/curl"
export FAKE_CREDITS='{"data": {"total_credits": 50, "total_usage": 37.504}}'
opencode() {  # <case> <auth.json>: its own directory, because answers are cached for each
  mkdir "$dir/$1" && printf '%s' "$2" > "$dir/$1/auth.json"
  PATH="$dir/bin:$PATH" "$CHORE_EXE" global:agents:opencode-usage "$dir/$1" 2>/dev/null
}
login='{"openrouter": {"type": "api", "key": "test-key"}}'
check opencode-balance "$(FAKE_KEY='{"data": {"usage_daily": 0.123, "usage_weekly": 3.2, "limit_remaining": null}}' opencode balance "$login" | jq -c .usd)" \
  '{"balance":12.5,"today":0.12,"week":3.2}'
check opencode-key-limit "$(FAKE_KEY='{"data": {"limit_remaining": 2.5}}' opencode limit "$login" | jq -c .usd)" '{"balance":2.5}'
check opencode-other-login "$(opencode other '{"requesty": {"key": "x"}}' | jq -r '.error.message | sub(" in .*"; "")')" "no OpenRouter login"
check opencode-refused "$(FAKE_STATUS=401 opencode refused "$login" | jq -r '[.error.message, (tostring | test("test-key"))] | join(" | ")')" \
  "usage request failed: HTTP 401 | false"

# 26-28. The whole way, in a config of its own with one OpenCode profile: limit shows the dollars,
#        says since when they are old after a refused request, and leaves out a machine without a login.
mkdir -p "$dir/config/chore" && cp -r "$(dirname "$0")" "$dir/config/chore/global.d"
whole() {  # <case> <auth.json>: its own login and last good answers
  mkdir -p "$dir/$1"; [ -z "$2" ] || printf '%s' "$2" > "$dir/$1/auth.json"
  jq -n --arg d "$dir/$1" '{o: {type: "opencode", directory: $d}}' > "$dir/config/chore/agent-profiles.json"
  PATH="$dir/bin:$PATH" MISE_CONFIG_DIR="${MISE_CONFIG_DIR:-$HOME/.config/mise}" XDG_CONFIG_HOME="$dir/config" XDG_CACHE_HOME="$dir/$1/cache" \
    "$CHORE_EXE" global:agents:limit 2>/dev/null
}
check limit-dollars "$(FAKE_KEY='{"data": {"usage_daily": 0}}' whole whole "$login" | jq -c .)" '{"opencode-o":{"usd":{"balance":12.5,"today":0}}}'
mkdir -p "$dir/old/cache/chore" && printf '{"opencode": {"o": {"name": "opencode-o", "usd": {"balance": 9}, "checked_at": 1}}}' > "$dir/old/cache/chore/agents-last-good.json"
check limit-old "$(FAKE_STATUS=500 whole old "$login" | jq -c .)" '{"opencode-o":{"usd":{"balance":9},"stale_since":1}}'
check limit-no-login "$(whole none '' | jq -c .)" '{}'
exit $fail
