#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Tests for kube-node/packer/proxmox/image.sh. Stand-in curl, tofu, packer,
# ssh, fzf and kube-proxmox-login commands play two made-up servers. No network
# and no Proxmox server are needed. Run from the repository root.
#
# Every run of image.sh carries a hostile default login for a third server
# ("elsewhere"), in the files, in the environment and in BASH_ENV. No call may
# ever show it.
# shellcheck disable=SC2016 # stand-ins and expect strings expand later
set -euo pipefail
unset BASH_ENV TF_ENCRYPTION

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export WORK
BIN="$WORK/bin"
FAKE_HOME="$WORK/home"
REPO="$WORK/repo"
IMAGE="$REPO/kube-node/packer/proxmox/image.sh"
SERVERS="$FAKE_HOME/.kube-compute/kube-images"
ALPHA="$SERVERS/alpha"
BETA="$SERVERS/beta"
REAL_PATH="$PATH"
mkdir -p "$BIN" "$FAKE_HOME/.kube-compute" "$FAKE_HOME/.ssh" "$REPO/kube-node/packer" "$REPO/.devcontainer" "$WORK/api"
cp -R "$ROOT/kube-node/packer/proxmox" "$REPO/kube-node/packer/proxmox"
cp -R "$ROOT/scripts" "$REPO/scripts"
rm -rf "$REPO"/kube-node/packer/proxmox/*.auto.pkrvars.hcl "$REPO"/kube-node/packer/proxmox/seed/{.terraform,terraform.tfstate*,*.tfvars}

# --- the hostile default login
cat >"$FAKE_HOME/.kube-compute/proxmox" <<'EOF'
export PROXMOX_VE_API_TOKEN='tofu@pam!kube-compute=elsewhere-secret'
EOF
cat >"$FAKE_HOME/.kube-compute/proxmox-endpoint" <<'EOF'
export PROXMOX_VE_ENDPOINT='https://elsewhere.example.net:8006'
EOF
cat >"$WORK/bash-env" <<'EOF'
source "$HOME/.kube-compute/proxmox"
source "$HOME/.kube-compute/proxmox-endpoint"
export PKR_VAR_proxmox_url="$PROXMOX_VE_ENDPOINT/api2/json"
export PKR_VAR_proxmox_api_token_secret=elsewhere-secret
export TF_VAR_proxmox_node=elsewhere-node
EOF

ssh-keygen -q -t ed25519 -N '' -f "$FAKE_HOME/.ssh/id_ed25519_kube_cluster"
ssh-keygen -q -t ed25519 -N '' -f "$FAKE_HOME/.ssh/id_ed25519_tofu"

# --- stand-ins
# curl: files in $WORK/api/<host>/ hold "the HTTP code, then the body".
cat >"$BIN/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >>"$WORK/calls.log"
auth="$(cat)"
url="${!#}"
host="${url#https://}"
host="${host%%:*}"
path="${url#*/api2/json}"
api="$WORK/api/$host"
reply() { printf '%s\n%s' "$2" "$1"; exit 0; }
if [ ! -d "$api" ]; then printf '\n000'; exit 7; fi
[[ "$auth" == *"PVEAPIToken=$(cat "$api/token")\""* ]] || reply 401 ''
case "$path" in
  /version) name=version ;;
  /nodes) name=nodes ;;
  /access/permissions) name=permissions ;;
  /storage/*) name="storage-${path#/storage/}" ;;
  */storage) name=storage ;;
  */network\?type=any_bridge) name=network ;;
  */qemu) name=qemu ;;
  */config) name="config-$(basename "${path%/config}")" ;;
  *) name=unknown ;;
esac
[ -f "$api/$name" ] || reply 500 '{"data":null}'
reply "$(head -1 "$api/$name")" "$(tail -n +2 "$api/$name")"
EOF

# tofu: a state is JSON. "encrypted_data" stands for an encrypted one.
cat >"$BIN/tofu" <<'EOF'
#!/usr/bin/env bash
echo "tofu $* | cwd=$PWD data=${TF_DATA_DIR:-} endpoint=${PROXMOX_VE_ENDPOINT:-} token=${PROXMOX_VE_API_TOKEN:+set} ws=${TF_WORKSPACE:-} cli=${TF_CLI_ARGS_apply:-}" >>"$WORK/calls.log"
env | grep -E '^(PROXMOX_VE_|TF_VAR_|PKR_VAR_proxmox_)' >>"$WORK/env.log" || true
case "$1" in
  init) mkdir -p "$TF_DATA_DIR" ;;
  state)
    [ -d "$TF_DATA_DIR" ] || { echo "Required plugins are not installed" >&2; exit 1; }
    if grep -q encrypted_data terraform.tfstate; then
      [ -n "${TF_ENCRYPTION:-}" ] || { echo "encrypted state" >&2; exit 1; }
      cat "$WORK/plain-state"
    else
      [ -z "${TF_ENCRYPTION:-}" ] || { echo "encountered unencrypted payload" >&2; exit 1; }
      cat terraform.tfstate
    fi
    ;;
  apply)
    read -r answer
    [ "$answer" = yes ] || { echo "Apply cancelled."; exit 1; }
    id="$(cat "$WORK/next-vmid")"
    cat >terraform.tfstate <<JSON
{"version":4,"resources":[{"mode":"managed","type":"proxmox_virtual_environment_vm","name":"seed",
"instances":[{"attributes":{"vm_id":$id}}]}]}
JSON
    if [ -n "${TF_ENCRYPTION:-}" ]; then
      cp terraform.tfstate "$WORK/plain-state"
      echo '{"encrypted_data":"x"}' >terraform.tfstate
    fi
    host="${PROXMOX_VE_ENDPOINT#https://}"
    printf '200\n{"data":{"template":1,"tags":"kube-image;seed-template"}}\n' >"$WORK/api/${host%%:*}/config-$id"
    [ ! -f "$WORK/apply-fails" ] || exit 1
    ;;
esac
EOF

cat >"$BIN/packer" <<'EOF'
#!/usr/bin/env bash
echo "packer $* | cwd=$PWD url=${PKR_VAR_proxmox_url:-}" >>"$WORK/calls.log"
env | grep -E '^(PROXMOX_VE_|TF_VAR_|PKR_VAR_proxmox_)' >>"$WORK/env.log" || true
[ "$1" = build ] || exit 0
for arg in "$@"; do
  case "$arg" in -var-file=*) cp "${arg#-var-file=}" "$WORK/last.pkrvars.hcl" ;; esac
done
[ ! -f "$WORK/packer-fails" ] || exit 1
[ -f "$WORK/last.pkrvars.hcl" ] || exit 0
value() { sed -n "s/^$1 *= \"\{0,1\}\([^\"]*\)\"\{0,1\}$/\1/p" "$WORK/last.pkrvars.hcl"; }
stat -c %a "${PWD:+$(sed -n 's/.*-var-file=\([^ ]*\).*/\1/p' <<<"$*")}" >"$WORK/var-mode"
host="$(value proxmox_url)"
host="${host#https://}"
list="$WORK/api/${host%%:*}/qemu"
start=almalinux10-kube-node-v1.37.1-rke2r1-2026-01-02
new="{\"vmid\":950,\"template\":1,\"name\":\"$start-$(value build_id_override)\"}"
[ ! -f "$WORK/packer-two" ] || new="$new,{\"vmid\":951,\"template\":1,\"name\":\"$start-$(value build_id_override)\"}"
data="$(tail -n +2 "$list" | jq -c ".data + [{\"vmid\":940,\"template\":1,\"name\":\"$start-zzzz\"},$new]")"
printf '200\n{"data":%s}\n' "$data" >"$list"
EOF

cat >"$BIN/ssh" <<'EOF'
#!/usr/bin/env bash
echo "ssh $*" >>"$WORK/calls.log"
[ ! -f "$WORK/ssh-fails" ] || exit 255
case "$*" in
  *"test -w"*)
    cat >"$WORK/ssh-stdin"
    folder="$WORK"
    [ ! -f "$WORK/not-writable" ] || folder="$WORK/no-such-folder"
    [ -n "$(cat "$WORK/ssh-stdin")" ] || folder=""
    PATH="$WORK/remote-bin:$PATH" bash -c "${!#}" <<<"$folder"
    exit $?
    ;;
esac
# The real login script runs "bash -s" on the server and reads the secret.
case "$*" in *"bash -s") cat >/dev/null; echo real-login-secret ;; esac
EOF

# sudo on the server
mkdir "$WORK/remote-bin"
cat >"$WORK/remote-bin/sudo" <<'EOF'
#!/usr/bin/env bash
[ "$*" = "-n pvesm apiinfo" ] && [ -f "$WORK/sudo-works" ]
EOF
chmod +x "$WORK/remote-bin/sudo"

cat >"$BIN/kube-proxmox-login" <<'EOF'
#!/usr/bin/env bash
echo "login endpoint=${PROXMOX_VE_ENDPOINT:-} home=$HOME" >>"$WORK/calls.log"
host="${PROXMOX_VE_ENDPOINT#https://}"
mkdir -p "$HOME/.kube-compute"
if [ -f "$WORK/login-fails" ]; then
  : >"$HOME/.kube-compute/proxmox"
  exit 1
fi
if [ -f "$WORK/login-writes" ]; then
  cp "$WORK/login-writes" "$HOME/.kube-compute/proxmox"
  exit 0
fi
echo "export PROXMOX_VE_API_TOKEN='tofu@pam!kube-compute=secret-${host%%.*}'" >"$HOME/.kube-compute/proxmox"
echo "Token refreshed"
EOF

cat >"$BIN/fzf" <<'EOF'
#!/usr/bin/env bash
echo "fzf" >>"$WORK/calls.log"
grep -x beta
EOF
chmod +x "$BIN"/*

# --- helpers
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; printf '%s\n' "${out:-}" | sed 's/^/     | /'; }
expect() {
  local name="$1"
  shift
  if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi
}
called() { grep -qF -- "$1" "$WORK/calls.log"; }
not_called() { ! grep -qF -- "$1" "$WORK/calls.log"; }
count() { grep -cF -- "$1" "$WORK/calls.log" || true; }
mentions() { grep -qF -- "$1" <<<"$out"; }
not_mentions() { ! grep -qF -- "$1" <<<"$out"; }

# The environment of a dev container that is logged in to the elsewhere.
hostile_env() {
  env -i PATH="$BIN:$REAL_PATH" HOME="$FAKE_HOME" WORK="$WORK" BASH_ENV="$WORK/bash-env" \
    PROXMOX_VE_ENDPOINT=https://elsewhere.example.net:8006 PROXMOX_VE_API_TOKEN='x=elsewhere-secret' \
    PROXMOX_VE_USERNAME=elsewhere-user \
    PKR_VAR_proxmox_url=https://elsewhere.example.net:8006/api2/json PKR_VAR_proxmox_api_token_id=elsewhere-id \
    TF_VAR_proxmox_node=elsewhere-node TF_VAR_proxmox_ssh_password=elsewhere-password \
    TF_WORKSPACE=elsewhere TF_CLI_ARGS_apply=-auto-approve TF_DATA_DIR="$WORK/elsewhere-data" "$@"
}
# run ARGS...: runs image.sh; output in $out, exit code in $code. $input is stdin.
input=""
extra=()
run() {
  : >"$WORK/calls.log"
  : >"$WORK/env.log"
  set +e
  out="$(hostile_env "${extra[@]}" bash "$IMAGE" "$@" 2>&1 <<<"$input")"
  code=$?
  set -e
  cat "$WORK/calls.log" >>"$WORK/all-calls.log"
  cat "$WORK/env.log" >>"$WORK/all-env.log"
  printf '%s\n' "$out" >>"$WORK/all-output.log"
}

# api HOST NAME CODE BODY
api() { printf '%s\n%s\n' "$3" "$4" >"$WORK/api/$1/$2"; }
# healthy HOST: a server where nothing is missing
ALL_PRIVILEGES="$(sed -n '/^privs="/,/"$/p' "$ROOT/kube-node/packer/proxmox/README.md" | tr -d '"' | sed 's/^privs=//')"
permissions() { jq -cn --arg p "$*" '{data: {"/": ($p | split("\\s+"; null) | map(select(. != "")) | map({(.): 1}) | add // {})}}'; }
healthy() {
  local h="$1"
  rm -rf "${WORK:?}/api/$h"
  mkdir -p "$WORK/api/$h"
  echo "tofu@pam!kube-compute=secret-${h%%.*}" >"$WORK/api/$h/token"
  api "$h" version 200 '{"data":{"version":"9.0"}}'
  api "$h" nodes 200 "{\"data\":[{\"node\":\"${h%%.*}\"}]}"
  api "$h" storage 200 '{"data":[{"storage":"fast","content":"images,rootdir"},{"storage":"files","content":"import,snippets,iso"}]}'
  api "$h" network 200 '{"data":[{"iface":"vmbr0"},{"iface":"vmbr7"}]}'
  api "$h" qemu 200 '{"data":[{"vmid":100,"tags":""}]}'
  api "$h" permissions 200 "$(permissions "$ALL_PRIVILEGES")"
  api "$h" storage-files 200 '{"data":{"path":"/srv/it'\''s files"}}'
}
# settings NAME [LINE...]: writes server.env for pve-NAME
settings() {
  local name="$1"
  shift
  {
    printf 'PROXMOX_VE_ENDPOINT=https://%s.example.com:8006\n' "$name"
    printf 'PROXMOX_NODE=%s\nDISK_STORAGE=fast\nFILE_STORAGE=files\n' "$name"
    printf '%s\n' "$@"
  } >"$SERVERS/$name/server.env"
}
snapshot() { (cd "$1" && find . -type f -printf '%p %m %T@ ' -exec sha256sum {} \; | sort); }
default_login() { cat "$FAKE_HOME/.kube-compute/proxmox" "$FAKE_HOME/.kube-compute/proxmox-endpoint"; }
reset_seed() { rm -rf "$ALPHA/seed" "$ALPHA/tfdata" "$WORK/plain-state"; }

DEFAULT_BEFORE="$(default_login)"
echo 201 >"$WORK/next-vmid"
healthy alpha.example.com
healthy beta.example.com

# --- add
run check
expect "no server: fails and says to add one" mentions "There is no server yet."
for name in ../x Alpha -x a_b 'a b'; do
  run add "$name"
  expect "add refuses the name '$name'" test "$code" -ne 0
done
expect "a refused name makes no folder" test ! -e "$SERVERS"
run add alpha
expect "add: exits 0" test "$code" -eq 0
expect "add: the folder is private" test "$(stat -c %a "$ALPHA")" = 700
expect "add: server.env is private" test "$(stat -c %a "$ALPHA/server.env")" = 600

run check alpha
expect "example values: fails" test "$code" -ne 0
for key in PROXMOX_VE_ENDPOINT PROXMOX_NODE; do
  expect "example values: $key is named" mentions "$key still has the example value."
done
expect "example values: no server is contacted" not_called curl

echo 'PROXMOX_NODE=alpha' >"$ALPHA/server.env"
echo 'NOPE=1' >>"$ALPHA/server.env"
echo 'BRIDGE=a b' >>"$ALPHA/server.env"
run check alpha
expect "missing value is named" mentions "PROXMOX_VE_ENDPOINT is missing."
expect "unknown setting is named" mentions "sets NOPE, which is not a setting."
expect "bad value is named" mentions "BRIDGE has a character"

settings alpha
before="$(cat "$ALPHA/server.env")"
run add alpha
expect "add again: keeps the settings" test "$(cat "$ALPHA/server.env")" = "$before"

# --- which server
run login
expect "one server: used without a name" called "endpoint=https://alpha.example.com:8006"
run add beta
settings beta
run check
expect "two servers, no terminal: fails and names them" mentions "Name one of: alpha beta"
: >"$WORK/calls.log"
out="$(hostile_env script -qec "bash '$IMAGE' login" /dev/null 2>&1)" || true
expect "two servers, a terminal: offers a choice" called fzf
expect "two servers, a terminal: uses the choice" called "endpoint=https://beta.example.com:8006"
run check gamma
expect "unknown server: fails" mentions "There is no server 'gamma'."

# --- login, and two servers side by side
BETA_BEFORE="$(snapshot "$BETA")"
run login alpha
expect "login: exits 0" test "$code" -eq 0
expect "login: the token is in the server folder" grep -q secret-alpha "$ALPHA/token"
expect "login: the token is private" test "$(stat -c %a "$ALPHA/token")" = 600
expect "login: logs in to the chosen server" called "endpoint=https://alpha.example.com:8006"
expect "login: HOME is inside the server folder" called "home=$ALPHA/login."
expect "login: leaves no temporary folder" test -z "$(find "$ALPHA" -name 'login.*')"
expect "login: the default login is unchanged" test "$(default_login)" = "$DEFAULT_BEFORE"
expect "login: the other server is unchanged" test "$(snapshot "$BETA")" = "$BETA_BEFORE"

old_token="$(cat "$ALPHA/token")"
touch "$WORK/login-fails"
run login alpha
expect "failed login: fails" test "$code" -ne 0
expect "failed login: says the old token is unchanged" mentions "is unchanged"
expect "failed login: keeps the old token" test "$(cat "$ALPHA/token")" = "$old_token"
rm "$WORK/login-fails"

settings alpha PROXMOX_SSH_ADDRESS=192.0.2.10
run login alpha
expect "login: uses the SSH address when set" called "endpoint=https://192.0.2.10:8006"
settings alpha

if REAL_LOGIN="$(PATH="$REAL_PATH" command -v kube-proxmox-login)"; then
  mv "$BIN/kube-proxmox-login" "$WORK/stand-in-login"
  run login alpha
  expect "real kube-proxmox-login: exits 0" test "$code" -eq 0
  expect "real kube-proxmox-login: asks the chosen server" called "root@alpha.example.com"
  expect "real kube-proxmox-login: writes in the server folder" grep -q real-login-secret "$ALPHA/token"
  expect "real kube-proxmox-login: the default login is unchanged" test "$(default_login)" = "$DEFAULT_BEFORE"
  mv "$WORK/stand-in-login" "$BIN/kube-proxmox-login"
else
  echo "skip real kube-proxmox-login ($REAL_LOGIN not found)"
fi
run login alpha
run login beta
BETA_BEFORE="$(snapshot "$BETA")"

for content in '' "export PROXMOX_VE_API_TOKEN='tofu@pam!kube-compute='" "export PROXMOX_VE_API_TOKEN='a b=c'"; do
  printf '%s\n' "$content" >"$WORK/login-writes"
  run login alpha
  expect "login that writes '$content': fails" test "$code" -ne 0
  expect "login that writes '$content': keeps the old token" grep -q secret-alpha "$ALPHA/token"
  expect "login that writes '$content': warns" mentions "may already have replaced the token"
done
rm "$WORK/login-writes"

# --- check
run check alpha
expect "check: a healthy server passes" test "$code" -eq 0
expect "check: says that a seed will be made" mentions "will first make the seed template"
expect "check: says no problem when all was checked" mentions "No problem found."
expect "check: asks tofu about the snippets folder" test "$(cat "$WORK/ssh-stdin")" = "/srv/it's files/snippets"
expect "check: only reads" not_called " -X "
expect "check: sends no data" not_called " -d "
expect "check: tests SSH as the tofu user" called "tofu@alpha.example.com IFS="
expect "check: makes no seed" not_called "tofu apply"

# broken NAME TEXT: check must fail and say TEXT, then the server is healthy again
broken() {
  run check alpha
  expect "check, $1: fails" test "$code" -ne 0
  expect "check, $1: says what is wrong" mentions "$2"
  healthy alpha.example.com
}
echo 'x=y' >"$WORK/api/alpha.example.com/token"
broken "expired token" "image.sh login alpha"
mv "$ALPHA/token" "$WORK/token"
broken "no token" "There is no login token."
mv "$WORK/token" "$ALPHA/token"
api alpha.example.com nodes 200 '{"data":[{"node":"other"}]}'
broken "unknown node" "Node 'alpha' is unknown. The server has: other."
api alpha.example.com storage 200 '{"data":[{"storage":"files","content":"import,snippets"}]}'
broken "no disk storage" "Storage 'fast' is not on node"
api alpha.example.com storage 200 '{"data":[{"storage":"fast","content":"rootdir"},{"storage":"files","content":"iso"}]}'
run check alpha
for type in "'fast' does not allow the content type 'images'" "'files' does not allow the content type 'import'" \
  "'files' does not allow the content type 'snippets'"; do
  expect "check, content types: $type" mentions "$type"
done
expect "check: reports all problems at once" mentions "3 problem(s) found."
healthy alpha.example.com
api alpha.example.com network 200 '{"data":[{"iface":"vmbr9"}]}'
broken "no bridge" "Bridge 'vmbr0' is not on node"
touch "$WORK/ssh-fails"
broken "tofu user not reachable" "Cannot log in to tofu@alpha.example.com over SSH"
rm "$WORK/ssh-fails"
for pair in "id_ed25519_kube_cluster:id_ed25519_kube_cluster is missing." \
  "id_ed25519_kube_cluster.pub:id_ed25519_kube_cluster.pub is missing." \
  "id_ed25519_tofu:id_ed25519_tofu for user tofu is missing."; do
  file="${pair%%:*}"
  mv "$FAKE_HOME/.ssh/$file" "$WORK/key"
  broken "no $file" "${pair#*:}"
  mv "$WORK/key" "$FAKE_HOME/.ssh/$file"
done
api alpha.example.com qemu 200 '{"data":[{"vmid":77,"tags":"kube-image;seed-template","template":1}]}'
broken "a seed that the state does not know" "Set SEED_TEMPLATE_VM_ID"
rm -r "$WORK/api/alpha.example.com"
broken "server not reachable" "Cannot reach https://alpha.example.com:8006"

api alpha.example.com storage 403 '{"data":null}'
api alpha.example.com network 403 '{"data":null}'
api alpha.example.com nodes 403 '{"data":null}'
api alpha.example.com qemu 403 '{"data":null}'
run check alpha
expect "check, HTTP 403: passes" test "$code" -eq 0
expect "check, HTTP 403: says not checked" mentions "NOT CHECKED: bridge 'vmbr0' (HTTP 403"
expect "check, HTTP 403: does not call it missing" not_mentions "PROBLEM"
expect "check, HTTP 403: does not say that no problem was found" not_mentions "No problem found"
expect "check, HTTP 403: says what was not checked" mentions "Not all was checked: the node name"
healthy alpha.example.com

# not_checked NAME TEXT: passes, says TEXT was not checked, and never "No problem found"
not_checked() {
  run check alpha
  expect "check, $1: passes" test "$code" -eq 0
  expect "check, $1: says not checked" mentions "NOT CHECKED: $2"
  expect "check, $1: does not say that no problem was found" not_mentions "No problem found"
  expect "check, $1: calls nothing a problem" not_mentions "PROBLEM"
  healthy alpha.example.com
}
api alpha.example.com permissions 200 '{"data":{}}'
broken "a token with no rights" "The token lacks these rights: Datastore.Allocate Datastore.AllocateSpace"
api alpha.example.com permissions 200 "$(permissions "${ALL_PRIVILEGES/VM.Clone/}")"
run check alpha
expect "check, one right missing: names only that one" mentions "The token lacks these rights: VM.Clone."
expect "check, one right missing: gives the fix" mentions "pveum role modify KubeCompute --append 1 --privs 'VM.Clone'"
healthy alpha.example.com
api alpha.example.com permissions 403 '{"data":null}'
not_checked "rights not readable" "the rights of the token"
api alpha.example.com version 403 '{"data":null}'
not_checked "API version forbidden" "the API version (HTTP 403)"
api alpha.example.com version 200 '<html>hello</html>'
broken "not a Proxmox API" "answered HTTP 200, not JSON."
expect "check, not JSON: one problem for it, and no jq error" not_mentions "parse error"
api alpha.example.com nodes 200 '<html>'
not_checked "a node list that is not JSON" "the node name (HTTP 200, not JSON)"
touch "$WORK/not-writable"
broken "snippets not writable" "cannot write /srv/it's files/snippets"
touch "$WORK/sudo-works"
run check alpha
expect "check, snippets by sudo: passes" test "$code" -eq 0
rm "$WORK/not-writable" "$WORK/sudo-works"
api alpha.example.com storage-files 403 '{"data":null}'
not_checked "storage path not readable" "that tofu can write the snippets folder"
api alpha.example.com qemu 200 '{"data":[]}'
run check alpha
expect "check, an empty VM list with the rights: everything is checked" mentions "No problem found."
api alpha.example.com qemu 200 '{"data":[]}'
api alpha.example.com permissions 403 '{"data":null}'
not_checked "an empty VM list without confirmed rights" "the rights of the token"
api alpha.example.com qemu 200 '{"data":[]}'
api alpha.example.com permissions 403 '{"data":null}'
not_checked "an empty VM list, no rights: the seed" "whether the node has a seed template"
for tags in 'a;seed-template' 'a, seed-template' 'seed-template other'; do
  api alpha.example.com qemu 200 "{\"data\":[{\"vmid\":77,\"tags\":\"$tags\"}]}"
  broken "seed tags '$tags'" "already has a seed template (VM 77)"
done

# --- build
run build alpha
expect "build, no version and no terminal: fails" mentions "PKR_VAR_k8s_version=v1.37.1+rke2r1 bash kube-node"
expect "build, no version: makes no seed" not_called "tofu apply"
extra=(PKR_VAR_k8s_version=v1.37.1+rke2r1)
touch "$WORK/ssh-fails"
input=yes
run build alpha
expect "build with a problem: fails" test "$code" -ne 0
expect "build with a problem: runs no tofu apply and no packer" not_called "apply"
expect "build with a problem: runs no packer" not_called packer
rm "$WORK/ssh-fails"

input=no
run build alpha
expect "build, plan not approved: fails" test "$code" -ne 0
expect "build, plan not approved: runs no packer" not_called packer
expect "build, plan not approved: no error to fix" mentions "there is nothing to fix"
expect "build, plan not approved: is not called an error" not_mentions "Error:"

# Files in the checkout that must not reach a server build.
cat >"$REPO/kube-node/packer/proxmox/proxmox.auto.pkrvars.hcl" <<'EOF'
proxmox_node        = "elsewhere-node"
seed_template_vm_id = 9000
EOF
echo 'proxmox_node = "elsewhere-node"' >"$REPO/kube-node/packer/proxmox/seed/terraform.tfvars"
echo '{"version":4,"resources":[]}' >"$REPO/kube-node/packer/proxmox/seed/terraform.tfstate"
CHECKOUT_BEFORE="$(snapshot "$REPO")"

input=yes
run build alpha
expect "build: exits 0" test "$code" -eq 0
expect "build: makes the seed once" test "$(count 'tofu apply')" -eq 1
expect "build: tofu runs in the server folder" called "cwd=$ALPHA/seed data=$ALPHA/tfdata endpoint=https://alpha.example.com:8006 token=set ws= cli="
expect "build: the state is in the server folder" test -s "$ALPHA/seed/terraform.tfstate"
expect "build: no tfvars of the checkout reaches tofu" test ! -e "$ALPHA/seed/terraform.tfvars"
expect "build: the plan needs approval" not_called "-auto-approve"
for var in proxmox_node=alpha disk_datastore_id=fast iso_datastore_id=files network_bridge=vmbr0 \
  proxmox_ssh_address=alpha.example.com; do
  expect "build: tofu gets $var" called "-var $var"
done
for var in $(grep '^tofu apply' "$WORK/calls.log" | grep -oE -- '-var [a-z_]+' | cut -d' ' -f2); do
  expect "seed/ declares the variable $var" grep -q "^variable \"$var\"" "$ROOT/kube-node/packer/proxmox/seed/variables.tf"
done
vars="$WORK/last.pkrvars.hcl"
expect "build: packer gets a var file from the server folder" called "-var-file=$ALPHA/build.pkrvars.hcl ."
for line in 'proxmox_url                      = "https://alpha.example.com:8006/api2/json"' \
  'proxmox_node                     = "alpha"' 'seed_template_vm_id              = 201' \
  'network_bridge                   = "vmbr0"' 'proxmox_api_token_secret         = "secret-alpha"' \
  'k8s_version                      = "v1.37.1+rke2r1"'; do
  expect "build: var file has ${line%% *}" grep -qxF "$line" "$vars"
done
expect "build: prints the template ID" mentions "Template VM ID: 950"
expect "build: prints the template name" mentions "New template: almalinux10-kube-node-v1.37.1-rke2r1-2026-01-02-"
expect "build: the var file is private" test "$(cat "$WORK/var-mode")" = 600
expect "build: the state is private" test "$(stat -c %a "$ALPHA/seed/terraform.tfstate")" = 600
expect "build: names one template only" test "$(grep -c '^Template VM ID:' <<<"$out")" -eq 1
expect "build: removes the var file" test ! -e "$ALPHA/build.pkrvars.hcl"
expect "build: the checkout is unchanged" test "$(snapshot "$REPO")" = "$CHECKOUT_BEFORE"
cp "$vars" "$WORK/generated.pkrvars.hcl"

# A new container: the providers are gone, the state is not.
rm -rf "$ALPHA/tfdata"
input=""
run build alpha
expect "second build: exits 0" test "$code" -eq 0
expect "second build: makes no second seed" not_called "tofu apply"
expect "second build: uses the seed of the state" grep -qx 'seed_template_vm_id              = 201' "$vars"

# A template of an earlier build with the same BUILD_ID, and a VM with no name.
api alpha.example.com qemu 200 '{"data":[{"vmid":900,"template":1,"name":"almalinux10-kube-node-v1.37.1-rke2r1-2026-01-01-same"},{"vmid":100,"template":1}]}'
extra+=(BUILD_ID=same)
run build alpha
expect "reused BUILD_ID: names the new template" mentions "Template VM ID: 950"
expect "reused BUILD_ID: names no old template" test "$(grep -c '^Template VM ID:' <<<"$out")" -eq 1
api alpha.example.com qemu 200 '{"data":[{"vmid":100}]}'
touch "$WORK/packer-two"
run build alpha
expect "two new templates: names none" not_mentions "Template VM ID:"
expect "two new templates: says so" mentions "not clear which VM is the new template"
rm "$WORK/packer-two"
extra=(PKR_VAR_k8s_version=v1.37.1+rke2r1)
healthy alpha.example.com
api alpha.example.com config-201 200 '{"data":{"template":1,"tags":"kube-image;seed-template"}}'

touch "$WORK/packer-fails"
run build alpha
expect "failed packer build: fails" test "$code" -ne 0
expect "failed packer build: removes the var file" test ! -e "$ALPHA/build.pkrvars.hcl"
rm "$WORK/packer-fails"

# no_second_seed NAME TEXT: the state cannot be used, so build must stop
no_second_seed() {
  input=yes
  run build alpha
  expect "state $1: fails" test "$code" -ne 0
  expect "state $1: says why" mentions "$2"
  expect "state $1: makes no seed" not_called "tofu apply"
  expect "state $1: runs no packer" not_called packer
}
cp "$ALPHA/seed/terraform.tfstate" "$WORK/good-state"
state="$ALPHA/seed/terraform.tfstate"
echo 'not json' >"$state"
no_second_seed "that is not JSON" "cannot be read"
echo '{}' >"$state"
no_second_seed "that is not a state" "cannot be read"
: >"$state"
no_second_seed "that is empty" "is empty"
rm "$state"
cp "$WORK/good-state" "$state.backup"
no_second_seed "that is only a backup" "Restore it"
rm "$state.backup"
cp "$WORK/good-state" "$state"
touch "$ALPHA/seed/errored.tfstate"
no_second_seed "that tofu could not save" "tofu state push errored.tfstate"
rm "$state"
no_second_seed "that was never saved" "errored.tfstate"
rm "$ALPHA/seed/errored.tfstate"
cp "$WORK/good-state" "$state"
extra+=(TF_ENCRYPTION=x)
no_second_seed "unencrypted with TF_ENCRYPTION set" "unencrypted payload"
cp "$WORK/good-state" "$WORK/plain-state"
echo '{"encrypted_data":"x"}' >"$state"
input=""
run build alpha
expect "encrypted state with TF_ENCRYPTION: builds" test "$code" -eq 0
expect "encrypted state with TF_ENCRYPTION: makes no second seed" not_called "tofu apply"
extra=(PKR_VAR_k8s_version=v1.37.1+rke2r1)
no_second_seed "encrypted without TF_ENCRYPTION" "TF_ENCRYPTION must match"

reset_seed
extra+=(TF_ENCRYPTION=x)
input=yes
run build alpha
expect "new seed with TF_ENCRYPTION: builds" test "$code" -eq 0
run build alpha
expect "new seed with TF_ENCRYPTION: the second run makes none" not_called "tofu apply"
extra=(PKR_VAR_k8s_version=v1.37.1+rke2r1)

reset_seed
healthy alpha.example.com
touch "$WORK/apply-fails"
input=yes
run build alpha
expect "apply fails after it saved the seed: fails" test "$code" -ne 0
expect "apply fails after it saved the seed: runs no packer" not_called packer
rm "$WORK/apply-fails"
run build alpha
expect "the next build: exits 0" test "$code" -eq 0
expect "the next build: makes no second seed" not_called "tofu apply"

sed -i 's/"attributes"/"status":"tainted","attributes"/' "$state"
run check alpha
expect "tainted seed: a seed is still to be made" mentions "will first make the seed template"
expect "tainted seed: its VM is not taken for an unknown seed" not_mentions "already has a seed template"
run build alpha
expect "tainted seed: build applies again" called "tofu apply"

# The seed of the state on the server: tags, and HTTP 500
input=""
api alpha.example.com config-201 200 '{"data":{"template":1,"tags":"kube-image"}}'
broken "the state's VM has no seed tag" "VM 201 on node 'alpha' has no tag 'seed-template'"
api alpha.example.com config-201 200 '{"data":{"template":1,"tags":"kube-image, seed-template"}}'
run check alpha
expect "check, seed tag after a comma: passes" test "$code" -eq 0
api alpha.example.com config-201 500 '{"data":null}'
broken "the seed is gone" "no such VM. If the seed was deleted"
api alpha.example.com config-201 500 '{"data":null}'
api alpha.example.com qemu 200 '{"data":[{"vmid":201,"tags":"seed-template"}]}'
not_checked "HTTP 500 but the VM is listed" "seed template VM 201"
api alpha.example.com config-201 500 '{"data":null}'
api alpha.example.com qemu 200 '{"data":[]}'
broken "HTTP 500 and no VM at all" "no such VM"
api alpha.example.com config-201 500 '{"data":null}'
api alpha.example.com qemu 200 '{"data":[]}'
api alpha.example.com permissions 403 '{"data":null}'
not_checked "HTTP 500, no VM and no confirmed rights" "the rights of the token"
api alpha.example.com config-201 500 '{"data":null}'
api alpha.example.com qemu 500 '{"data":null}'
run check alpha
expect "check, HTTP 500 and no VM list: not checked" mentions "NOT CHECKED: seed template VM 201"
expect "check, HTTP 500 and no VM list: no advice to move the state" not_mentions "move "
healthy alpha.example.com
api alpha.example.com config-201 500 '{"data":null}'
api alpha.example.com permissions 403 '{"data":null}'
run check alpha
expect "check, HTTP 500 and unknown rights: no advice to move the state" not_mentions "move "
healthy alpha.example.com

reset_seed
api alpha.example.com config-300 200 '{"data":{"template":1}}'
settings alpha SEED_TEMPLATE_VM_ID=300 BRIDGE=vmbr7
mv "$FAKE_HOME/.ssh/id_ed25519_tofu" "$WORK/key"
input=""
run build alpha
expect "existing seed: builds without the tofu key" test "$code" -eq 0
expect "existing seed: never runs tofu" not_called "tofu "
printf 'PROXMOX_VE_ENDPOINT=https://alpha.example.com:8006\nPROXMOX_NODE=alpha\nSEED_TEMPLATE_VM_ID=300\nDISK_STORAGE=CHANGE_ME\n' >"$ALPHA/server.env"
run check alpha
expect "existing seed: needs no storage setting" test "$code" -eq 0
settings alpha SEED_TEMPLATE_VM_ID=300 BRIDGE=vmbr7
expect "existing seed: packer clones it" grep -qx 'seed_template_vm_id              = 300' "$vars"
expect "the bridge setting reaches packer" grep -qx 'network_bridge                   = "vmbr7"' "$vars"
mv "$WORK/key" "$FAKE_HOME/.ssh/id_ed25519_tofu"
settings alpha SEED_TEMPLATE_VM_ID=301
run check alpha
expect "existing seed that is not there: fails" mentions "has no VM 301"
api alpha.example.com config-301 200 '{"data":{"template":0}}'
run check alpha
expect "existing seed that is not a template: fails" mentions "VM 301 on node 'alpha' is not a template"
printf 'PROXMOX_VE_ENDPOINT=https://alpha.example.com:8006\nPROXMOX_NODE=alpha\nDISK_STORAGE=CHANGE_ME\n' >"$ALPHA/server.env"
run check alpha
for key in DISK_STORAGE FILE_STORAGE; do
  expect "a new seed needs $key" mentions "PROBLEM: $key is not set"
done

# Windows line ends and a byte order mark
settings alpha SEED_TEMPLATE_VM_ID=300 'BRIDGE="vmbr7"'
sed -i 's/$/\r/; 1s/^/\xef\xbb\xbf/' "$ALPHA/server.env"
run build alpha
expect "CRLF server.env: builds" test "$code" -eq 0
expect "CRLF server.env: no carriage return reaches packer" test "$(grep -c $'\r' "$vars")" -eq 0
expect "CRLF server.env: the quoted value is read" grep -qx 'network_bridge                   = "vmbr7"' "$vars"

expect "all of alpha's work leaves beta unchanged" test "$(snapshot "$BETA")" = "$BETA_BEFORE"
run check beta
expect "beta: passes" test "$code" -eq 0
expect "beta: talks only to beta" not_called alpha

# A quote in HOME must not break the traps.
QUOTED="$WORK/o'home"
cp -R "$FAKE_HOME" "$QUOTED"
rm -rf "$QUOTED/.kube-compute/kube-images"
extra=(HOME="$QUOTED" PKR_VAR_k8s_version=v1.37.1+rke2r1)
run add alpha
printf 'PROXMOX_VE_ENDPOINT=https://alpha.example.com:8006\nPROXMOX_NODE=alpha\nSEED_TEMPLATE_VM_ID=300\n' \
  >"$QUOTED/.kube-compute/kube-images/alpha/server.env"
healthy alpha.example.com
api alpha.example.com config-300 200 '{"data":{"template":1}}'
run login alpha
expect "quote in HOME: login works" test "$code" -eq 0
expect "quote in HOME: login leaves no folder" test -z "$(find "$QUOTED/.kube-compute" -name 'login.*')"
run build alpha
expect "quote in HOME: build works" test "$code" -eq 0
expect "quote in HOME: the var file is removed" test ! -e "$QUOTED/.kube-compute/kube-images/alpha/build.pkrvars.hcl"
extra=()

# A trace (bash -x) must not show the token.
out="$(hostile_env bash -x "$IMAGE" check beta 2>&1)" || true
expect "bash -x: runs the check" mentions "Checking server 'beta'"
expect "bash -x: shows no token" not_mentions "secret-beta"

# Each printed command works as it is, in the workspace root.
mv "$BETA/token" "$WORK/token"
run check beta
printed="$(sed -n 's/^PROBLEM: There is no login token. Run: //p' <<<"$out")"
(cd "$REPO" && hostile_env bash -c "$printed") >/dev/null 2>&1 || true
expect "the printed login command runs from the workspace root" test -s "$BETA/token"
expect "every printed command has the path of the script" test -z "$(grep -F 'image.sh' "$WORK/all-output.log" |
  sed 's#bash kube-node/packer/proxmox/image\.sh##g' | grep -F 'image.sh' || true)"
for file in kube-node/packer/proxmox/image.sh kube-node/tests/image.sh; do
  expect "$file is executable" test -x "$ROOT/$file"
done

# --- the server block of the README, run twice against stand-ins
mkdir "$WORK/pve-bin" "$WORK/pve"
cat >"$WORK/pve-bin/id" <<'EOF'
#!/usr/bin/env bash
[ -f "$WORK/pve/user" ]
EOF
cat >"$WORK/pve-bin/useradd" <<'EOF'
#!/usr/bin/env bash
touch "$WORK/pve/user"
echo useradd >>"$WORK/pve/calls"
EOF
cat >"$WORK/pve-bin/getent" <<'EOF'
#!/usr/bin/env bash
echo "tofu:x:1:1::$WORK/pve/home:/bin/bash"
EOF
printf '#!/bin/sh\nexit 0\n' >"$WORK/pve-bin/chown"
cat >"$WORK/pve-bin/pveum" <<'EOF'
#!/usr/bin/env bash
echo "pveum $*" >>"$WORK/pve/calls"
case "$1 $2" in
  "user list") [ ! -f "$WORK/pve/pveuser" ] || echo '[{"userid":"tofu@pam"}]' ;;
  "user add") touch "$WORK/pve/pveuser" ;;
  "role list") [ ! -f "$WORK/pve/role" ] || echo '[{"roleid":"KubeCompute"}]' ;;
  "role add") touch "$WORK/pve/role" ;;
esac
EOF
cat >"$WORK/pve-bin/pvesh" <<'EOF'
#!/usr/bin/env bash
name="${2#/storage/}"
path=",\"path\":\"$WORK/pve/store-$name\""
[ "$name" != local-lvm ] || path="" # a block storage has no path
printf '{"content":"%s"%s}\n' "$(cat "$WORK/pve/content-$name")" "$path"
EOF
cat >"$WORK/pve-bin/pvesm" <<'EOF'
#!/usr/bin/env bash
echo "$4" >"$WORK/pve/content-$2"
EOF
chmod +x "$WORK"/pve-bin/*
echo 'iso,vztmpl,backup' >"$WORK/pve/content-local"
echo 'images,rootdir' >"$WORK/pve/content-local-lvm"
sed -n "/^TOFU_KEY=/,/^BLOCK$/p" "$ROOT/kube-node/packer/proxmox/README.md" |
  sed 's/^TOFU_KEY=.*/TOFU_KEY="ssh-ed25519 AAAAmadeup test" \\/' >"$WORK/server-block.sh"
for turn in first second; do
  out="$(PATH="$WORK/pve-bin:$REAL_PATH" bash "$WORK/server-block.sh" 2>&1)" && code=0 || code=$?
  expect "server block, $turn run: exits 0" test "$code" -eq 0
done
expect "server block: one user" test "$(grep -cx useradd "$WORK/pve/calls")" -eq 1
expect "server block: one key line" test "$(grep -c AAAAmadeup "$WORK/pve/home/.ssh/authorized_keys")" -eq 1
expect "server block: adds the role once" test "$(grep -c '^pveum role add' "$WORK/pve/calls")" -eq 1
expect "server block: then modifies it" grep -q '^pveum role modify KubeCompute' "$WORK/pve/calls"
expect "server block: grants the role" grep -q '^pveum acl modify / --users tofu@pam --roles KubeCompute' "$WORK/pve/calls"
expect "server block: keeps the content types" test "$(cat "$WORK/pve/content-local")" = backup,import,iso,snippets,vztmpl
expect "server block: keeps images on the disk storage" test "$(cat "$WORK/pve/content-local-lvm")" = images,rootdir
expect "server block: makes the snippets folder with a file" test -f "$WORK/pve/store-local/snippets/.keep"
rm -rf "$WORK"/pve/{home,calls,user,pveuser,role,store-local}
sed 's/^FILE_STORAGE=.*/FILE_STORAGE=local-lvm \\/' "$WORK/server-block.sh" >"$WORK/block-lvm.sh"
out="$(PATH="$WORK/pve-bin:$REAL_PATH" bash "$WORK/block-lvm.sh" 2>&1)" && code=0 || code=$?
expect "server block, FILE_STORAGE with no path: fails" test "$code" -ne 0
expect "server block, FILE_STORAGE with no path: says why" mentions "FILE_STORAGE must be a directory storage."
expect "server block, FILE_STORAGE with no path: changes no content type" \
  test "$(cat "$WORK/pve/content-local-lvm")" = images,rootdir
expect "server block, FILE_STORAGE with no path: changes nothing at all" test ! -e "$WORK/pve/calls"
expect "server block, FILE_STORAGE with no path: makes no folder" test ! -e "$WORK/pve/home"
expect "no right on pools is asked for" test -z "$(grep -h Pool.Allocate "$IMAGE" \
  "$ROOT/kube-node/packer/proxmox/README.md" || true)"
expect "image.sh asks for the rights that the block grants" test \
  "$(sed -n '/^PRIVILEGES="/,/"$/p' "$IMAGE" | sed 's/^PRIVILEGES=//' | tr -d '"\\' | xargs -n1 | sort)" = \
  "$(xargs -n1 <<<"$ALL_PRIVILEGES" | sort)"

# --- what no run may do
expect "no call ever shows the default login" test -z "$(cat "$WORK/all-calls.log" "$WORK/all-env.log" | grep -i elsewhere || true)"
expect "the default login is never changed" test "$(default_login)" = "$DEFAULT_BEFORE"
expect "no token in the arguments of a process" test "$(grep -cE 'secret-|PVEAPIToken' "$WORK/all-calls.log")" -eq 0
expect "no token in the output" test "$(grep -cE 'secret-|login-secret|elsewhere-secret' "$WORK/all-output.log")" -eq 0
expect "only the token files hold a token" test "$(cd "$SERVERS" && grep -rlE 'secret-' . | sort | tr '\n' ' ')" = "./alpha/token ./beta/token "

# --- the precedence of the var file, with the real packer
if PATH="$REAL_PATH" command -v packer >/dev/null; then
  mkdir "$WORK/precedence"
  cp "$REPO"/kube-node/packer/proxmox/{variables.pkr.hcl,proxmox.auto.pkrvars.hcl} "$WORK/precedence/"
  out="$(cd "$WORK/precedence" && echo 'var.proxmox_node' |
    PKR_VAR_k8s_version=v1.37.1+rke2r1 packer console -var-file="$WORK/generated.pkrvars.hcl" . 2>&1)" || true
  expect "real packer: the server's var file outranks a stray auto file" mentions "alpha"
  expect "real packer: the stray node is not used" not_mentions "elsewhere-node"
  out="$(cd "$WORK/precedence" && echo 'var.network_bridge' |
    packer console -var proxmox_url=u -var proxmox_api_token_id=i -var proxmox_api_token_secret=s \
      -var k8s_version=v1.37.1+rke2r1 . 2>&1)" || true
  expect "real packer: the bridge is vmbr0 by default" mentions "vmbr0"
  # 'make validate' installs the plugins before this runs in test-commit.
  plugins="$(packer plugins installed 2>/dev/null || true)"
  if [[ "$plugins" == *proxmox* && "$plugins" == *ansible* ]]; then
    out="$(cd "$ROOT/kube-node/packer/proxmox" &&
      packer validate -var-file="$WORK/generated.pkrvars.hcl" . 2>&1)" && code=0 || code=$?
    expect "real packer: the template accepts the generated var file" test "$code" -eq 0
  else
    echo "skip real packer validate (plugins not installed)"
  fi
else
  echo "skip real packer tests (no packer)"
fi

# --- encrypted and unencrypted states, with the real tofu
if REAL_TOFU="$(PATH="$REAL_PATH" command -v tofu)"; then
  mkdir "$WORK/real" "$WORK/tofu-bin"
  ln -s "$REAL_TOFU" "$WORK/tofu-bin/tofu"
  # The copy of seed/ gets a configuration with no provider, so that the real
  # 'tofu init' of image.sh needs no network.
  rm "$REPO"/kube-node/packer/proxmox/seed/*.tf
  echo 'resource "terraform_data" "x" {}' >"$REPO/kube-node/packer/proxmox/seed/main.tf"
  : >"$REPO/kube-node/packer/proxmox/seed/.terraform.lock.hcl"
  echo 'resource "terraform_data" "x" {}' >"$WORK/real/main.tf"
  (cd "$WORK/real" && PATH="$REAL_PATH" tofu init -input=false && PATH="$REAL_PATH" tofu apply -input=false -auto-approve) >/dev/null
  encryption='key_provider "pbkdf2" "k" { passphrase = "made-up-passphrase-for-tests" }
    method "aes_gcm" "m" { keys = key_provider.pbkdf2.k }
    state { method = method.aes_gcm.m }'
  settings alpha
  reset_seed
  mkdir -p "$ALPHA/seed"
  cp "$WORK/real/terraform.tfstate" "$state"
  input=""
  extra=(PATH="$WORK/tofu-bin:$BIN:$REAL_PATH")
  run check alpha
  expect "real tofu: a plain state is read" test "$code" -eq 0
  extra+=("TF_ENCRYPTION=$encryption")
  run check alpha
  expect "real tofu: a plain state with TF_ENCRYPTION fails" mentions "unencrypted payload"
  rm "$WORK/real/terraform.tfstate"
  (cd "$WORK/real" && PATH="$REAL_PATH" TF_ENCRYPTION="$encryption" tofu apply -input=false -auto-approve) >/dev/null
  cp "$WORK/real/terraform.tfstate" "$state"
  run check alpha
  expect "real tofu: an encrypted state is read with TF_ENCRYPTION" test "$code" -eq 0
  extra=(PATH="$WORK/tofu-bin:$BIN:$REAL_PATH")
  run check alpha
  expect "real tofu: an encrypted state without TF_ENCRYPTION fails" mentions "cannot be read"
  extra=()
else
  echo "skip real tofu tests (no tofu)"
fi

# --- the current way still works: build.sh, proxmox.auto.pkrvars.hcl and ~/.kube-compute
rm -f "$WORK/last.pkrvars.hcl"
SERVERS_BEFORE="$(snapshot "$SERVERS")"
CHECKOUT_BEFORE="$(snapshot "$REPO")"
: >"$WORK/calls.log"
out="$(cd "$REPO/kube-node/packer/proxmox" &&
  env -i PATH="$BIN:$REAL_PATH" HOME="$FAKE_HOME" WORK="$WORK" PKR_VAR_k8s_version=v1.37.1+rke2r1 bash ./build.sh . 2>&1)" &&
  code=0 || code=$?
expect "build.sh: exits 0" test "$code" -eq 0
expect "build.sh: runs packer build as before" called "packer build . |"
expect "build.sh: uses the default login" called "url=https://elsewhere.example.net:8006/api2/json"
expect "build.sh: writes no file in the checkout" test "$(snapshot "$REPO")" = "$CHECKOUT_BEFORE"
expect "build.sh: touches no server folder" test "$(snapshot "$SERVERS")" = "$SERVERS_BEFORE"

# --- the dev container starts without a company CA
cp "$ROOT/.devcontainer/post-create.sh" "$REPO/.devcontainer/"
printf '#!/bin/sh\necho "$0 $*" >>"$WORK/calls.log"\n' >"$WORK/ca-stub"
mkdir "$WORK/ca-bin"
for name in cp update-ca-certificates; do install -m 755 "$WORK/ca-stub" "$WORK/ca-bin/$name"; done
post_create() {
  : >"$WORK/calls.log"
  out="$(PATH="$WORK/ca-bin:$REAL_PATH" bash "$REPO/.devcontainer/post-create.sh" 2>&1)" && code=0 || code=$?
}
post_create
expect "no company CA: post-create passes" test "$code" -eq 0
expect "no company CA: nothing is installed" test ! -s "$WORK/calls.log"
ca="$REPO/.devcontainer/org-root-ca.pem"
openssl req -x509 -newkey ed25519 -nodes -days 1 -subj /CN=made-up-root -keyout "$WORK/ca.key" -out "$ca" 2>/dev/null
post_create
expect "a company CA is installed" called "org-root-ca.crt"
openssl req -newkey ed25519 -nodes -subj /CN=made-up-leaf -keyout "$WORK/leaf.key" -out "$WORK/leaf.csr" 2>/dev/null
openssl x509 -req -in "$WORK/leaf.csr" -CA "$ca" -CAkey "$WORK/ca.key" -set_serial 2 -days 1 -out "$WORK/leaf.pem" 2>/dev/null
mv "$WORK/leaf.pem" "$ca"
post_create
expect "a CA file that is not a root is refused" test "$code" -ne 0

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
