# kube-devbox on Proxmox

This template clones the stock AlmaLinux 10 seed template and runs the shared
`devbox_common` role. The `kube-node` image clones the same seed. See
`kube-node/packer/proxmox/README.md` for how the seed is made.

## Build

1. Verify that the seed template exists. The build clones it.
2. Run `source ~/.kube-compute/proxmox` in the terminal. If the token has expired, run `kube-proxmox-login` first.
3. Copy `proxmox.auto.pkrvars.hcl.example` to `proxmox.auto.pkrvars.hcl`.
4. Set the node, the seed template ID and the bridge in that file. Do not set the Proxmox URL or the API token there.
5. Run `./build.sh`.

`build.sh` reads the Proxmox endpoint and token from `~/.kube-compute/`, the same as the `kube-node` build, then runs `packer init` and `packer build`.

The build VM must reach the template VM's address. The bridge name is an input.

## Notes

- The template has one disk: the system disk of the seed, 10 GB by default, on the storage of the seed. To change either, change the seed. The unit that creates a VM sets the final size. The build stops if the VM has another disk.
- If your `proxmox.auto.pkrvars.hcl` still sets `disk_datastore_id` or `build_disk_size`, delete those lines. They only applied to an extra, unused disk.
- The seed template must have a cloud-init drive and the QEMU guest agent. The clone keeps them. Each clone then takes its keys and launch inputs from cloud-init.
- The cloud-init drive of the template keeps the build public key. A clone accepts that key unless the launch overrides the SSH keys. See "Launch contract" in `kube-devbox/README.md`.
- The build removes the SSH host keys, the machine ID and the cloud-init state, so every clone makes its own.
- Nothing site-specific goes into the image. The tailnet tag, the allowed addresses and the SSH keys are launch-time inputs. See `kube-devbox/README.md`.
- A real build is run by the operator. The fixture tests only validate the template.
