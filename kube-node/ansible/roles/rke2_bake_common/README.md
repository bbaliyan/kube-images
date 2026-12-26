# rke2_bake_common

Bake tasks that the Proxmox and AWS node images share: OS preparation, and RKE2.

## The node-exporter SELinux module

An SELinux-enforcing node runs node-exporter as `container_t` by default. That domain cannot read `/proc/1/mountinfo` (label `init_t`) or the textfile directory (label `var_lib_t`). The module `files/node_exporter.cil` adds a small confined domain that can. The pod then needs neither `spc_t` nor `privileged`.

The module adds two things and changes no existing domain:

| Name | What it is |
|---|---|
| `node_exporter.process` | A container domain built from the udica templates in container-selinux. It can read `init_t` files and directories, and read `node_exporter.textfile_t`. |
| `node_exporter.textfile_t` | The file type of `/var/lib/node_exporter/textfile_collector`. The role sets it with `semanage fcontext`, so `restorecon` keeps it. |

During the bake the role does these steps:

1. If SELinux is disabled on the build host, the role prints a message and skips the module.
2. The role copies the module to `/usr/local/share/node_exporter.cil`.
3. The role runs `semodule -i` with `base_container.cil`, `net_container.cil` and the module. It runs only when the module changed or is not loaded.
4. The role creates the textfile directory, labels it and runs `restorecon`.

If the module does not compile, step 3 fails and the bake stops. A bad module cannot reach a running node.

### Check that it works

On a node built from the image, run these commands:

1. Run `semodule -l | grep node_exporter` and verify that the module is listed.
2. Run `ls -dZ /var/lib/node_exporter/textfile_collector` and verify that the type is `node_exporter.textfile_t`.
3. After a pod uses the domain, run `ps -eZ | grep node_exporter` and verify that the label contains `node_exporter.process`.
4. Verify that the exporter log shows no `permission denied` and that `node_filesystem_size_bytes` exists.

If an SELinux denial appears for the domain, add one specific rule for it to `files/node_exporter.cil`. Do not add a broad rule.

### Select the domain in the cluster

The image only loads the domain. The workload chooses it. In the node-exporter chart values set:

```yaml
containerSecurityContext:
  seLinuxOptions:
    type: node_exporter.process
```

Warning: set this only after the node image holds the module. If the type is not loaded, the container runtime cannot start the pod.

## The Agent Substrate state directory

The role creates `/var/lib/ate` and labels it `container_file_t:s0` with `semanage fcontext`, so `restorecon` keeps the label. Workloads select the stock `container_engine_t` type, so no policy module is needed.

`make test-selinux-integration` applies the same `semanage` command in an AlmaLinux 10 container and verifies that `/var/lib/ate/x` resolves to `container_file_t:s0`.

## The seccomp profile for `unshare`

The role installs `/var/lib/kubelet/seccomp/default-unshare.json` on each node. It is for a pod that builds a sandbox of its own.

### How a pod names it

```yaml
securityContext:
  seccompProfile:
    type: Localhost
    localhostProfile: default-unshare.json
```

A node without the file cannot start such a pod. Build and roll out the image first.

### What it permits

It is the default profile of containerd plus one call: `unshare`, with any flags. The default refuses `unshare` to a pod that does not hold `CAP_SYS_ADMIN`.

With `unshare`, a process without privileges can make a user namespace. In that namespace it holds every capability. It can then make other namespaces, for example a network namespace. This exposes more kernel code to the pod. Use the profile only for pods that need it. Code that you do not trust must not keep `unshare`: refuse it in the sandbox.

The profile does not add `clone` with namespace flags, `clone3` or `setns`. They stay as in the default for a pod with no added capability.

The profile is a fixed file. It does not follow the capabilities of a pod. A pod that names it loses the calls that the default adds for a capability, for example `chroot` for `CAP_SYS_CHROOT`.

### SELinux and sysctls

The role adds no SELinux rule and no sysctl for this. On AlmaLinux 10, the policy permits `container_t` to create a user namespace and to set up its network. The sysctl `user.max_user_namespaces` is not zero by default.

### Keep it current

containerd builds its default profile in Go and ships no file. `kube-node/tests/seccomp` pins a containerd version and compares each file with that default. It fails on any difference other than `unshare`.

The containerd version of a node comes from the RKE2 version of the build. It can differ from the pinned one. The profile then still works, but it can permit or refuse a call that the default of that node does not.

1. Run `make test-seccomp` on amd64 and on arm64, with Go installed.
2. If it fails after a containerd update, run `make update-seccomp` on both architectures.
3. Review the change to the two files.
