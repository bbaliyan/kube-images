# Proxmox Packer template

Bakes an RKE2 node image as a Proxmox VM template, cloned from a one-time seed
AlmaLinux 10 template.

## Build for a server

Use this for any Proxmox server, and for more than one. Each server has its own
folder outside Git, `~/.kube-compute/kube-images/<server>/`. It holds the
settings, the login token, the seed state and the build inputs of that server
only. The folder does not use the default login in `~/.kube-compute/proxmox`.

### What the server must have first

- The user `tofu@pam` and the role `KubeCompute` for its API token. Make them
  once, as the kube-compute docs describe.
- The root password, for the login.
- A storage that allows `images`, for the seed disk.
- A storage that allows `import` and `snippets`, for the OS image.
- A network bridge with DHCP, normally `vmbr0`. The dev container must reach
  the address that a VM gets on it.
- SSH access for the user `tofu` with the public key of
  `~/.ssh/id_ed25519_tofu`. This is only needed to make the seed.

Your computer needs the key pair `~/.ssh/id_ed25519_kube_cluster` and
`id_ed25519_kube_cluster.pub`.

### Steps

Each step has a VS Code task, under "Tasks: Run Task", and a command. Below,
`image.sh` means `bash kube-node/packer/proxmox/image.sh`.

1. Open this repository in VS Code and run "Dev Containers: Reopen in
   Container".
2. Add the server. Task "Node image: Add Server", or
   `image.sh add lab`. The name has only `a-z`,
   `0-9` and `-`.
3. Edit `~/.kube-compute/kube-images/lab/server.env`. Replace each
   `CHANGE_ME`. To use a seed template that the server already has, set
   `SEED_TEMPLATE_VM_ID`.
4. Log in. Task "Node image: Log In", or `image.sh login lab`. Type the root
   password of the server. The token is valid for 8 hours.
5. Check. Task "Node image: Check Server", or `image.sh check lab`. It changes
   nothing on the server. Fix each `PROBLEM` line and check again. A
   `NOT CHECKED` line means that the token may not read that item.
6. Build. Task "Node image: Build", or
   `PKR_VAR_k8s_version=v1.37.1+rke2r1 image.sh build lab`. Without the
   variable, the command asks for the version. See
   [RKE2 version](#rke2-version). The first build shows the plan for the seed
   template. Type `yes` to make it. Later builds use the same seed.
7. Use the number after `Template VM ID:` as `proxmox_template_vm_id` in
   kube-compute.

You can leave out the server name when there is only one server. With more
than one, the command offers a choice.

A login replaces the API token on the server. A token for the same server that
is saved somewhere else, such as `~/.kube-compute/proxmox`, stops working.

Keep the server folder. It holds the seed state. If you set `TF_ENCRYPTION`,
use the same value for each build of that server. The build writes the token to
a Packer var file in the folder, and removes the file when it ends.

`PKR_VAR_trusted_ca_path`, `PKR_VAR_extra_playbook_path` and `PKR_VAR_cpu_type`
work here too. A `proxmox.auto.pkrvars.hcl` file in the checkout has no effect
on the server, the seed, the bridge or these three values.

## By hand, for one server

The rest of this page builds for the server in `~/.kube-compute/proxmox`.

## One-time setup: create the seed template

kube-images clones from an existing AlmaLinux 10 Proxmox template rather than
installing from ISO. Create it once per Proxmox cluster with the automated
`seed/` OpenTofu config (`kube-node/packer/proxmox/seed/`) — no manual Proxmox UI or
`qm` commands. Every subsequent `packer build` clones from the same seed.

Proxmox API credentials come from `PROXMOX_VE_ENDPOINT`/`PROXMOX_VE_API_TOKEN`
(see the root README's "Proxmox credentials"). Uploading the vendor-data
snippet that installs `qemu-guest-agent` on the seed needs a separate SSH
connection to the Proxmox host itself:

**With an SSH key** (default: the dedicated `tofu` PAM user +
`~/.ssh/id_ed25519_tofu` — a dedicated PVE-ops account that you
create once with a user and an API token):

```bash
cd seed
tofu init
tofu apply \
  -var proxmox_node=pve1 \
  -var disk_datastore_id=local-lvm \
  -var iso_datastore_id=local \
  -var proxmox_ssh_address=pve.example.com
```

**No SSH key set up?** Pass a password instead — override `proxmox_ssh_user`
to whatever account you have a password for:

```bash
cd seed
tofu init
tofu apply \
  -var proxmox_node=pve1 \
  -var disk_datastore_id=local-lvm \
  -var iso_datastore_id=local \
  -var proxmox_ssh_address=pve.example.com \
  -var proxmox_ssh_user=root \
  -var proxmox_ssh_password="$(read -srp 'PVE SSH password: ' p && echo "$p")"
```

(the subshell keeps the password out of shell history and `ps`;
`TF_VAR_proxmox_ssh_password` as an env var works too — never put it in a
committed `.tfvars` file.)

A few things to know before running either command:

- `iso_datastore_id` must support both the `import` and `snippets` content
  types. PVE directory-backed storage typically supports both, but
  `snippets` may need enabling separately (Datacenter → Storage → your
  datastore → Content).
- `os_image_url` defaults to the current AlmaLinux 10 GenericCloud image —
  override only for a different mirror or build.
- Note the `seed_template_vm_id` output — that's what
  `proxmox.auto.pkrvars.hcl` needs, below.

## Building

Run `packer` from inside this directory — the Ansible provisioner's
playbook path in `template.pkr.hcl` is relative to the current working
directory, not the repo root.

```bash
cp proxmox.auto.pkrvars.hcl.example proxmox.auto.pkrvars.hcl
# edit proxmox.auto.pkrvars.hcl: proxmox_node, seed_template_vm_id
packer init .
./build.sh .
```

`build.sh` is a thin wrapper around `packer build`, not optional boilerplate
— it does two things a plain `packer build` can't:

1. Re-derives `proxmox_url`/`proxmox_api_token_id`/`proxmox_api_token_secret`
   from the current `PROXMOX_VE_ENDPOINT`/`PROXMOX_VE_API_TOKEN` right before
   building, so a token refreshed with `kube-proxmox-login` in the same
   terminal is always picked up (the devcontainer's own export only runs
   once, at shell start).
2. Stops with a message if `PKR_VAR_k8s_version` is not set. The image
   keeps no RKE2 pin. Use the `k8sVersion` of the platform ref the cluster
   will use. **Do not** set it in `proxmox.auto.pkrvars.hcl`: a var-file
   entry outranks the environment variable.

Building outside the devcontainer or without `build.sh`? Set `k8s_version`
on the command line with `-var`.

The template has one disk: the system disk of the seed, 10 GB by default, on the storage of the seed. To change either, change the seed. The unit that creates a VM sets the final size. The build stops if the VM has another disk. If your
`proxmox.auto.pkrvars.hcl` still sets `disk_datastore_id`, delete that line. It only applied to an extra, unused disk.

## What the image holds

The image holds the OS, RKE2 and generic tools. It has no Cilium, no Argo CD
and no boot program. kube-compute supplies the boot logic. On a genesis node
it clones the platform ref and takes Cilium and Argo CD from there.

## SELinux policy for node-exporter

The image loads a small SELinux module, so node-exporter can run confined on an SELinux-enforcing node. It adds the domain `node_exporter.process` and the file type `node_exporter.textfile_t`. A workload selects the domain with `seLinuxOptions.type: node_exporter.process`. Set this only after the image holds the module, or the pod does not start. The module is loaded in the image, and node-exporter pods run with this domain. For what it does and how to test it on one node first, see [the role README](../../ansible/roles/rke2_bake_common/README.md).


## Customizing the image

`extra_playbook_path` is the path on the build host to an Ansible playbook. It runs after the base roles and before the image cleanup. It is the same input that the AWS build has. A relative path is resolved against the directory where you run Packer. `trusted_ca_path` works as it does on AWS, and it also accepts a relative path.

## RKE2 version

The image keeps no version pin. Set the RKE2 release before the build:

```bash
export PKR_VAR_k8s_version=v1.37.1+rke2r1
./build.sh .
```

Use the `k8sVersion` from `platform/platform-versions/values.yaml` at the
platform ref the cluster will use. The kube-compute module compares the RKE2
minor version of the image with that `k8sVersion`. If they differ, the node
does not join. Build the image for the same minor version as the platform ref.

## Profiling a slow build

`../../scripts/build-profile.sh .` runs the same build as `./build.sh .` with Packer/
Ansible timing instrumentation turned on, and tees the full output to
`build-logs/<timestamp>.log` for later review:

- `PACKER_BUILD_TIMESTAMPS=1` timestamps every Packer console line, so you
  can diff timestamps between phases (clone, SSH wait, provisioning,
  template conversion).
- `ANSIBLE_CALLBACKS_ENABLED=community.general.profile_tasks,community.general.timer`
  prints each Ansible task's duration as it finishes, plus a slowest-first
  summary and total playbook runtime at the end. `community.general` isn't
  part of `kube-devenv`'s bare `ansible-core` install (see its Dockerfile);
  the script installs it via `ansible-galaxy` before every run.

Both env vars can be overridden before calling the script if you want
different values; otherwise these are the defaults. Note that `shell`/
`command` module output (e.g. `dnf update -y`) is only visible once a task
finishes — Ansible doesn't stream it live regardless of verbosity. For
genuine real-time visibility into a single long-running task, SSH into the
build VM directly with the same `ssh_username`/keypair Packer uses (its IP
is printed early in the build log), or open its console from the Proxmox
UI, and tail e.g. `journalctl -f` or `/var/log/dnf.log` there.

## VM template naming

Self-descriptive:
`almalinux10-kube-node-<k8s_version>-<build-date>-<suffix>`. The suffix is the
`BUILD_ID` environment variable, or 8 random characters.
Point `kube-compute`'s `proxmox-control-plane`/`proxmox-node-pool` modules
at the resulting template's numeric Proxmox VM ID via
`proxmox_template_vm_id`. The name is documentation only — kube-compute
performs no compatibility check against it.

Each template is also tagged `kube-image`, `template`, the sanitized
`k8s_version`, `almalinux10`, and `seed-vm-<seed_template_vm_id>` (the seed
this build cloned from — Proxmox has no queryable "resolved source", so the
seed VM ID is the closest fact worth recording).

## Pruning old builds

Every `packer build` leaves the previous template around — Packer has no
build history or artifact retention of its own. `prune-images.sh` finds
every VM tagged `kube-image;template` on a node, keeps the N most recent (by
the build date embedded in the name), and destroys the rest. It never
touches the seed (tagged `seed-template`, not `template`).

```bash
./prune-images.sh --node pve1 --dry-run   # see what would be destroyed
./prune-images.sh --node pve1             # keeps 3 by default, asks to confirm
./prune-images.sh --node pve1 --keep 5 --yes   # non-interactive
```

Talks to the Proxmox API directly (no SSH needed), using the same
`PROXMOX_VE_ENDPOINT`/`PROXMOX_VE_API_TOKEN` as the rest of this repo.

## Validating without a live Proxmox connection

```bash
packer fmt -check .
packer validate .
```
