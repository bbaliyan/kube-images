#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Builds the node image for any Proxmox server. Each server has one private
# folder, ~/.kube-compute/kube-images/<server>/. Nothing of it is in the checkout.
#
# Usage: image.sh <add|login|check|build> [server]
#
# This script does not use build.sh or scripts/proxmox-env.sh on purpose: they
# load the default login in ~/.kube-compute, which can be for another server.
set +x # a trace would print the token
set -euo pipefail

# Forget every value that can point at another server. BASH_ENV is first: the
# dev container uses it to load the default login into every bash that starts.
unset BASH_ENV TF_WORKSPACE TF_DATA_DIR
while IFS= read -r name; do
  unset "$name"
done < <(compgen -v | grep -E '^(PROXMOX_VE_|PKR_VAR_proxmox_|TF_VAR_|TF_CLI_ARGS)' || true)
umask 077

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVERS="$HOME/.kube-compute/kube-images"
CMD="bash kube-node/packer/proxmox/image.sh" # as typed in the workspace root
USAGE="Usage: $CMD <add|login|check|build> [server]"
# The rights of the role KubeCompute. README.md creates it with this list.
PRIVILEGES="Datastore.Allocate Datastore.AllocateSpace Datastore.AllocateTemplate Datastore.Audit \
SDN.Use Sys.Audit Sys.Modify VM.Allocate VM.Audit VM.Clone VM.Config.CDROM VM.Config.CPU \
VM.Config.Cloudinit VM.Config.Disk VM.Config.HWType VM.Config.Memory VM.Config.Network \
VM.Config.Options VM.Console VM.GuestAgent.Audit VM.GuestAgent.Unrestricted VM.PowerMgmt"

server="" dir="" token="" seed_id="" seed_ids_in_state="" seed_error="" need_seed=false problems=0
rights_ok=false snippets="" login_home="" vars_file="" not_checked=()
declare -A cfg=()

# The paths are globals, so a quote in HOME cannot break the trap.
cleanup() {
  [ -z "$login_home" ] || rm -rf "$login_home"
  [ -z "$vars_file" ] || rm -f "$vars_file"
}
trap cleanup EXIT

die() {
  echo "Error: $*" >&2
  exit 1
}
problem() {
  problems=$((problems + 1))
  echo "PROBLEM: $*"
}
unchecked() {
  not_checked+=("$*")
  echo "NOT CHECKED: $*"
}
quote() { printf '%q' "$1"; }

# ---- which server -------------------------------------------------------------
valid_name() { [[ "$1" =~ ^[a-z0-9][a-z0-9-]*$ ]]; }

list_servers() {
  local file name
  for file in "$SERVERS"/*/server.env; do
    [ -f "$file" ] || continue
    name="$(basename "$(dirname "$file")")"
    if valid_name "$name"; then echo "$name"; fi
  done
}

pick_server() {
  local names
  server="${1:-}"
  if [ -z "$server" ]; then
    mapfile -t names < <(list_servers)
    if [ "${#names[@]}" -eq 0 ]; then
      die "There is no server yet. Add one: $CMD add NAME"
    elif [ "${#names[@]}" -eq 1 ]; then
      server="${names[0]}"
    elif [ -t 0 ] && [ -t 2 ]; then
      server="$(printf '%s\n' "${names[@]}" | fzf --prompt='Server> ' --height=40%)" || die "No server chosen."
    else
      die "There is more than one server. Name one of: ${names[*]}"
    fi
  fi
  valid_name "$server" || die "A server name has only a-z, 0-9 and '-', and does not start with '-'."
  dir="$SERVERS/$server"
  [ -f "$dir/server.env" ] || die "There is no server '$server'. Add it: $CMD add $server"
}

# ---- server.env ---------------------------------------------------------------
# The file is read, not run. Windows line ends and a byte order mark are allowed.
load_config() {
  local line key value number=0 bad=()
  while IFS= read -r line || [ -n "$line" ]; do
    number=$((number + 1))
    [ "$number" -ne 1 ] || line="${line#$'\xef\xbb\xbf'}"
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    if ! [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Z_]+)=(.*)$ ]]; then
      bad+=("Line $number is not NAME=value.")
      continue
    fi
    key="${BASH_REMATCH[2]}"
    value="${BASH_REMATCH[3]}"
    # Trailing space goes, and with it the CR of a Windows line end.
    value="${value%"${value##*[![:space:]]}"}"
    if [[ "$value" =~ ^\"(.*)\"$ || "$value" =~ ^\'(.*)\'$ ]]; then value="${BASH_REMATCH[1]}"; fi
    case "$key" in
      PROXMOX_VE_ENDPOINT | PROXMOX_NODE | DISK_STORAGE | FILE_STORAGE | BRIDGE | SEED_TEMPLATE_VM_ID | \
        PROXMOX_SSH_ADDRESS | PROXMOX_SSH_USER | PROXMOX_SSH_KEY_FILE | VM_SSH_KEY_FILE) cfg[$key]="$value" ;;
      *) bad+=("Line $number sets $key, which is not a setting.") ;;
    esac
  done <"$dir/server.env"

  : "${cfg[BRIDGE]:=vmbr0}"
  : "${cfg[PROXMOX_SSH_USER]:=tofu}"
  : "${cfg[PROXMOX_SSH_KEY_FILE]:=$HOME/.ssh/id_ed25519_tofu}"
  : "${cfg[VM_SSH_KEY_FILE]:=$HOME/.ssh/id_ed25519_kube_cluster}"
  cfg[PROXMOX_VE_ENDPOINT]="${cfg[PROXMOX_VE_ENDPOINT]:-}"
  cfg[PROXMOX_VE_ENDPOINT]="${cfg[PROXMOX_VE_ENDPOINT]%/}"

  # DISK_STORAGE and FILE_STORAGE are only needed to make a seed: run_check asks for them then.
  for key in PROXMOX_VE_ENDPOINT PROXMOX_NODE DISK_STORAGE FILE_STORAGE BRIDGE; do
    value="${cfg[$key]:-}"
    if [[ "$key" == *_STORAGE && ("$value" == "" || "$value" == *CHANGE_ME*) ]]; then
      continue
    elif [ -z "$value" ]; then
      bad+=("$key is missing.")
    elif [[ "$value" == *CHANGE_ME* ]]; then
      bad+=("$key still has the example value.")
    elif [ "$key" = PROXMOX_VE_ENDPOINT ]; then
      [[ "$value" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || bad+=("$key must look like https://host:8006.")
    else
      [[ "$value" =~ ^[A-Za-z0-9._-]+$ ]] || bad+=("$key has a character that a name cannot have.")
    fi
  done

  if [ -z "${cfg[PROXMOX_SSH_ADDRESS]:-}" ]; then
    value="${cfg[PROXMOX_VE_ENDPOINT]#https://}"
    cfg[PROXMOX_SSH_ADDRESS]="${value%%:*}"
  elif ! [[ "${cfg[PROXMOX_SSH_ADDRESS]}" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then
    bad+=("PROXMOX_SSH_ADDRESS must be a host name or an IPv4 address.")
  fi
  [[ "${cfg[PROXMOX_SSH_USER]}" =~ ^[A-Za-z_][A-Za-z0-9._-]*$ ]] || bad+=("PROXMOX_SSH_USER is not a user name.")
  [[ "${cfg[SEED_TEMPLATE_VM_ID]:-}" =~ ^([1-9][0-9]*)?$ ]] || bad+=("SEED_TEMPLATE_VM_ID must be a number.")
  for key in PROXMOX_SSH_KEY_FILE VM_SSH_KEY_FILE; do
    # shellcheck disable=SC2088 # the tilde is text in the file, expanded here
    if [[ "${cfg[$key]}" == '~/'* ]]; then cfg[$key]="$HOME/${cfg[$key]#??}"; fi
  done

  if [ "${#bad[@]}" -gt 0 ]; then
    echo "Fix $dir/server.env:" >&2
    printf '  %s\n' "${bad[@]}" >&2
    exit 1
  fi
}

# ---- the token and the API ----------------------------------------------------
# token_from FILE: sets $token from the file that kube-proxmox-login writes.
token_from() {
  token=""
  [ -f "$1" ] || return 1
  [[ "$(cat "$1")" =~ PROXMOX_VE_API_TOKEN=\'([A-Za-z0-9._@!-]+=[A-Za-z0-9._-]+)\' ]] || return 1
  token="${BASH_REMATCH[1]}"
}

# api PATH: one GET. Sets $http and $body. curl reads the token from stdin, so
# it is never in the arguments of a process.
api() {
  local out
  out="$(printf 'header = "Authorization: PVEAPIToken=%s"\n' "$token" |
    curl -q -sSk --max-time 20 -K - -w '\n%{http_code}' "${cfg[PROXMOX_VE_ENDPOINT]}/api2/json$1" 2>/dev/null)" ||
    out=$'\n000'
  http="${out##*$'\n'}"
  body="${out%$'\n'*}"
  if [ "$http" = 200 ] && ! jq -e 'has("data")' <<<"$body" >/dev/null 2>&1; then
    http="200, not JSON"
  fi
}

# ---- the seed state -----------------------------------------------------------
# tofu runs on a fresh copy of seed/ in the server folder, so a state or a
# tfvars file that sits in the checkout is never used.
prepare_seed_dir() {
  mkdir -p "$dir/seed"
  rm -f "$dir"/seed/*.tf
  cp "$HERE"/seed/*.tf "$HERE"/seed/.terraform.lock.hcl "$dir/seed/"
}

# Sets $seed_id (empty when the state holds no seed) and $seed_ids_in_state.
# Returns 1 and sets $seed_error when a state is there but cannot be read.
read_seed_state() {
  local state="$dir/seed/terraform.tfstate" json errors found
  seed_id="" seed_ids_in_state="" seed_error=""
  if [ -e "$dir/seed/errored.tfstate" ]; then
    seed_error="tofu could not save the seed state and left $dir/seed/errored.tfstate. Save it with: (cd $(quote "$dir/seed") && TF_DATA_DIR=$(quote "$dir/tfdata") tofu state push errored.tfstate && rm errored.tfstate)"
    return 1
  fi
  if [ ! -e "$state" ]; then
    [ ! -e "$state.backup" ] && return 0
    seed_error="The seed state $state is gone, but $state.backup is there. Restore it."
    return 1
  fi
  if [ ! -s "$state" ]; then
    seed_error="The seed state $state is empty. Restore it from $state.backup."
    return 1
  fi
  prepare_seed_dir
  errors="$dir/tofu-errors"
  # tofu reads a state only with its providers installed, so init comes first.
  if ! json="$(cd "$dir/seed" && export TF_DATA_DIR="$dir/tfdata" &&
    tofu init -input=false -no-color >"$errors" 2>&1 && tofu state pull -no-color 2>"$errors")"; then
    seed_error="The seed state $state cannot be read. TF_ENCRYPTION must match how it was written. tofu said:"
    seed_error+=$'\n'"$(cat "$errors")"
    rm -f "$errors"
    return 1
  fi
  rm -f "$errors"
  if ! found="$(jq -er '
      if (.resources | type) != "array" then error("no resources") else . end
      | [.resources[]
         | select(.mode == "managed" and .type == "proxmox_virtual_environment_vm" and .name == "seed")
         | .instances[]] as $all
      | ([$all[] | .attributes.vm_id // error("no vm_id") | tostring] | join(" ")),
        ([$all[] | select(.status != "tainted") | .attributes.vm_id | tostring] | first // "")
    ' <<<"$json" 2>/dev/null)"; then
    seed_error="The seed state $state cannot be read: it is not a state that this script knows."
    return 1
  fi
  seed_ids_in_state="${found%%$'\n'*}"
  [[ "$found" != *$'\n'* ]] || seed_id="${found#*$'\n'}"
}

# ---- check --------------------------------------------------------------------
# check_storage NAME CONTENT...: $body holds the storage list of the node
check_storage() {
  local storage="$1" content have
  [[ -n "$storage" && "$storage" != *CHANGE_ME* ]] || return 0
  have="$(jq -r --arg s "$storage" '.data[] | select(.storage == $s) | .content' <<<"$body")"
  if [ -z "$have" ]; then
    problem "Storage '$storage' is not on node '${cfg[PROXMOX_NODE]}', or the token cannot see it. Check the name in server.env."
    return
  fi
  for content in "${@:2}"; do
    [[ ",$have," == *",$content,"* ]] ||
      problem "Storage '$storage' does not allow the content type '$content'. Enable it: Datacenter > Storage > $storage > Content."
  done
}

check_rights() {
  local missing
  api /access/permissions
  if [ "$http" != 200 ]; then
    unchecked "the rights of the token (HTTP $http)"
    return
  fi
  missing="$(jq -r --arg want "$PRIVILEGES" '(.data["/"] // {}) as $have
    | [$want | split(" ")[] | select($have[.] != 1)] | join(" ")' <<<"$body")"
  if [ -z "$missing" ]; then
    rights_ok=true
    return
  fi
  problem "The token lacks these rights: $missing. On the server, as root: pveum role modify KubeCompute --append 1 --privs '$missing' && pveum acl modify / --users tofu@pam --roles KubeCompute && pveum acl modify / --tokens 'tofu@pam!kube-compute' --roles KubeCompute (if the role is not there, run the server block in kube-node/packer/proxmox/README.md)."
}

# has_seed_tag: a jq filter. The API may separate tags with ';', ',' or a space.
has_seed_tag='(.tags // "" | split("[;, ]+"; null) | index("seed-template")) != null'

check_seed() {
  local node="${cfg[PROXMOX_NODE]}"
  api "/nodes/$node/qemu/$seed_id/config"
  case "$http" in
    200)
      jq -e '.data.template == 1' <<<"$body" >/dev/null ||
        problem "VM $seed_id on node '$node' is not a template. The seed must be a template."
      [ -n "${cfg[SEED_TEMPLATE_VM_ID]:-}" ] || jq -e ".data | $has_seed_tag" <<<"$body" >/dev/null ||
        problem "VM $seed_id on node '$node' has no tag 'seed-template', but the seed state names it. Check what that VM is."
      ;;
    500)
      # HTTP 500 has many causes. Only the VM list can show that the VM is gone.
      api "/nodes/$node/qemu"
      if [ "$http" != 200 ] || [ "$rights_ok" != true ] ||
        ! jq -e --arg id "$seed_id" 'all(.data[]; (.vmid | tostring) != $id)' <<<"$body" >/dev/null; then
        unchecked "seed template VM $seed_id (the server answered HTTP 500 for it)"
      elif [ -n "${cfg[SEED_TEMPLATE_VM_ID]:-}" ]; then
        problem "Node '$node' has no VM $seed_id. Fix or remove SEED_TEMPLATE_VM_ID in server.env."
      else
        problem "The seed state names VM $seed_id, but node '$node' has no such VM. If the seed was deleted and you want a new one, move $dir/seed/terraform.tfstate away."
      fi
      ;;
    *) unchecked "seed template VM $seed_id (HTTP $http)" ;;
  esac
}

# A seed that the state does not know must not get a second one beside it.
check_other_seed() {
  local node="${cfg[PROXMOX_NODE]}" other
  api "/nodes/$node/qemu"
  # With the rights confirmed, an empty list means that the node has no VM.
  if [ "$http" != 200 ] || { [ "$rights_ok" != true ] && jq -e '.data | length == 0' <<<"$body" >/dev/null; }; then
    unchecked "whether the node has a seed template (HTTP $http, no VM shown)"
    return
  fi
  other="$(jq -r --arg mine " $seed_ids_in_state " "
    [.data[] | select($has_seed_tag) | .vmid | tostring
     | . as \$id | select(\$mine | contains(\" \" + \$id + \" \") | not)]
    | join(\", \")" <<<"$body")"
  [ -z "$other" ] ||
    problem "Node '$node' already has a seed template (VM $other). Set SEED_TEMPLATE_VM_ID in server.env to use it."
}

check_api() {
  local node="${cfg[PROXMOX_NODE]}" bridge="${cfg[BRIDGE]}" storage="${cfg[FILE_STORAGE]:-}" names path
  api /version
  case "$http" in
    200) ;;
    401)
      problem "The server refused the login token (HTTP 401). It is missing or expired. Run: $CMD login $server"
      return
      ;;
    403) unchecked "the API version (HTTP 403)" ;;
    000)
      problem "Cannot reach ${cfg[PROXMOX_VE_ENDPOINT]}. Check PROXMOX_VE_ENDPOINT and the network."
      return
      ;;
    *)
      problem "${cfg[PROXMOX_VE_ENDPOINT]} answered HTTP $http. Check that PROXMOX_VE_ENDPOINT is a Proxmox API."
      return
      ;;
  esac
  check_rights

  api /nodes
  if [ "$http" != 200 ]; then
    unchecked "the node name (HTTP $http)"
  elif ! jq -e --arg n "$node" 'any(.data[]; .node == $n)' <<<"$body" >/dev/null; then
    names="$(jq -r '[.data[].node] | join(", ")' <<<"$body")"
    problem "Node '$node' is unknown. The server has: $names. Fix PROXMOX_NODE in server.env."
    return
  fi

  if [ "$need_seed" = true ]; then
    api "/nodes/$node/storage"
    if [ "$http" != 200 ] || jq -e '.data | length == 0' <<<"$body" >/dev/null; then
      unchecked "the storages (HTTP $http, no storage shown)"
    else
      check_storage "${cfg[DISK_STORAGE]:-}" images
      check_storage "$storage" import snippets
    fi
    if [[ -n "$storage" && "$storage" != *CHANGE_ME* ]]; then
      api "/storage/$storage"
      [ "$http" != 200 ] || path="$(jq -r '.data.path // empty' <<<"$body")"
      [[ -z "${path:-}" || "$path" == *$'\n'* ]] || snippets="${path%/}/snippets"
    fi
  fi

  api "/nodes/$node/network?type=any_bridge"
  if [ "$http" != 200 ] || jq -e '.data | length == 0' <<<"$body" >/dev/null; then
    unchecked "bridge '$bridge' (HTTP $http, no bridge shown)"
  elif ! jq -e --arg b "$bridge" 'any(.data[]; .iface == $b)' <<<"$body" >/dev/null; then
    problem "Bridge '$bridge' is not on node '$node', or the token cannot see it. Fix BRIDGE in server.env."
  fi

  if [ -n "$seed_id" ]; then
    check_seed
  elif [ "$need_seed" = true ]; then
    check_other_seed
  fi
}

check_keys() {
  local vm_key="${cfg[VM_SSH_KEY_FILE]}" key="${cfg[PROXMOX_SSH_KEY_FILE]}" rc=0
  local target="${cfg[PROXMOX_SSH_USER]}@${cfg[PROXMOX_SSH_ADDRESS]}"
  [ -r "$vm_key" ] || problem "The VM SSH key $vm_key is missing. Make it: ssh-keygen -t ed25519 -f $(quote "$vm_key")"
  # The rest is only needed to make a seed.
  [ "$need_seed" = true ] || return 0
  [ -r "$vm_key.pub" ] ||
    problem "The public key $vm_key.pub is missing. Make it: ssh-keygen -y -f $(quote "$vm_key") > $(quote "$vm_key.pub")"
  if [ ! -r "$key" ]; then
    problem "The SSH key $key for user ${cfg[PROXMOX_SSH_USER]} is missing. Put it there, or set PROXMOX_SSH_KEY_FILE."
    return
  fi
  # The folder goes in on stdin, so the server's shell never parses it. A user
  # with sudo for pvesm, as bpg/proxmox documents it, is fine too.
  ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes \
    -i "$key" "$target" 'IFS= read -r folder; [ -z "$folder" ] || test -w "$folder" || sudo -n pvesm apiinfo >/dev/null 2>&1 || exit 3' \
    <<<"$snippets" >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) [ -n "$snippets" ] || unchecked "that ${cfg[PROXMOX_SSH_USER]} can write the snippets folder (its path cannot be read)" ;;
    3) problem "$target cannot write $snippets on the server. Run the server block in kube-node/packer/proxmox/README.md." ;;
    *) problem "Cannot log in to $target over SSH with $key. Run the server block in kube-node/packer/proxmox/README.md." ;;
  esac
}

run_check() {
  local key list
  problems=0 need_seed=false rights_ok=false snippets="" not_checked=()
  echo "Checking server '$server' (${cfg[PROXMOX_VE_ENDPOINT]}, node ${cfg[PROXMOX_NODE]})."
  if [ -n "${cfg[SEED_TEMPLATE_VM_ID]:-}" ]; then
    seed_id="${cfg[SEED_TEMPLATE_VM_ID]}"
  elif read_seed_state; then
    [ -n "$seed_id" ] || need_seed=true
  else
    problem "$seed_error"
  fi
  if [ "$need_seed" = true ]; then
    for key in DISK_STORAGE FILE_STORAGE; do
      [[ -n "${cfg[$key]:-}" && "${cfg[$key]}" != *CHANGE_ME* ]] ||
        problem "$key is not set in $dir/server.env. The build needs it to make the seed."
    done
  fi
  if token_from "$dir/token"; then
    check_api
  else
    problem "There is no login token. Run: $CMD login $server"
  fi
  check_keys
  if [ "$problems" -gt 0 ]; then
    echo "$problems problem(s) found."
    return 1
  fi
  if [ "${#not_checked[@]}" -gt 0 ]; then
    list="$(printf '%s; ' "${not_checked[@]}")"
    echo "Not all was checked: ${list%; }. The rest is fine."
  else
    echo "No problem found."
  fi
  if [ "$need_seed" = true ]; then
    echo "The build will first make the seed template."
  else
    echo "The seed template is VM $seed_id."
  fi
}

# ---- commands -----------------------------------------------------------------
cmd_add() {
  server="${1:-}"
  if [ -z "$server" ] && [ -t 0 ]; then
    read -rp "Name for the server (a-z, 0-9, -): " server
  fi
  [ -n "$server" ] || die "Name the server: $CMD add NAME"
  valid_name "$server" || die "A server name has only a-z, 0-9 and '-', and does not start with '-'."
  dir="$SERVERS/$server"
  mkdir -p "$dir"
  chmod 700 "$SERVERS" "$dir"
  if [ -e "$dir/server.env" ]; then
    echo "Server '$server' is there already. Its settings are in $dir/server.env"
    return
  fi
  cp "$HERE/server.env.example" "$dir/server.env"
  chmod 600 "$dir/server.env"
  echo "Added server '$server'."
  echo "1. Edit the settings: code $(quote "$dir/server.env")"
  echo "2. Log in: $CMD login $server"
}

# kube-proxmox-login always writes $HOME/.kube-compute/proxmox. It gets a HOME
# of its own, so the default login stays as it is. ssh still reads the real
# ~/.ssh: it takes the home folder from the password database, not from HOME.
cmd_login() {
  local new unchanged
  unchanged="The saved token file of '$server' is unchanged, but the server may already have replaced the token. Log in again."
  login_home="$(mktemp -d "$dir/login.XXXXXX")"
  HOME="$login_home" PROXMOX_VE_ENDPOINT="https://${cfg[PROXMOX_SSH_ADDRESS]}:8006" kube-proxmox-login >/dev/null ||
    die "The login failed. $unchanged"
  new="$login_home/.kube-compute/proxmox"
  token_from "$new" || die "The login gave no usable token. $unchanged"
  chmod 600 "$new"
  mv -f "$new" "$dir/token"
  echo "Logged in to '$server'. The token is valid for 8 hours."
}

create_seed() {
  echo "Making the seed template. tofu shows the plan. Type yes to make it."
  prepare_seed_dir
  (
    # Chained with &&: errexit does not work left of '||'.
    export TF_DATA_DIR="$dir/tfdata"
    export PROXMOX_VE_ENDPOINT="${cfg[PROXMOX_VE_ENDPOINT]}" PROXMOX_VE_API_TOKEN="$token"
    cd "$dir/seed" && tofu init -input=false && tofu apply \
      -var "proxmox_node=${cfg[PROXMOX_NODE]}" \
      -var "disk_datastore_id=${cfg[DISK_STORAGE]}" \
      -var "iso_datastore_id=${cfg[FILE_STORAGE]}" \
      -var "network_bridge=${cfg[BRIDGE]}" \
      -var "proxmox_ssh_address=${cfg[PROXMOX_SSH_ADDRESS]}" \
      -var "proxmox_ssh_user=${cfg[PROXMOX_SSH_USER]}" \
      -var "proxmox_ssh_key_file=${cfg[PROXMOX_SSH_KEY_FILE]}" \
      -var "ssh_public_key_path=${cfg[VM_SSH_KEY_FILE]}.pub"
  ) || {
    echo "The seed was not made. If you did not type yes, there is nothing to fix." >&2
    echo "If tofu showed an error, fix it and run: $CMD build $server" >&2
    exit 1
  }
  read_seed_state || die "$seed_error"
  [ -n "$seed_id" ] || die "tofu ended, but the state holds no seed."
  echo "Seed template: VM $seed_id"
}

hcl_string() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  value="${value//'${'/'$${'}"
  value="${value//'%{'/'%%{'}"
  printf '"%s"' "$value"
}

# A -var-file outranks a *.auto.pkrvars.hcl file in the checkout and every
# PKR_VAR_ variable, so each value that picks the server or the content of the
# image is set here.
write_packer_vars() {
  cat >"$1" <<EOF
proxmox_url                      = $(hcl_string "${cfg[PROXMOX_VE_ENDPOINT]}/api2/json")
proxmox_api_token_id             = $(hcl_string "${token%%=*}")
proxmox_api_token_secret         = $(hcl_string "${token#*=}")
proxmox_insecure_skip_tls_verify = true
proxmox_node                     = $(hcl_string "${cfg[PROXMOX_NODE]}")
seed_template_vm_id              = $seed_id
network_bridge                   = $(hcl_string "${cfg[BRIDGE]}")
ssh_username                     = "almalinux"
ssh_private_key_file             = $(hcl_string "${cfg[VM_SSH_KEY_FILE]}")
k8s_version                      = $(hcl_string "$2")
build_id_override                = $(hcl_string "$3")
cpu_type                         = $(hcl_string "${PKR_VAR_cpu_type:-host}")
trusted_ca_path                  = $(hcl_string "${PKR_VAR_trusted_ca_path:-}")
extra_playbook_path              = $(hcl_string "${PKR_VAR_extra_playbook_path:-}")
EOF
}

# vm_list: sets $body to the VM list of the node. Returns 1 when it is not readable.
vm_list() {
  api "/nodes/${cfg[PROXMOX_NODE]}/qemu"
  [ "$http" = 200 ]
}

# show_template VERSION SUFFIX BEFORE: names the template only when exactly one
# new VM has the name of this build. BEFORE holds the VM IDs from before it.
show_template() {
  local version="$1" suffix="$2" before="$3" found=""
  if [ -n "$before" ] && vm_list; then
    found="$(jq -r --arg start "almalinux10-kube-node-${version//+/-}-" --arg suffix "$suffix" --argjson before "$before" '
      .data[]
      | select(.template == 1 and ((.name // "") | startswith($start)))
      | select(.name[($start | length):] | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}-" + $suffix + "$"))
      | select([.vmid] | inside($before) | not)
      | "New template: \(.name)\nTemplate VM ID: \(.vmid)"' <<<"$body")"
  fi
  echo
  if [ "$(grep -c '^Template VM ID:' <<<"$found")" -eq 1 ]; then
    echo "$found"
  else
    echo "The build is done, but it is not clear which VM is the new template."
    echo "Look on node '${cfg[PROXMOX_NODE]}' for the template whose name ends in -$suffix."
  fi
}

cmd_build() {
  local version="${PKR_VAR_k8s_version:-}" suffix before="" args=()
  run_check || die "Fix the problems above, then run: $CMD build $server"
  if [ -z "$version" ] && [ -t 0 ]; then
    read -rp "RKE2 version (the k8sVersion of the platform ref, for example v1.37.1+rke2r1): " version
  fi
  [ -n "$version" ] || die "Set the k8sVersion of the platform ref, for example: PKR_VAR_k8s_version=v1.37.1+rke2r1 $CMD build $server"
  [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+\+rke2r[0-9]+$ ]] || die "The RKE2 version must look like v1.37.1+rke2r1."
  suffix="${BUILD_ID:-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')}"
  [[ "$suffix" =~ ^[A-Za-z0-9-]+$ ]] || die "BUILD_ID can only have letters, digits and '-'."

  [ "$need_seed" != true ] || create_seed

  ! vm_list || before="$(jq -c '[.data[].vmid]' <<<"$body")"
  vars_file="$dir/build.pkrvars.hcl" # holds the token; cleanup removes it
  write_packer_vars "$vars_file" "$version" "$suffix"
  [ "${PACKER_BUILD_TIMESTAMPS:-0}" != 1 ] || args=(-timestamp-ui)
  (
    # The playbook path in the template is relative to this folder.
    cd "$HERE" && packer init . && packer build "${args[@]}" -var-file="$vars_file" .
  ) || die "The Packer build failed. See the output above."
  show_template "$version" "$suffix" "$before"
}

command="${1:-}"
[ "$#" -le 2 ] || die "$USAGE"
case "$command" in
  add) cmd_add "${2:-}" ;;
  login | check | build)
    pick_server "${2:-}"
    load_config
    case "$command" in
      login) cmd_login ;;
      check) run_check ;;
      build) cmd_build ;;
    esac
    ;;
  *) die "$USAGE" ;;
esac
