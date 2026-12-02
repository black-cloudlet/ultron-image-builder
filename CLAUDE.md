# CLAUDE.md — jetson-image-builder

Provisioning and image pipeline for NVIDIA Jetson AGX Orin edge nodes running RHEL image mode
(bootc) in a disconnected environment. The project is **Ultron**: images are
`ultron-bootc-<layer>`, the top one also `ultron-bootc`, the ISO `ultron-<tag>.iso`. Read this whole file before touching anything.

**Two repos.** This one holds the image pipeline (`base/`, `bound-images/`, `kiosk/`,
`microshift/`, `services/`, `.github/workflows/`). The flashing-station tooling (`mirror.sh`, `install-offline.sh`, the
station-side flashing docs) lives in `black-cloudlet/jetson-installer-config`: different job,
different machines. This file describes both because they must agree on the L4T line, but only
the image pipeline is editable from here.

## What this project is

Edge AI nodes (image recognition inference) on Jetson AGX Orin. Nodes run fully disconnected
during missions and join the organisation's **air-gapped network** only between missions for
maintenance, upgrades and deployments. Nothing on a device or the flashing station ever
reaches the internet.

- RHEL 9.8 image mode (bootc), aarch64
- **MicroShift 4.20** is the only variant. A k3s variant was built by nothing and removed; it
  is in git history
- On the cluster: cert-manager, External Secrets, KServe (Standard mode), a Triton
  `ClusterServingRuntime`, a per-device CA published to every namespace, Valkey, MongoDB
  (Percona Server), PostgreSQL and RabbitMQ (one standalone pod each), from `services/`. Still
  to come: the first `InferenceService`
- Every container image physically bound into the OS image (zero network at first boot)
- A kiosk: a monitor on the Jetson's DisplayPort shows the frontend in Firefox, fullscreen. It
  must be on the Jetson itself (maintainer's requirement; a separate display box was offered and
  declined), and it stays Red Hat's documented setup, nothing custom (maintainer's call)

**Model serving is upstream KServe, not Red Hat's**: `microshift-ai-model-serving` is x86_64
only. KServe was removed once before (`bba9d10`, reason unrecorded).

### Hardware

| Part  | Role |
|-------|------|
| P3701 | System on Module — CPU/GPU/RAM (32 GB for the POC; larger SOM for production) |
| P3737 | Carrier board — I/O, networking, power |
| P3730 | The assembled Jetson AGX Orin Developer Kit (P3737 + P3701 + thermal solution) |

`flash.sh` targets are named after carrier + SOM, hence `p3737-0000-p3701-0000-*`.

### Three machines, three roles

```
┌──────────────────────────┐   ┌──────────────────────────────┐   ┌──────────────────────────┐
│ Online RHEL host         │   │ Flashing station (RHEL, x86) │   │ GitHub Actions (internet) │
│ subscription-registered  │   │ standalone, NO network        │   │ ubuntu-24.04-arm runners  │
│                          │   │                              │   │                          │
│ mirror.sh ──► USB key ───┼──►│ install-offline.sh           │   │ Containerfile ──► GHCR    │
│ (BaseOS+AppStream tars)  │   │ flash.sh …-qspi external     │   │ bootc-image-builder       │
└──────────────────────────┘   └──────────┬───────────────────┘   └──────────┬───────────────┘
                                          │ QSPI/UEFI only                    │ ISO / qcow2
                                          ▼                                   ▼
                               ┌──────────────────────────────────────────────────────────┐
                               │ Jetson AGX Orin: install from USB (ISO) onto the eMMC,   │
                               │ later `bootc switch/upgrade` from the air-gapped registry │
                               └──────────────────────────────────────────────────────────┘
```

## Decisions already made (do not reopen without a reason)

1. **Flashing station is RHEL, not Ubuntu.** Ubuntu + SDK Manager was evaluated and dropped.
   NVIDIA validates `flash.sh` only on Ubuntu; QSPI-only flashing works on RHEL and is
   confirmed on our hardware, but it is unsupported — say so in docs.
2. **RHEL 9.8 + JetPack 6.x, not RHEL 10.** Since 2026-11 Red Hat ships a GA RHEL 10.2 image
   too (`registry.redhat.io/nvidia/nvidia-jetpack-for-rhel10:7.2.1_6.12.0-211.72.1_…`, JetPack
   7.2.1, L4T r39.2.1, kmod built for 6.12; r39.2.1 supports our P3701-0000). Reviewed and
   deferred: MicroShift on RHEL 10.2 is 4.22 Technology Preview only (GA expected with 5.0),
   every node needs a QSPI re-flash from r39.2.1 (NVIDIA validates flashing only from Ubuntu
   22.04/24.04; QSPI-only from RHEL is untried on r39) and a reinstall, the kiosk's display fixes
   must be found again on GNOME's Wayland-only stack, and Triton needs a CUDA 13 tag. Revisit
   when MicroShift is GA on RHEL 10.
3. **QSPI-only flash, then RHEL bootc on the eMMC.** QSPI carries UEFI and boot firmware only;
   the anaconda ISO installs RHEL to `mmcblk0` (64 GB eMMC). Nothing from the BSP rootfs lands
   on the device. The working command:
   ```
   sudo ./flash.sh p3737-0000-p3701-0000-qspi external
   ```
   Not `jetson-agx-orin-devkit external` — that builds a recovery ramdisk and fails without a
   populated `rootfs/`. `external` is kept because it is what was confirmed; the UEFI boot order
   picks the boot device (ESC at the NVIDIA logo → Boot Maintenance Manager → Boot Options). If
   UEFI will not boot the eMMC, re-flash the QSPI with `internal` first.
   The eMMC is a real constraint: ~58 GiB usable, and poor endurance and latency under etcd's
   fsyncs and write-heavy PVCs. The upgrade path is an M.2 NVMe (`ignoredisk
   --only-use=nvme0n1`, larger root), worth doing before real apps and a model store land.
4. **Base image is Red Hat's GA JetPack-for-RHEL bootc image**, not `rhel-bootc` + NVIDIA RPMs:
   ```
   registry.redhat.io/nvidia/nvidia-jetpack-for-rhel9:6.2.3_5.14.0-687.58.1_102226125727
   ```
   JetPack 6.2.3, kernel `5.14.0-687.58.1.el9_8`, RHEL 9.8 throughout, L4T **R36.5.2**, bootc
   1.13.0 (run 7). Replaced the Konflux build `quay.io/…/rhel-98-bootc:6.2.2_…` (2026-11);
   pulled with the `RH_REGISTRY_*` login. The smoke test fails unless the L4T line is R36
   REVISION 5.x (decision 5). **No container toolkit**: Red Hat dropped
   `nvidia-container-toolkit-base` from every build after Konflux
   `6.2.2_…_090326003719` (bisected: `…_090326134659`, same day, is the first without), GA
   included, but still enables `nvidia-ctk.service` with `ConditionPathExists=/usr/bin/nvidia-ctk`,
   so without it the unit skips silently and no CDI spec exists. `base/` installs
   `nvidia-container-toolkit-base-1.20.0-1` (what that last build carried) from NVIDIA's repo,
   `gpgcheck` and `repo_gpgcheck` on, the repo file not left behind. The later Konflux 6.2.3
   builds are RHEL **9.9** userspace on a 9.8 kernel (`redhat.version-id=9.9`); not used.
   **CVEs wait for Red Hat's rebuilds** (the
   maintainer's call): bump the tag, never `dnf upgrade`. At the switch: grade D, 5 Critical,
   all fixed in RHEL already. Pin the full tag, never `latest`. Source:
   `gitlab.com/redhat/rhel/sst/orin-sidecar/rhel-jetpack-for-jetson-bootc`.
   Inspected on the quay 6.2.2 image (2026-09/10): **R36 REVISION 5.0**; the
   `nvidia-jetpack-for-rhel-9.8-*` packages, `nvidia-container-toolkit-base` (CDI, no
   `nvidia-container-cli`), `nvgpu.ko`, `nvidia-ctk.service` (writes `/etc/cdi/nvidia.yaml` at
   boot), `nvpmodel`, the console kargs, `podman`, `skopeo`, `subscription-manager`, and
   `/usr/libexec/bootc-base-imagectl` (no RPM owns it) with a `rechunk` verb. Built on
   `rhel9/rhel-bootc` 9.8, already rpm-ostree-chunked; NVIDIA's part sits on top unchunked.
   So our layers add no NVIDIA packages but the toolkit, and no CDI unit, kargs or `nvgpu.ko`
   guard.
5. **The BSP must match the image's L4T line**: flash the QSPI from **R36.5.x** (the staged
   R36.5.2 is fine), never r36.4.x — mismatched firmware and modules hang at boot.
6. **Builds run in GitHub Actions on `ubuntu-24.04-arm`, inside a UBI 9 container.** The
   runner gives native aarch64 (qemu is not viable), the container gives RHEL's
   podman, and `subscription-manager register` gives entitlement. The builder is untagged
   `ubi9/ubi` and follows RHEL 9: it registers first and disables `ubi.repo` before
   installing podman, because UBI's repos are a subset that once shipped a podman whose
   netavark required `aardvark-dns >= 3:1.17` with only `2:1.17.1` there (2026-11). A
   release lock on the builder would not reach a build anyway: inside one,
   subscription-manager runs in container mode and `dnf` takes `$releasever` from the image,
   RHEL's `9`, so run 5 (2026-11-11) put NetworkManager, bind and sos from 9.9 onto the 9.8
   base. `base/` writes `RHEL_VERSION` to `/etc/dnf/vars/releasever` after checking it is the
   vendor image's own `VERSION_ID`; every layer inherits it. The builder keeps RHEL's
   default signature policy: `registry.redhat.io` pulls (the vendor base, bib) must carry a
   Red Hat GPG signature, as the MicroShift layer's embeds already did under the vendor
   image's own policy. Images go to
   GHCR, then into the air-gapped registry by hand. Pattern from
   `redhat-et/edge-ai-image-pipelines` (Apache-2.0). The host's `/mnt` is mounted as
   `/scratch`, with `/var/lib/containers`, `/var/tmp` and the ISO output bound onto it — for
   space, and because on the container's overlayfs `/` podman loses the native overlay diff
   and every commit walks the rootfs (~20 of 24 build minutes). RHEL's `storage.conf` sets
   `metacopy=on`, which defeats it too, so the step strips it and fails unless `podman info`
   reports `Native Overlay Diff:true`.
7. **Five layers for microshift, one directory per Kubernetes variant.**
   - `base/Containerfile` republishes the pinned vendor image under our name, plus field
     tools (`tcpdump` and the like) and `jtop`.
   - `bound-images/Containerfile` adds the physically-bound-images machinery and the Edge
     Manager agent; its scripts and unit sit beside it.
     Published as `ultron-bootc-bound-images` from CI job `bound_images` (an underscore:
     `needs.bound-images` parses as a subtraction and resolves to nothing).
   - `kiosk/` adds GDM, GNOME Kiosk's script session, Firefox and the `kiosk` user. Shared,
     below the variant: nothing in it is about the cluster, so a service change never reinstalls
     it; a kiosk change does re-run MicroShift's install and image pulls (accepted: it changes
     rarely).
   - `microshift/` adds MicroShift, the device plugin and their images.
   - `services/` holds what runs on the cluster, one numbered kustomize root per component,
     with every image they name embedded.
   Service images sit **above** the variant layer so changing one does not re-run the
   MicroShift install and re-pull its nine images. Each layer is pushed as
   `ultron-bootc-<name>` and the next builds on its **digest**. CI is two reusable
   workflows (`build-image.yml`, `build-iso.yml`) plus `ultron.yml`, chaining base →
   bound-images → kiosk → microshift → services → ISO. The build context is the repo root. Every
   layer registers with subscription-manager, even `services/`, which installs no RPMs: one code path.
8. **NVIDIA BSP download stays manual** (documented in `README.md`). Scripting it was fragile.
9. **Every version is a GitHub repository variable** (Settings → Secrets and variables →
   Actions → Variables), the only place it is set: `ultron.yml` passes each as a build arg,
   the Containerfiles have no defaults and fail at first use without one (`${X:?}`), and
   `build-image.yml` fails a job whose build arg arrived empty before it registers.
   | Variable | Build arg | Used in |
   |---|---|---|
   | `JETPACK_IMAGE` | `BASE` | `base/Containerfile`, the vendor tag in full |
   | `RHEL_VERSION` | `RHEL_VERSION` | base's `releasever` lock (must equal the vendor image's release); its major for the `-for-rhel-N-` repos in `bound-images/Containerfile` and `microshift/`, `ksvalidator`, bib |
   | `NVIDIA_CTK_VERSION` | `NVCTK_VER` | base, `nvidia-container-toolkit-base` (`1.20.0-1` form) |
   | `JTOP_VERSION` | `JTOP_VER` | base, jetson-stats |
   | `ACM_VERSION` | `ACM_VER` | `bound-images/Containerfile` |
   | `MICROSHIFT_VERSION`, `NVIDIA_DEVICE_PLUGIN_VERSION` | `USHIFT_VER`, `NVIDIA_DEVICE_PLUGIN_VER` | `microshift/` |
   | `CERT_MANAGER_VERSION`, `EXTERNAL_SECRETS_VERSION`, `KSERVE_VERSION` | `CERT_MANAGER_VER`, `EXTERNAL_SECRETS_VER`, `KSERVE_VER` | `services/` |
   Bump `JETPACK_IMAGE` and `RHEL_VERSION` together; a mismatch fails the base build. Not a
   variable: the Triton tag (an `image:` in `040-triton-runtime/`), and the RHEL major in the
   builder's `ubi9/ubi` (a job container cannot be computed from a value).

## What is done and working

### Flashing station (`jetson-installer-config`)

- `mirror.sh` — on an **online, registered RHEL host**: a UBI container with the host's
  entitlement bind-mounted read-only runs `dnf reposync --download-metadata --newest-only` for
  BaseOS and AppStream and tars them into `dist/`. Flags: `-r 9|10`, `-A arch`, `-o dist`,
  `-m mirror`, `-c podman|docker`, `-a` all versions, `-z` gzip (off: RPMs are already
  compressed). An `rpm -K --nosignature` pre-check catches RPMs truncated by a full disk.
- `install-offline.sh` — **as root on the station**: extracts to `/srv/repos/{baseos,appstream}`,
  writes `offline.repo` (`file://`, `gpgcheck=1`), disables the subscription-manager plugin,
  installs `dtc cpp binutils usbutils lz4` (`-P` skips). Repos only.
- `README.md` — BSP links, extract, recovery mode, `flash.sh`, then UEFI's display hand-off
  to Never (the kiosk monitor stays black otherwise).

Both are idempotent and have been run end to end: station provisioned, devkit QSPI flashed.

### Image + ISO pipeline

- `base/Containerfile` — the pinned vendor image, the 9.8 `releasever` lock, the container
  toolkit (decision 4), field tools, `jtop` and `bootc container lint`. Its smoke test checks the vendor
  image: `skopeo`, `podman`, and `lvm2` (root is on an LV and LVMS needs `vgs`; nothing here
  installs it); and that `nvidia-ctk.service`'s `ConditionPathExists` binary exists and it and
  `nvidia-cdi-refresh.{path,service}` are enabled, as on the last vendor build with the toolkit.
  - Field tools (a node has no repo and a read-only `/usr`): `tcpdump`, `mtr`, `nmap-ncat`,
    `pciutils`, `strace`, `sysstat`, `tmux`, `usbutils`; `bind-utils`, `ethtool`, `lsof`,
    `NetworkManager-tui`, `psmisc` and `sos` come with the vendor image, listed so a bump cannot
    drop them. ~12 MiB. `sar` logs to `/var/log/sa` every 10 min for 28 days (RHEL's preset).
    Not added: `htop`/`iftop` (EPEL), `tshark`, `nvme-cli` (with the NVMe).
  - `jetson-stats` (`jtop`, pinned `JTOP_VER`) via `pip3 install --prefix=/usr`
    `--only-binary=:all:` (the sdist's `setup.py` would install the
    unit and `groupadd jtop` itself, as root, in the build). `python3-pip` comes from RHEL repos, so the layer needs
    entitlement. `jtop` is a client of `jtop.service` (`/run/jtop.sock`). The wheel ships
    the unit only as a template (`/usr/share/jetson_stats/`) saying `/usr/local/bin/jtop`, and
    root's first `jtop` copies it into `/etc/systemd/system` when none is there: on hardware
    that unit sat in `activating` forever. The build fixes the template's path and installs it
    as `/etc/systemd/system/jtop.service`, enabled: in `/etc` because that is the path jtop
    checks (a symlink there to `/usr/lib` is `bad` to systemd). The smoke test fails unless the
    unit's `ExecStart` binary is executable. The service then keeps its settings
    (`config.json`, the stored `jetson_clocks` state) in `sys.base_prefix + /local/jtop`,
    creating it on start: `/usr/local/jtop`. **`/usr/local` here is a plain directory in the
    read-only `/usr`**, not a link to `/var/usrlocal` (the start died with `EROFS` on
    hardware), so the build links `/usr/local/jtop` → `/var/lib/jtop`, which `tmpfiles.d`
    creates; the build fails if `/usr/local` ever becomes a link, and the smoke test asks jtop
    for the folder and expects it under `/var`. Whether `jtop` reaches the driver is unverified.
- `bound-images/Containerfile` — `FROM` that via `ARG BASE_IMAGE`:
  - `embed_image.sh`, `copy_embedded_images.sh` and `copy-embedded-images.service`, `COPY`d
    from beside it in `bound-images/`.
  - `flightctl-agent` from `rhacm-${ACM_VER}-for-rhel-9-$(uname -m)-rpms`
    (`ACM_VER=2.15`, match the hub), no weak deps. Drop-ins key both
    the agent and `bootc-fetch-apply-updates.service` on `/etc/flightctl/config.yaml`: agent
    idle and bootc upgrading before enrollment, the reverse after. Idle is `inactive`, not
    failed (seen on hardware). Greenboot is on the node anyway (`microshift-greenboot`), and
    the package's required check waits 150 s for the agent to be active: unguarded, every
    upgrade failed it, rebooted twice and rolled back. The build inserts
    `[ -f /etc/flightctl/config.yaml ] || exit 0` as its second line (exactly one check
    script, or the build fails); the smoke test runs it and fails unless it passes at once.
  Its smoke test fails if this layer has an image cache: anything here is paid by every variant.
- `bound-images/`'s scripts — adapted from `redhat-et/edge-ai-image-pipelines`. Cache is
  `/usr/lib/containers-image-cache` with `mapping.txt` (reference → sha), copied into
  containers-storage once per boot by `copy-embedded-images.service` (a oneshot `Requires=`d by
  microshift.service, not an `ExecStartPre=`, so it runs once per boot). No
  `network-online.target`: the copy is local, and waiting for a carrier would stall every boot.
  - `embed_image.sh` splits `repo:tag@sha256:…` references, which skopeo rejects, and skips a
    reference already cached. Nothing dedupes across layers: re-embedding an image one layer
    down ships it twice.
  - Copies use `--multi-arch=system`: only aarch64 is stored. A reference pinned to a
    manifest-list digest still resolves, because containers-storage looks up by name first.
  - Hardlinking duplicate blobs was tried and removed: `/usr` is ostree, already
    content-addressed on the node.
  - `copy_embedded_images.sh` removes images a previous OS version put in containers-storage
    and this one no longer names, tracked in `/var/lib/physically-bound-images/applied.txt`.
    Otherwise the first thing to prune would be kubelet's image GC at 85% disk, deleting
    exactly the images there is no registry to re-pull. Prune runs before copy; an image still
    held by a container stays on the list for next boot; failures are logged, never fatal.
  - **Pinned in CRI-O** (`microshift/crio.conf.d/20-pinned-images.conf`): kubelet's image GC and
    disk-pressure reclaim skip embedded images (an unused Triton would otherwise be gone until
    the next boot); the prune still removes them, since podman ignores CRI-O pins. Registry
    prefixes for every layer (`docker.io`, `ghcr.io/external-secrets`, `nvcr.io`, `quay.io`,
    `registry.access.redhat.com`, `registry.redhat.io`), `services/` included. GHCR by repository only: our OS images live
    there, and anything pulled from it would never be collected. **One list**: a second drop-in
    replaces it, so a new registry goes in this file. **Never pin a pulled image**: nothing
    would delete it. So no `registries.conf` mirror for a pinned registry, and air-gapped app
    layers embed from `<registry>/embedded/*`, pull from `<registry>/apps/*`. Both smoke tests
    check every `mapping.txt` reference against `crio config`. GC thresholds are untouched.
- `kiosk/Containerfile` — **its display fixes were found on hardware by hand (jetson-1,
  2026-11); the image with them is unbuilt.** Red Hat's
  documented kiosk, kept deliberately plain, plus fixes for gaps in the vendor image (below):
  `dnf install gdm gnome-kiosk-script-session firefox
  dejavu-sans-fonts` (DejaVu covers Hebrew), `systemctl enable gdm`, `set-default
  graphical.target`. **No autologin**: GDM's login screen asks for `kiosk`'s password (the
  maintainer's call). The password is **in the image**, not the kickstart (the maintainer's
  call, knowing every registry holding the image then holds the hash): the build gets `JETSON_KIOSK_PASSWORD_HASH` as a `podman build --secret`, rejects an
  empty, whitespace or non-crypt value as the layer's first step, and stores it
  `/usr/lib/jetson-kiosk/password-hash`, `0600`. A `systemd-sysusers.service` drop-in
  (`LoadCredential=passwd.hashed-password.kiosk:…`; RHEL's unit loads only root's) hands it to
  sysusers, which sets it when it **creates** `kiosk` (UID 1500: a regular user like any GDM
  login, above `cloudlet`; a shell, because GDM starts the session through it) and never touches
  an existing user. So the first boot sets it, a node `bootc switch`ed onto the image gets it
  too, a later hash in a new image reaches no installed node, and a `passwd kiosk` on a node is
  never undone. The credential is systemd ≥ 249 (RHEL 9 has 252); seen working on 255 only.
  `sshd_config.d/40-jetson-kiosk.conf` says `DenyUsers kiosk`: RHEL's sshd takes passwords, and
  the screen password must not open a shell over the network. **No way out** (asked for by the
  maintainer; all configuration): `/etc/pam.d/login` gets `pam_succeed_if.so user != kiosk` as
  its first `account` line, so the text consoles (Ctrl-Alt-Fn) and the serial `ttyTCU0` refuse
  `kiosk` while `cloudlet` still logs in there; GDM uses `gdm-password`, untouched. First,
  because a `sufficient` line in an included stack would end it early (RHEL's `system-auth`
  account has none today). `nologin` as the shell was not an option: GDM starts the session
  through it. `/usr/share/polkit-1/rules.d/10-jetson-kiosk.rules` answers NO to every polkit
  action for `kiosk` (an active local session may otherwise reboot, change system network
  settings, `pkexec`); `10-` so it is the first rule by name across `/etc` and `/usr/share`,
  which is the order polkit asks them in. `kiosk` is in its own group and `video` (the GPU
  nodes, below), so no `sudo`.
  Not done: a confined SELinux user (`user_u`, `user_exec_content` off) would also stop it
  running what it downloads, but whether a confined user can open the Tegra display and GPU
  nodes is unknown, and `kiosk` exists only from first boot; revisit after hardware. Code
  running as `kiosk` still has the node's network, and can fill `/var`. `tmpfiles.d` creates
  its home, links
  `~/.local/bin/gnome-kiosk-script` (what `gnome-kiosk-script` execs) to
  `/usr/libexec/jetson-kiosk/gnome-kiosk-script`, writes
  `/var/lib/AccountsService/users/kiosk` with `Session=gnome-kiosk-script`, and marks
  `cloudlet` `SystemAccount=true` so the login screen lists only `kiosk`: all `/var`, which the
  image does not deploy. Still one tap (or Enter) on `kiosk` before the password: GNOME Shell
  40's greeter never selects a lone user itself (`loginDialog.js`), and `disable-user-list`
  asks for a username instead; skipping it needs greeter code. **Branding**:
  `kiosk/login-logo.png` replaces Red Hat's logo through `/etc/dconf/db/gdm.d/10-jetson-kiosk-logo`
  and a build-time `dconf update` (Red Hat's is only a schema default, gdm's
  `org.gnome.login-screen.gschema.override`; drawn at the file's own pixel size), and
  `kiosk/avatar.png` is `kiosk`'s picture via `Icon=` in the AccountsService file; both land in
  `/usr/share/jetson-kiosk/`, PNG only. Both come from `cloudlet-logo-light-bg.svg` (not in
  the repo): the logo with the wordmark recoloured `#FFFFFF`/`#C9D1CF` for the greeter's dark
  grey (the original's near-black text vanished there), padding trimmed, 56 px tall. The avatar
  is the unit emblem (a 1920² PNG with transparent corners) at 236 px on a white 256×256
  square: full size, its black ring sat on GNOME's circle crop and met the dark grey.
  **Background** (the maintainer's request; the one package file this layer rewrites): GNOME 40
  has no setting for it, only the theme's `#lockDialogGroup { background-color: #282828 }`
  inside `/usr/share/gnome-shell/gnome-shell-theme.gresource`. A throwaway `shell-theme` stage
  (`FROM kiosk`, installs `glib2-devel` for `gresource`/`glib-compile-resources`) runs
  `kiosk/shell-theme.sh`: extracts every file, appends `kiosk/login-background.css` to
  `gnome-shell.css` (last, so it wins), recompiles uncompressed, and fails unless the stock CSS
  has `#lockDialogGroup`, the file list is unchanged and the CSS ends with ours; the final stage
  `COPY --from`s only the result. `rpm -V gnome-shell` flags the file. `kiosk/login-background.png`
  is the maintainer's 1920×1080 brand backdrop with its centre cloud and `CLOUDLET | MAMRAM`
  removed (masked against a 61 px median and filled harmonically, so the glows' bands survive):
  the user list sits in the centre and the logo at the bottom. `background-size: cover`. The build deletes every other session file: GDM pulls in GNOME Shell's
  (`gnome.desktop`, `gnome-wayland.desktop`), which the login screen's session menu would offer
  as a full desktop. RHEL 9's kiosk session is `gnome-kiosk-script`, not the newer
  `gnome-kiosk-script-wayland`: the first dispatch (run 40) failed on exactly that. The package
  ships it in both `wayland-sessions` and `xsessions` under that one name, which GDM treats as
  one session (Wayland preferred); the smoke test compares names, not files (run 41). Once logged in, the session stays until reboot: GNOME Kiosk has no
  screen lock, and idle lock was offered and declined (custom code). The script sources
  `/etc/jetson-kiosk.conf` and loops: wait
  for any DRM connector `connected` (sysfs, every 2 s; no monitor, no Firefox decoding video),
  wait until `KIOSK_URL` answers anything but a 5xx (`curl -k`, reachability only), run
  `firefox --kiosk` in the background and kill it after 10 s without a monitor, then restart
  after 1 s, or with back-off (2, 4 … 60 s) when Firefox died on its own within a minute. A
  `while` loop rather than the template's `exec "$0"`, so the back-off survives a restart.
  Rendering is the defaults: GPU where the drivers allow, unmetered against Triton.
  - **The vendor image has the display stack** (inspected 2026-10-21): `nvidia.ko`,
    `nvidia-modeset.ko`, `nvidia-drm.ko` under `updates/opensrc-disp/`, `nvidia-drm modeset=1
    fbdev=1`, NVIDIA's EGL vendor file, `libnvidia-egl-gbm`, `libnvidia-egl-wayland`,
    `gbm/nvidia-drm_gbm.so`, and an Xorg `nvidia_drv.so` (Xorg itself comes in with `gdm`; it
    ran on hardware). `load-nvidia-drm.service` is `WantedBy=graphical.target` and the vendor sets
    `multi-user.target`, so the display driver loads only because this layer switches the
    target. Video decode is CPU either way (no VA-API on Tegra).
  - **Display fixes, found on hardware** (jetson-1, 2026-11; each removed alone brought its
    failure back). Gaps in the vendor image, worth a Red Hat case, not features:
    - **Firmware, not the image:** UEFI's *SOC Display Hand-Off Mode* must be **Never** (ESC →
      Device Manager → NVIDIA Configuration → Boot Configuration; a UEFI variable in QSPI). The
      Jetson default, Auto, leaves UEFI's picture running when a monitor is connected at boot,
      and the image's driver cannot take it over: "Input Signal Not Found" after GRUB, with
      `NVRM_RPC_DCE: Failed RM ctrl call` for `0x731341` (DP AUX) and `0x731343` (link
      training). Plugged in after boot it worked. A step after every QSPI flash (installer
      `README.md` §5; the flash resets it). Not the cause:
      the display firmware, QSPI layout and DTBs are byte-identical in R36.5.0 and R36.5.2.
    - `libEGL_nvidia.so.0` is in `/usr/lib64/tegra-egl`, outside the loader path; the vendor
      ships `tegra-egl/ld.so.conf` but never links it. Without it glvnd hands out Mesa's EGL,
      mutter says `The GPU /dev/dri/card1 chosen as primary is not supported by EGL` and GDM
      falls back to X. Linked into `/etc/ld.so.conf.d`, `ldconfig` at build.
    - GDM's `61-gdm.rules` writes `WaylandEnable=false` for any NVIDIA driver without
      `nvidia-sleep.sh`, which Tegra has not: masked in `/etc/udev/rules.d`.
    - `gdm` and `kiosk` in `video` (sysusers `m`): `nvmap`, `nvhost-*` and `nvgpu/*` are
      `root:video 0660`, as on NVIDIA's own Ubuntu (`99-tegra-devices.rules`).
    - SELinux module `jetson-gpu` (`kiosk/jetson-gpu.cil`, `semodule -n -i` at build; a module
      is named after its file, and jetson-1's hand-made one is `jetson-root`): those nodes are
      `device_t` and the login screen (`xdm_t`) is denied them; labelled `dri_device_t`. The
      session runs unconfined.
    - A `gdm.service` drop-in `restorecon`s `/dev/nvidia-modeset` first: NVIDIA's udev rule
      `mknod`s it, so it is `device_t` every boot though the policy says
      `xserver_misc_device_t`.
    - `sleep`, `suspend`, `hibernate`, `hybrid-sleep` targets masked: GNOME's login screen may
      suspend on idle, and a suspended node stops MicroShift. Blanking is left at GNOME's
      default (the maintainer's call).
    - **GPU rail-gating off** (`kiosk/gpu-railgate.rules`, udev): an idle GPU powers off
      (tegrastats `GR3D_FREQ 0%@[0,0]`) and the next frame waits for it, so the login screen's
      pointer stalled over the user entry (jetson-1, 2026-11; a `min_freq` floor did not help).
      Inferred, not proven: no hand test of `railgate_enable` = 0 was reported. Node-wide,
      ~0.4 W. `railgate_enable`, not `power/control`, which nvpmodel writes (unchecked here).
      Unbuilt.
  - **Input**: `usbhid`, `hid-generic`, `evdev` built in; `hid-multitouch`, `wacom`, `hid-elan`
    as modules, so USB keyboards, mice and HID touch screens work through libinput; non-HID
    touch controllers (`CONFIG_INPUT_TOUCHSCREEN` off) do not. Layout `us` from the kickstart.
    No on-screen keyboard in the session (GNOME Kiosk and Firefox have none): a touch-only
    screen needs the frontend's own. Whether GDM's login screen offers one on touch is unverified.
  - `/etc/jetson-kiosk.conf`: `KIOSK_URL`, a **placeholder** (`http://jetson-1.cloudlet.local/`)
    until the frontend's Route host is known. It resolves only through the network's DNS since
    the `%post` `/etc/hosts` line went; the real host must resolve with the cable out. HTTPS
    needs the signing CA in `/etc/pki/ca-trust/source/anchors`: RHEL's Firefox reads the system
    trust via p11-kit.
  - `/etc/firefox/policies/policies.json`: no updates, telemetry, studies, safe-browsing or
    OpenH264 downloads; no disk cache; no crash-restore page; `WebsiteFilter` blocks
    `file:///*` (a file picker would otherwise browse the disk; uploads through
    `<input type=file>` still work, which is the frontend's business); no devtools,
    `about:config`, private windows; no troubleshoot mode, profile refresh, `about:support`,
    printing (its dialog has a file chooser) or extension installs. `about:preferences` has no
    route in kiosk mode (no menu, no shortcut; web content cannot navigate to it), so it is not
    filtered. JSON has no comments, so the why is in the Containerfile.
  - What the frontend must live with: **no H.264** (no decoder in RHEL's Firefox offline), no
    CDN or web fonts, and reconnecting its own streams.
  - **Tried and dropped as too complicated** (branch history): a custom `jetson-kiosk.service`
    on tty1 instead of GDM, with CPU/memory caps; a GPU variant with GNOME Kiosk as a bare
    Wayland compositor and a smoke test requiring NVIDIA's EGL/GBM (`a4607a1`). Go back to one
    only for a measured reason. The CPU-only variant (Xorg `modesetting`, no acceleration,
    custom service) is kept as branch `claude/kiosk-xorg-cpu` (`9ba1b12`); not needed since
    GDM runs Wayland on NVIDIA's EGL on hardware with the fixes above.
  - Smoke test: default target `graphical.target` and `display-manager.service` → gdm; then it
    reads the hash file the drop-in names, fails unless it is `0600`, runs `systemd-sysusers`
    with it as the credential and `systemd-tmpfiles --create` in the throwaway test container,
    as a boot would, and checks `kiosk` exists with that hash in `/etc/shadow`, the
    AccountsService session is the only session file the login screen offers, the logo
    `DCONF_PROFILE=gdm dconf read` returns, the `Icon=` and the last `url(file://…)` in the
    theme resource are PNGs in `/usr/share/jetson-kiosk` (a stale database reads empty; a
    reinstalled theme names none), the linked
    script is executable and parses,
    `gnome-kiosk-script` still execs `~/.local/bin/gnome-kiosk-script`, `sshd_config` still
    includes `sshd_config.d` (else `DenyUsers` is ignored silently), no terminal emulator or
    file manager got pulled in, `kiosk` has no group but its own and `video`, `gdm` is in
    `video`, the loader cache has the library NVIDIA's EGL vendor file names, `matchpathcon`
    gives `dri_device_t` for `nvmap`, `nvhost-*` and `nvgpu/*`, `/etc/pam.d/login`'s first
    `account` line refuses `kiosk`, `10-jetson-kiosk.rules` is the first polkit rule by name,
    no other udev rule or nvpmodel config writes `railgate_enable`, and the policy parses.
    Locally: the hash step against good, missing, empty, plaintext and multi-line input; sysusers
    with the credential and tmpfiles against a scratch root (the hash reaches `shadow`; an
    existing `kiosk` keeps its password; escapes expand, link lands), and the
    script against a fake DRM sysfs, stub Firefoxes and a local server: no monitor → nothing;
    plug → Firefox in 1 s; unplug → SIGTERM 10 s later; replug → back; a Firefox that exits at
    once → restarts after 2, 4, 8, 16 s.
- `microshift/Containerfile` — MicroShift 4.20 from `rhocp-4.20-for-rhel-9-aarch64-rpms` +
  `fast-datapath-for-rhel-9-aarch64-rpms` (`dnsmasq firewalld jq microshift
  microshift-release-info openshift-clients`; `oc` is in `openshift-clients`), firewall rules (trusted: `10.42.0.0/16`,
  `10.43.0.0/16`, `169.254.169.1`; public: 22, 443, 6443), `microshift-make-rshared.service`,
  the node IP on `lo` (below), every MicroShift image embedded with a `microshift.service.d`
  drop-in ordering the copy first, and the NVIDIA device plugin:
  - `nvidia-ctk runtime configure --runtime=crio --set-as-default` →
    `/etc/crio/crio.conf.d/99-nvidia.toml`.
  - `microshift/manifests/` → `/usr/lib/microshift/manifests`: kustomization, a ConfigMap with
    **GPU time slicing** (4 replicas of `nvidia.com/gpu`), and a patch mounting it via
    `CONFIG_FILE`; only
    `nvidia-device-plugin.yml` is curl'd. One iGPU means one GPU pod without slicing. No memory
    isolation between replicas, so the count is a claim about the SOM's RAM; 1 disables it.
    `renameByDefault` stays off, so the resource is plain `nvidia.com/gpu`.
    `deviceIDStrategy: index`: the default `uuid` hands the runtime `tegra`, which its csv
    mode refuses, and no GPU container starts (seen on hardware). The smoke test fails if
    the container sets `DEVICE_ID_STRATEGY`, which would override it.
  - A second patch sets the container's `seLinuxOptions.type: spc_t`. As `container_t`,
    SELinux denies the connect to `kubelet.sock` and the plugin loops on `Could not register
    device plugin: context deadline exceeded` (seen on hardware). Capabilities stay dropped.
    No SCC: OpenShift's apiserver skips SCC admission in `kube-system` (run-level 0 by name),
    which is also why upstream's hostPath is admitted. Moving the plugin out needs one.
  - The smoke test checks how the render is **wired** (one container, `CONFIG_FILE` into a
    mounted ConfigMap with a replica count, `/var/lib/kubelet/device-plugins` mounted), never
    upstream field names: those change between tags and broke an earlier version of the check.
  - No `microshift-gitops` (removed). Images go into the main store, not an additional store:
    images pulled later would reuse its layers, and an upgrade that drops one breaks them
    (RHEL-75827, still open 2026-10; the `dir:` copy with `mapping.txt` is the workaround
    written on it). **No `dnf upgrade`**: it could pull a kernel the Tegra kmod was not built
    for. `--enablerepo`, not `dnf config-manager`. Units are `COPY <<'EOF'` heredocs; RHEL 9's
    podman parses them.
- `microshift/manifest-images.sh` — prints every image the given manifest roots name, rendered
  with `oc kustomize` (release-info lists only the control plane, and `images:` transformers
  defeat a grep). The build embeds what it prints; `services/` uses it too.
- `services/Containerfile` — ten numbered roots under `/usr/lib/microshift/manifests.d/`, plus
  every image they name. MicroShift **sorts** the roots and applies each with the equivalent of
  `kubectl apply -k`, retrying a failing one **every 10 s for 10 minutes**
  (`pkg/kustomize/kustomize.go`) — that is the ordering and what covers a CRD not yet served.
  **Manifests live in `/usr/lib`, never `/etc`** (MicroShift's own split: `/etc` for what a
  management system puts on a node, `/usr/lib` for what the image embeds). `/etc` is node state
  merged on upgrade, so a manifest once edited on a node keeps that version past every later
  image, and can name an image no longer embedded. Order is unchanged: MicroShift reads
  `/usr/lib/…/manifests`, `/usr/lib/…/manifests.d/*`, then the `/etc` pair. The `/etc` pair
  stays the place for a deliberate per-node override. Red Hat's optional RPMs (`microshift-olm`
  and the like) put `00N-microshift-*` roots in the same `manifests.d`; none is installed. One
  would be embedded by `services/` and held to its smoke test's rules, which it likely fails
  (resource ratios). MicroShift's **config** has no `/usr` path (`/etc/microshift/config.yaml`
  and `config.d` only), so `config.d/` stays in `/etc`; `ostree admin config-diff` shows a node
  that drifted.
  - `010-cert-manager/` — upstream static manifest (`CERT_MANAGER_VER`, v1.21.2), patched for
    resources only. KServe's webhook certificate comes from it.
  - `015-device-ca/` — the node's own CA. Self-signed `Issuer` `device-ca-bootstrap` →
    `Certificate` `device-ca` (`isCA`, ECDSA P-256, 87600h, **`rotationPolicy: Never`**:
    renewal keeps the key so old leaves and stale bundles still verify; cert-manager's default
    became `Always` in v1.18) → `ClusterIssuer` `device-ca`. All in `cert-manager`, the
    controller's `--cluster-resource-namespace`. The key is generated on the node, lives in
    etcd, survives reboots and upgrades, and is never in the image: two nodes from one ISO have
    different CAs, with the same CN (no per-device hostname yet). Beside `010`: it needs only
    cert-manager's webhook, which `030` waits on anyway for KServe's Certificates.
  - `020-external-secrets/` — upstream manifest (`EXTERNAL_SECRETS_VER`, v1.2.0; image on
    `ghcr.io` from v1.1, `oci.external-secrets.io` before):
    - Each Deployment's patch deletes the `runAsUser: 1000` upstream pins (restricted-v2 assigns
      a UID from the namespace range and refuses a pinned one) and adds resources.
      `runAsNonRoot: true` stays.
    - Moved from `default` to namespace `external-secrets-operator` via `namespace.yaml` and
      a `namespace:` line. The transformer misses three namespaces inside container args
      (`--service-namespace`, `--secret-namespace`, `--dns-name=…<ns>.svc`), so those are JSON
      patches, each guarded by a `test` op. Getting one wrong leaves the webhook without a
      valid certificate, and no ExternalSecret can be created.
    - The strategic-merge patches still say `namespace: default`: patches run before the
      namespace transformer.
    - **Generic targets on** (`controller-args.yaml` appends `--unsafe-allow-generic-targets`,
      `generic-targets.yaml` a ClusterRole writing ConfigMaps, as the chart's
      `genericTargets.enabled`): an ExternalSecret may write a ConfigMap. Needs ESO ≥ v1.0
      (`target.manifest`); the flag without the role is an error in every namespace.
    - No external store yet, so what it reads from is unsettled.
  - `025-device-ca-bundle/` — ConfigMap `device-ca-bundle` (key `ca.crt`) in every namespace. **Two
    hops**, because ESO's Kubernetes provider reads a Secret whole and a `ClusterSecretStore` can
    be named from any namespace: one able to read `device-ca` would hand anyone with
    ExternalSecret rights `tls.key`.
    - `public-copy.yaml`: in `cert-manager`, SA + Role (`get`, `resourceNames: [device-ca]`) +
      namespaced `SecretStore` + ExternalSecret copying `tls.crt` (not `ca.crt`: that becomes an
      org root if one ever signs this CA) to Secret `device-ca-public`.
    - `distribute.yaml`: SA + Role (`get`, `resourceNames: [device-ca-public]`) +
      `ClusterSecretStore` (no `conditions`; harmless, it only reaches the public copy) +
      `ClusterExternalSecret` (`namespaceSelectors: [{}]`, every namespace incl. future ones,
      `target.manifest` ConfigMap).
    - Both stores reach the API at `kubernetes.default`, verified with `kube-root-ca.crt`. No
      rule for `selfsubjectrulesreviews` (store validation): `system:basic-user` grants it,
      and a Role could not (cluster-scoped). Validation accepts a `resourceNames` rule.
    - `025`, not beside `015`: its kinds are ESO's. MicroShift applies roots **one at a time**
      and gives up on one after the 10 minutes, never returning until it restarts, so before
      `020` it would stall every first boot 10 minutes and then never apply. **A root sorts
      after everything it needs.**
    - Rejected: **trust-manager** (the purpose-built tool) ships only as a Helm chart, so a new
      tool in the build and another image; ESO is already here.
  - `030-kserve/` — upstream `kserve.yaml` (`KSERVE_VER`, v0.20.0; v0.21.0 had no release
    assets and adds a DaemonSet with no nodeSelector). `kserve-cluster-resources.yaml` is not
    fetched: fourteen runtimes' images would be embedded. Only `kserve-controller-manager`
    runs; its manager is patched to `imagePullPolicy: IfNotPresent` (upstream says `Always`,
    which was ErrImagePull on hardware with the image embedded). Deleted, which also keeps their images out: `llmisvc-controller-manager` (LLM
    serving, pins `runAsUser: 1000`), both local-model-cache workloads (off; the agent mounts a
    hostPath), and the `ClusterStorageContainer` (only downloading URIs use it). Their CRDs and
    webhooks stay; each matches only its own kinds.
    `inferenceservice-config.yaml` rewrites three JSON keys whole: `deploy` → `Standard`,
    `ingress` → `disableIngressCreation: true`, and `storageInitializer` → qualified image,
    1:1 / 1:4, **no `uidModelcar`** (KServe sets it as `runAsUser` on the modelcar sidecar and
    `kserve-container`, and restricted-v2 refuses 1010; unset, the pod gets one UID, which the
    sidecar's `/proc/<pid>/root` needs). A modelcar image needs `sh`, `ln`, `sleep` and a
    non-empty `/models`. `namespace.yaml` keeps upstream's `control-plane` label, which the pod
    mutator skips, so no InferenceService may live in `kserve`. No Pod Security labels: one was
    tried and removed, since it only differs from restricted-v2 once a wider SCC is granted.
  - `040-triton-runtime/` — `triton-igpu`: `-py3-igpu` image (`25.02`, **unverified against
    JetPack 6.2.3**), one `nvidia.com/gpu`, no `runAsUser`, restricted security context
    spelled out, 8Gi 1:1, CPU 1 → 4, TensorRT and ONNX. Pod-wide settings such as
    `supplementalGroups` go on the InferenceService. Plans load only in this image's TensorRT:
    build them with its `trtexec` on an Orin, and rebuild when the tag moves.
  - `050-valkey/` — **checked locally, not dispatched, not on hardware.** Locally, before
    the rebase onto the `/usr/lib` move and the device CA: the full smoke test against this
    root (kustomize 5.4.3 standing in for `oc`) and Valkey 9.1.1 built from source with that
    day's `valkey.conf` and `users.acl` (`NOAUTH`, the probe user, `NOPERM`, `WRONGPASS`,
    `LOADING`, a SIGTERM save surviving a restart). Since TLS and the generated passwords:
    `render-acl.sh` under `bash --posix` (the image's `sh` is BusyBox 1.37 `ash`, which has
    `pipefail`; dash, the local `sh`, has not) against good, missing, empty and misnamed
    password files, none at all, a template user without one, and a `sha256sum` that fails
    or prints garbage; the smoke test's valkey and restricted-v2/resources/pull-policy
    sections against a Python stand-in for the render, with twenty-four broken variants each
    caught. Never run:
    Valkey with this TLS config, `tls-auto-reload-interval`, the init container, ESO's
    generator and `CreatedOnce` under MicroShift's re-apply, the `ClusterSecretStore`'s
    conditions, the arm64 image, topolvm's fsGroup, cert-manager issuing.
    Our own manifests (no upstream to curl, so no version ARG: the tag in `valkey.yaml` is the
    pin), namespace `valkey`. One `StatefulSet` replica,
    `docker.io/valkey/valkey:9.1.1-alpine3.24` (alpine for the eMMC: every image is paid for
    twice). Red Hat's hardened `registry.access.redhat.com/hi/valkey` was looked at
    (2026-11-14) and set aside for now: arm64, with `sh`, `grep` and `valkey-cli`, but 9.0.x
    only (9.0.7), which has no `tls-auto-reload-interval`; switching needs a 9.1 stream or
    another answer to renewal (the CRI-O pin for `registry.access.redhat.com/*` is there since
    PostgreSQL).
    A ClusterIP `Service` `valkey` for clients and a headless `valkey-headless`, the
    StatefulSet's `serviceName`, which gives the pod its own name. Nothing outside the pod
    network reaches 6379 (the firewall opens only 22, 443, 6443). 512Mi 1:1, CPU 100m → 400m,
    and `maxmemory 256mb` (half: a snapshot forks and copy-on-write can touch every page, and
    the container is OOM-killed at its limit); `noeviction`, a data store. 1Gi PVC on the
    default StorageClass (topolvm). RDB only, `save 3600 1 300 100`, no AOF: the eMMC has poor
    endurance; SIGTERM saves first, inside the default 30 s grace period. restricted-v2 as
    everywhere (no `runAsUser`; `command:` skips the image entrypoint, which only exists to
    drop root). Secret volumes are `0444`: the SCC assigns the UID, and `0440` would read only
    through an fsGroup another SCC might not set. Sorts after `010`/`015` (its Certificate)
    and `020` (its passwords are ESO kinds); the pod waits for both kinds of Secret.
    **TLS only** (`port 0`, `tls-port 6379`): `certificate.yaml` asks the `device-ca`
    ClusterIssuer for Secret `valkey-tls`, ECDSA P-256, `server auth`, naming both Services in
    every short form and the pod's headless name; cert-manager's default 90 days, renewed in
    place 30 days before expiry. Valkey 9.1 rereads changed files every
    `tls-auto-reload-interval 3600` s (new in 9.1: absent from 9.0 and 8.1, so a tag below
    9.1 refuses to start). `tls-auth-clients no`: passwords authenticate, and
    `tls-ca-cert-file` points at the Secret's `ca.crt` only because Valkey requires one.
    Clients verify with the `ca-bundle` ConfigMap `025` puts in their namespace (key `ca.crt`)
    against `valkey.valkey.svc.cluster.local`. The probes use `--tls --insecure` over
    127.0.0.1, which no certificate names; they ask only whether the server answers.
    **Access control is an ACL file, not `requirepass`**, and its passwords are **generated
    on the node**: never in git, the image or a registry, different on every node, and no
    build secret. Four users: `default` **off** (leave the line out and Valkey makes its
    own, open one: an unauthenticated write works); `root`, everything; `app`, everything but
    `-@admin` (no `CONFIG`, `ACL`, `SHUTDOWN`, `DEBUG`, `MONITOR`, `REPLICAOF`, `SAVE`: the
    maintainer asked for a root user, so the application one lost what only root should do);
    and `probe`, `nopass` and `+ping` only, which the probes log in as (a bare `ping` gets
    `NOAUTH`); they pipe through `grep PONG` because a server still loading answers
    `LOADING`, not an error exit. `valkey.conf` may not also hold `user` lines, and keeps
    `protected-mode` on: with an open default user it still refuses non-loopback clients.
    - `passwords.yaml`: ESO `Password` generator (64 characters, no symbols so it goes into
      URLs and shells unquoted, `allowRepeat: true`: 64 characters ask for 16 digits and
      without repeats there are 10, so the generator fails and the pod never starts) behind
      two ExternalSecrets with **`refreshPolicy: CreatedOnce`** and **`creationPolicy:
      Orphan`**, Secrets `valkey-app-password` and `valkey-root-password` (key `password`).
      Written at first boot, kept in etcd across reboots and upgrades though MicroShift
      re-applies the root. Orphan: no owner reference, so a later image that renames or drops
      an ExternalSecret cannot cascade-delete a password and have a new one generated.
    - `users.acl` in git is a template with `#@VALKEY_<USER>_PASSWORD_SHA256@`. The init
      container (same image) runs `render-acl.sh` from the ConfigMap (`set -euo pipefail`):
      each file in a projected volume of the Secrets is one user's password, named after the
      user; it fills that user's placeholder with the file's SHA-256, writes the result into a
      memory `emptyDir`, which Valkey reads as its `aclfile`, and stops on an empty or
      misnamed file, a hash that is not 64 hex digits, or a template user with no file. A new
      user takes a template line, an ExternalSecret and a projected item; the smoke test fails
      unless template users and projected files are the same set. The ConfigMap (conf, template,
      script) holds no secret, so it keeps kustomize's name suffix, which rolls the pod;
      superseded copies stay behind (MicroShift never prunes), harmlessly.
    - `distribute.yaml`: Secret `ultron-valkey-credentials` (`username: app`, `password`) in
      every namespace labelled **`ultron/valkey-client=true`**, new ones included, through a
      Role (`get`, `resourceNames: [valkey-app-password]`), a `ClusterSecretStore` and a
      `ClusterExternalSecret`, `refreshInterval: 1h`. Prefixed, since a client namespace may
      already hold its own `valkey-credentials`, which ESO would neither replace nor adopt. The
      store's `conditions` carry the same selector: a `ClusterSecretStore` can be named from
      any namespace, so without them anyone allowed to create an ExternalSecret anywhere could
      read `app`'s password. **The label is the grant**: whoever may label a namespace, or
      create one with the label set, gets `app`'s password. On MicroShift both are
      cluster-admin's alone (no project self-provisioning); a role that grants either widens
      it. Removing the label deletes the copy (owned). **root's password never leaves
      `valkey`**: `oc get secret -n valkey valkey-root-password -o
      jsonpath='{.data.password}' | base64 -d`.
    - **Rotation**, in this order, so clients are out of step for seconds rather than the hour
      of the refresh (the init container reads the passwords only at pod start). Unverified:
      that a force-sync makes a `CreatedOnce` ExternalSecret write a deleted Secret again.
      ```
      oc delete secret -n valkey valkey-app-password
      oc annotate externalsecret -n valkey valkey-app-password force-sync=$(date +%s) --overwrite
      until oc get secret -n valkey valkey-app-password; do sleep 2; done
      oc get externalsecret -A --field-selector metadata.name=ultron-valkey-credentials \
        -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' |
        xargs -I{} oc annotate externalsecret -n {} ultron-valkey-credentials \
          force-sync=$(date +%s) --overwrite
      oc delete pod -n valkey valkey-0
      ```
      For root, the first three lines with `valkey-root-password`, then the restart. Run-time
      `ACL SETUSER` users last until the next restart.
    Per-client isolation is a user per client restricted to a key prefix (`~billing:*`), not
    numbered databases. Not done: client certificates, a metrics exporter, replicas.
  - `060-mongodb/` — **checked locally, not dispatched, not on hardware.** Percona Server for
    MongoDB, one standalone `mongod`: no operator (its CRDs, a controller and a 3-member replica
    set by default, for one pod) and no replica set. Our own manifests; the tag in
    `mongodb.yaml` is the pin, `docker.io/percona/percona-server-mongodb:8.0.38-16` (8.0, the
    LTS line; multi-arch, UBI 9 inside, ~1.4 GB unpacked on amd64 and so ~2.8 GB of eMMC once
    embedded, the largest in `services/` after Triton). Namespace `mongodb`, ClusterIP `mongodb` and
    headless `mongodb-headless` (the `serviceName`), port 27017, which the firewall does not
    open. Sorts after `020` (its passwords are ESO kinds); needs nothing from cert-manager.
    1Gi 1:1, CPU 250m → 1, `--wiredTigerCacheSizeGB 0.25`, 2Gi PVC on topolvm (an empty
    database is ~200 MB of preallocated journal). WiredTiger's defaults otherwise: journal
    every 100 ms under writes, a checkpoint every 60 s; that and FTDC's `diagnostic.data` are
    the eMMC's cost.
    - **The image's entrypoint stays** (no `command:`): on an empty `/data/db` it starts a
      temporary `mongod` on 127.0.0.1 without auth, creates `root` (role `root`) from
      `MONGO_INITDB_ROOT_USERNAME` and `MONGO_INITDB_ROOT_PASSWORD_FILE`, runs
      `/docker-entrypoint-initdb.d` (`create-app-user.js`, a ConfigMap: `app`, role
      `readWriteAnyDatabase` on `admin`, so no users, roles, settings or shutdown), stops it and
      execs `mongod --auth --bind_ip_all`. `--auth` is also in our args, so auth does not hang
      on the variables. **Once only**: with `/data/db` populated, nothing reads the password
      files again, and an interrupted first start leaves the users unmade for good (delete the
      PVC); a five-minute `startupProbe` keeps liveness off that window. Probes are
      `tcpSocket`: the temporary `mongod` listens on loopback only, and `mongosh` is Node.js
      (~100 MB per probe).
    - `PERCONA_TELEMETRY_DISABLE=1`: otherwise the entrypoint starts Percona's telemetry agent
      beside `mongod` (to `check.percona.com`) and `mongod` writes telemetry files. The
      entrypoint tests it as a non-zero integer: `true` leaves the agent on.
    - Passwords as Valkey's: `passwords.yaml`, ESO `Password` generator (64, no symbols,
      `allowRepeat`), `CreatedOnce` + `Orphan` ExternalSecrets, Secrets `mongodb-root-password`
      and `mongodb-app-password`, projected `0444` at `/run/mongodb-passwords/{root,app}`.
    - `distribute.yaml`: Secret `ultron-mongodb-credentials` (`username: app`, `password`,
      `authSource: admin`) into every namespace labelled **`ultron/mongodb-client=true`**, the
      same Role/`ClusterSecretStore` with `conditions`/`ClusterExternalSecret` shape, the label
      the grant. `authSource` because `app` lives in `admin`: a URI naming another database
      without `?authSource=admin` fails authentication (checked locally). From a client:
      `mongodb://app:<password>@mongodb.mongodb.svc.cluster.local:27017/<db>?authSource=admin`.
    - **No TLS**, unlike Valkey: SCRAM-SHA-256 never sends the password, and pod traffic never
      leaves the one node. Adding it is a `Certificate` with `additionalOutputFormats:
      CombinedPEM` (mongod wants key and certificate in one file) and an answer to renewal:
      `mongod` has no file reload, only the `rotateCertificates` command, so a 90-day leaf
      expires under a pod nobody restarts.
    - **Rotation** (the users hold their own copy of the password): delete the Secret,
      force-sync its ExternalSecret, wait for it, then set the user to it, reading the file in
      the pod (projected Secrets update within about a minute), then force-sync every
      `ultron-mongodb-credentials` as for Valkey. For `app`:
      ```
      oc exec -n mongodb mongodb-0 -- sh -c 'mongosh --quiet -u root \
        -p "$(cat /run/mongodb-passwords/root)" --authenticationDatabase admin --eval \
        "db.getSiblingDB(\"admin\").changeUserPassword(\"app\", fs.readFileSync(\"/run/mongodb-passwords/app\", \"utf8\"))"'
      ```
      For root, the new file no longer logs in: read the old password first (`oc get secret -n
      mongodb mongodb-root-password -o jsonpath='{.data.password}' | base64 -d`), pass it to
      `-p`, and change `root`. Checked locally for `app`.
    - Locally, with the image on amd64 under Docker as restricted-v2 would start it (UID
      1000680000, GID 0, the fsGroup, `--cap-drop ALL`, `no-new-privileges`, 1 GiB) and these
      args, variables and mounts: `root` and `app` created, unauthenticated `listDatabases`
      refused (`ping` answers), `app` writes and indexes but `createUser` and `setParameter`
      are refused, a wrong password fails, `mongod` the only process, SIGTERM a clean exit 0 in
      under a second, data kept and init not repeated across a restart. The render sections of
      the smoke test with kustomize 5.4.3 and a Python stand-in for `oc patch`, and 22 broken
      variants each caught. Never run: arm64, MicroShift, ESO's generator, topolvm's fsGroup.
  - `070-postgresql/` — **checked locally, not dispatched, not on hardware.** Built like
    `050`: our own manifests, the tag in `postgresql.yaml` the pin, namespace `postgresql`, one
    `StatefulSet` replica, Red Hat's hardened image
    **`registry.access.redhat.com/hi/postgresql:18.7-1795672513`** (Project Hummingbird; the
    maintainer's choice, 2026-11-26). Half the size of the alternatives: 55.7 MB compressed for
    arm64 and 214 MB unpacked, against 118 MB / 434 MB for `docker.io/library/postgres:*-alpine`
    (most of that LLVM) and 161–167 MB compressed for the Debian tags. glibc, `sh` is bash, the
    binaries in `/usr/sbin`, `PGDATA` `/var/lib/postgresql/data`, `STOPSIGNAL` SIGINT, no
    `openssl` and no `pg_config`. **18.7, the newest the hardened image ships**: its streams are
    17 and 18 only; upstream's 19.0 (GA 2026-11-23) exists only on docker.io. Move to 19 when
    a `19` stream appears there; that is a `pg_upgrade` or a dump, which `init-db.sh` refuses
    to skip. Pinned to the **build tag**: `18.7`, `18` and `latest` move with every rebuild
    (several a day), `18.7-<build>` does not; bump it for CVEs as with the vendor base. Signed
    for the build's policy: RHEL's default `policy.json` wants a Red Hat GPG signature on
    `registry.access.redhat.com`, and `access.redhat.com`'s lookaside has ten for both the
    index (`sha256:e16134f7…`) and the arm64 manifest (`sha256:c60b2b37…`), key
    `199E2F91FD431D51` (release key 2), naming `:18.7-1795672513` exactly among
    `:18`, `:18.7`, `:latest` and the bare build number, on `registry.access.redhat.com` and
    `registry.redhat.io` alike (cosign `.sig`/`.att`/`.sbom` tags are there too). So the same
    image is probably on `registry.redhat.io/hi/postgresql`, which is already pinned and in
    the pull secret; unchecked (that registry is not reachable from where this was written).
    `registry.access.redhat.com/*` is added to the CRI-O pins; nothing pulls from it on a node.
    **No backups** (the maintainer's call): no `pg_dump`, no WAL archiving, no second copy; the
    PVC is the only copy, and a re-image or a lost eMMC loses the data.
    **Locally** (Docker, the amd64 variant of the same build, run as UID 1000660000 in group 0
    with that group added, as OpenShift runs it, files root-owned the way kubelet leaves them),
    first against `postgres:18.7-alpine3.24` and again against this image: `init-db.sh` on an
    empty volume, again after a `SIGKILL` mid-write (stale `postmaster.pid`, PID 1; recovery
    replays the WAL), after a rotated `app` password and an added role, with `PGDATA` widened to
    2770 (put back to 0700), and against an empty, non-alphanumeric, upper-case, `pg_*` or
    missing password file, no files, a `PGDATA` with no `PG_VERSION`, a 17 cluster, a
    half-made `data.initdb` (redone), and a GID other than 0 (refused, naming `/etc/passwd`);
    the server with this `postgresql.conf` and `pg_hba.conf` and a 0440 key: `verify-full` as
    `app` to `app` works over TLS 1.3, Hebrew round-trips, `app` to `postgres` or another
    role's database and `postgres` from the network are refused, plaintext is refused, a wrong
    password fails, `postgres` over TLS on 127.0.0.1 works, `ALTER SYSTEM` is refused,
    `wal_compression` is `lz4` and checksums on; `tls-reload.sh` (with a 3 s sleep) has the
    server serve a swapped certificate's serial, exits at once on TERM and INT; `pg_ctl stop -m
    fast` with a client in `pg_sleep` stops in 0.1 s; a `SIGKILL` during a multi-million-row
    `CREATE TABLE AS`, then the init container under a 256 MiB limit replays ~245–275 MB of WAL;
    and the smoke test against all eight roots through kustomize 5.4.3 and a YAML-to-JSON
    stand-in for `oc`, with fifty-two broken variants (forty-six PostgreSQL, six Valkey for the
    shared helpers) each caught on the alpine render, and the hardened render passing and
    failing without its CRI-O pin. Never run: under CRI-O or MicroShift, the arm64 image, the
    embed under the vendor image's real `policy.json`, OpenShift's group 0 for a
    restricted-v2 pod, restricted-v2's fsGroup on topolvm, ESO's generator, cert-manager
    issuing.
    - **TLS only**: `ssl = on`, and `pg_hba.conf` has only `local` and `hostssl` lines, so a
      plaintext connection matches none and is refused. `certificate.yaml`: Secret
      `postgresql-tls` from `ClusterIssuer/device-ca`, as Valkey's. PostgreSQL rereads its
      certificate only on a reload, so a second container, `tls-reload`, runs
      `pg_reload_conf()` hourly over the socket as `postgres` (stateless: a check for a changed
      file would miss a change made while it was restarting). Not `shareProcessNamespace` and
      a `SIGHUP`: with one PID namespace a stale `postmaster.pid` can name a live process
      after a power cut, and PostgreSQL then refuses to start. The key's Secret volume is
      **0440**, not Valkey's 0444: PostgreSQL refuses a key others can read, and as root's file
      reads it through its group, the fsGroup restricted-v2 sets (MustRunAs). Clients verify
      with `device-ca-bundle` against `postgresql.postgresql.svc.cluster.local`.
    - **pg_hba.conf**, first match wins: the socket for everyone with `scram-sha-256` (an
      emptyDir no other pod mounts); `postgres` over TLS from 127.0.0.1 and ::1 only (`oc exec`,
      `oc port-forward`), then `hostssl all postgres all reject`; then `hostssl sameuser all
      all scram-sha-256`, so every other role reaches only the database named after it. No
      `trust` anywhere, `md5` neither.
    - **The whole configuration is in git**: `-c config_file=/etc/postgresql/postgresql.conf`
      (the ConfigMap; the one initdb writes into `PGDATA` is never read), `hba_file` beside it,
      `allow_alter_system = off`. 1Gi 1:1, CPU 250m → 1; `shared_buffers` 256MB, `work_mem`
      4MB, `max_connections` 50; no parallel workers (one core of limit, and their dynamic
      shared memory would outgrow CRI-O's 64 MB `/dev/shm`); `wal_compression = lz4`,
      `checkpoint_timeout` 15min, `max_wal_size` 512MB for the eMMC's endurance; `fsync` and
      `synchronous_commit` on. 4Gi PVC on topolvm, mounted at `/var/lib/postgresql`, `PGDATA`
      `/var/lib/postgresql/data` below it (the mount's root is root's; initdb makes `PGDATA`
      itself, 0700). No major in the path: a bump to 19 with a new path would start an empty
      cluster beside the old one and look like data loss.
    - **`init-db.sh`**, the init container (256Mi; the pod's effective request is the larger
      of it and the containers', so it costs nothing): each projected password file is a role,
      named after it; `postgres` is the superuser initdb makes. First start: `initdb` into
      `data.initdb` and moved into place (a half-made cluster is never mistaken for one), with
      `--locale-provider=builtin --locale=C.UTF-8` (code-point order, versioned with
      PostgreSQL itself, so a new image's glibc or ICU never invalidates an index; data
      checksums are 18's default). initdb looks the running UID up in passwd and refuses an
      SCC-assigned one (`could not look up effective user ID`): the image has no nss_wrapper,
      but its `/etc/passwd` is group-0 writable, and its own entrypoint (skipped) appends the
      UID; the script does the same, in the init container's copy only, and fails naming the
      file if the GID is not 0. Every start: refuses a `PGDATA` without `PG_VERSION` or of another major,
      `chmod 0700`s it (kubelet's fsGroup pass adds g+rwx, which PostgreSQL refuses; also
      `fsGroupChangePolicy: OnRootMismatch`, so that pass runs only once rather than walking
      the data at every mount), starts a temporary server on a socket in a private `mktemp -d`
      with `trust` there only, and through `psql` creates any missing role and its database
      (`\gexec`, `REVOKE ALL ... FROM PUBLIC`), and sets every role's attributes (`LOGIN
      NOSUPERUSER NOCREATEDB ...`) and password from its file (`\set pw` with backticks, never on
      a command line; `log_min_error_statement=panic`, so a failing `ALTER ROLE` never logs the
      password). So a password change reaches the server at the next pod start, an attribute
      granted by hand on a node is undone, and crash recovery after a power cut runs here,
      where no probe can kill it half-way. A role whose file is dropped keeps its database and
      last password: nothing drops data. A new role is a projected item and an ExternalSecret
      (and a `pg_hba.conf` line only if it is not `sameuser`).
    - **Probes** `pg_isready -h /var/run/postgresql -U postgres -d postgres` (startup 5 min,
      readiness, liveness): it never authenticates, but without `-U` libpq looks the UID up in
      passwd, finds nothing, and reports `no attempt` on a healthy server (seen locally).
      **preStop** `pg_ctl stop -m fast`: the default smart shutdown waits for every client to
      leave, and a pool never does; grace 120 s for the shutdown checkpoint on the eMMC. The
      image's `STOPSIGNAL` is SIGINT (fast) too, whether or not CRI-O honours it.
    - `passwords.yaml` and `distribute.yaml` as Valkey's: `Password` generator (64, no symbols,
      `allowRepeat`), `CreatedOnce`/`Orphan` ExternalSecrets `postgresql-postgres-password` and
      `postgresql-app-password`; Secret `ultron-postgresql-credentials` (`username: app`,
      `password`, `host`, `port`, `database: app`, `uri`
      `postgresql://app:…@postgresql.postgresql.svc.cluster.local:5432/app?sslmode=verify-full`)
      in every namespace labelled **`ultron/postgresql-client=true`**, through a Role on
      `postgresql-app-password` only and a `ClusterSecretStore` whose `conditions` carry the
      same selector. The URI has no `sslrootcert`: the client sets `PGSSLROOTCERT` (or its
      driver's equivalent) to its `device-ca-bundle`'s `ca.crt`. Rotation is Valkey's
      procedure with `postgresql-*` names and `oc delete pod -n postgresql postgresql-0`.
      **The superuser's password never leaves `postgresql`**; a superuser shell with nothing
      typed, from the container that mounts it: `oc exec -it -n postgresql postgresql-0 -c
      tls-reload -- sh -c 'PGPASSWORD=$(cat /run/postgresql-passwords/postgres) psql -h
      /var/run/postgresql -U postgres'` (the script's own `PGPASSWORD` is not in `oc exec`'s
      environment).
    Not done: client certificates, a metrics exporter, replicas, connection pooling,
    extensions beyond the image's contrib. No backups, by decision (above).
  - `080-rabbitmq/` — **checked locally, not dispatched, not on hardware.** One RabbitMQ node,
    no operator (its CRDs and a controller, for one pod: MongoDB's reasoning). Our own
    manifests, the tag in `rabbitmq.yaml` the pin: Red Hat's hardened
    **`registry.access.redhat.com/hi/rabbitmq:4.3.8-1796177692`**, chosen as PostgreSQL's was
    (same registry, already pinned in CRI-O; build tag, bumped for CVEs). Erlang/OTP 27.3; 87.8
    MB compressed for arm64, against 89.8 MB for `docker.io/library/rabbitmq:4.4.1-alpine`;
    `bash`, `sed`, `sha256sum`, `od`, `base64`, no `awk` or `openssl`; every plugin shipped, none
    enabled; the entrypoint is `rabbitmq-server` itself (no wrapper reading `RABBITMQ_DEFAULT_*`);
    its `/etc/rabbitmq/rabbitmq.conf` is all comments. **4.3, not 4.4**: the hardened streams are
    4.2 and 4.3; upstream's 4.4.1 is on docker.io only. Signed for the build's policy: the
    lookaside has signatures for the index (`sha256:c12debae…`) and the arm64 manifest
    (`sha256:a9c34df4…`), key `199E2F91FD431D51`, naming `:4.3.8-1796177692` exactly on
    `registry.access.redhat.com` and `registry.redhat.io`. Namespace `rabbitmq`, ClusterIP
    `rabbitmq` and headless `rabbitmq-headless`, port 5671 (AMQP 0-9-1 over TLS) and nothing
    else. 512Mi 1:1, CPU 250m → 1; 2Gi PVC on topolvm at `/var/lib/rabbitmq` (the image's data
    directory), `OnRootMismatch` (kubelet's fsGroup pass would walk every message segment at
    each mount), grace 120 s (a SIGKILL costs an index rebuild that grows with the backlog).
    Sorts after `010`/`015` (its Certificate) and `020` (its passwords).
    - **TLS only**: `listeners.tcp = none`, `listeners.ssl.default = 5671`; Secret `rabbitmq-tls`
      from `ClusterIssuer/device-ca`, as Valkey's; `verify_none` (passwords authenticate) and no
      CA file. **Renewal needs nothing**, unlike PostgreSQL: Erlang's `ssl` revalidates its PEM
      cache every two minutes by mtime, and kubelet's Secret swap writes new files, so new
      connections got a swapped leaf after ~106 s locally, no restart. Clients verify with
      `device-ca-bundle` against `rabbitmq.rabbitmq.svc.cluster.local`.
    - **Erlang distribution on loopback**: `distribution.listener.interface = 127.0.0.1` and
      `ERL_EPMD_ADDRESS=127.0.0.1`; otherwise 25672 and epmd's 4369 listen on the pod address,
      and the cookie is all between another pod and code execution in the broker.
      `RABBITMQ_NODENAME=rabbit@localhost`: the CLI finds the node there, and the data directory
      (`mnesia/rabbit@localhost`) never follows the pod's hostname. `HOME=/run/rabbitmq`, a
      memory emptyDir: the cookie is made there at every start, and only `rabbitmqctl` in the
      same container uses it (`oc exec` shares `HOME`). On the data volume kubelet's fsGroup pass
      would make it group-readable, and Erlang then refuses to start (`Cookie file … must be
      accessible by owner only`, seen locally).
    - **Users are definitions**, imported at every boot (`definitions.import_backend =
      local_filesystem`, `definitions.local.path`). `definitions.json` in git is a template with
      `@RABBITMQ_<USER>_PASSWORD_HASH@`; the init container (same image) runs
      `render-definitions.sh` under `bash` (`printf` `\x` escapes are not POSIX): each projected
      file is a user's password, checked as ESO's letters and digits with no byte after them,
      hashed as `rabbit_password_hashing_sha256` (base64 of a random 4-byte salt and SHA-256 of
      salt and password), and written into a memory emptyDir. Only hashes reach the broker's
      container. With definitions to import RabbitMQ **never creates `guest`** (`Will not seed
      default virtual host and user: have definitions to load`); `loopback_users.guest = true`
      stays as a net. `root` (tag `administrator`) and `app` (no tags), both with everything on
      vhost `app`, the only vhost (no `/`). Over AMQP the tag grants nothing: it is what a
      management API would check. Administration is `rabbitmqctl` over `oc exec`, no password.
      The import resets a defined user's password, tags and permissions to git's at every start
      (a hand `set_user_tags` was undone, locally); a user added by hand survives, and so does one
      dropped from the template, with its last password.
    - `passwords.yaml`, `distribute.yaml` as Valkey's: `Password` generator (64, no symbols,
      `allowRepeat`), `CreatedOnce`/`Orphan` ExternalSecrets `rabbitmq-root-password` and
      `rabbitmq-app-password`; Secret `ultron-rabbitmq-credentials` (`username: app`,
      `password`, `host`, `port: 5671`, `vhost: app`, `uri`
      `amqps://app:…@rabbitmq.rabbitmq.svc.cluster.local:5671/app`) in every namespace labelled
      **`ultron/rabbitmq-client=true`**, the store's `conditions` the same selector. Rotation is
      Valkey's procedure with `rabbitmq-*` names and `oc delete pod -n rabbitmq rabbitmq-0`.
      **root's password never leaves `rabbitmq`.**
    - `vm_memory_high_watermark.absolute = 256MiB`, half the limit. RabbitMQ sizes a relative
      watermark from the **host's** RAM (`… of 16087 MiB total` in a 512 MiB container,
      locally): on the SOM ~19 GB, and the OOM killer would act first.
      `disk_free_limit.absolute = 256MiB`. Classic queues v2 keep messages on disk: 600 MiB
      into one queue left the broker at 136 MiB. The default queue type stays classic; quorum
      queues work on one node and fsync more.
    - `enabled_plugins` is `[].`: every listening plugin (management, Prometheus, MQTT, STOMP,
      streams) opens a plaintext port by default.
    - Probes `tcpSocket` on `amqps` (startup five minutes): a bare connect and close logs
      nothing, and the listener opens only after the import and queue recovery;
      `rabbitmq-diagnostics` boots an Erlang VM per call (~0.8 s). Scheduler busy-wait is
      already `none` in 4.3's own `SERVER_ERL_ARGS`; schedulers followed the CPU quota (1).
    - Cuttlefish validates `rabbitmq.conf` **at boot**, never at build:
      `log.console.use_colors = false` (it takes `on`/`off`) was `BOOT FAILED` locally. Change
      a key only with a boot.
    **Locally** (Docker, the amd64 variant of the same build, as UID 1000660000 in group 0 with
    that fsGroup, capabilities dropped, 512 MiB, 1 CPU, the config laid out as kubelet mounts a
    ConfigMap): boot in ~4 s; only 5671 on the pod address; `app` and `root` publish and
    consume on `app` over verified TLS 1.3 (pika); a wrong password, `guest`, vhost `/`, a wrong
    hostname and plaintext refused; durable messages in classic and quorum queues survive a
    SIGTERM (exit 0 in 1.4 s) and a SIGKILL (recovered in ~4 s); rotation by re-render and
    restart refuses the old password; the hashes match an independent Python implementation,
    and `unhex` round-trips all 256 bytes; `render-definitions.sh` under 32Mi/100m and against
    no files, an empty, symbol, trailing-newline, upper-case or unused file, a template user
    without one, and failing `sha256sum`, `od` and `base64` stubs, each stopping with its
    reason and writing nothing; the smoke test's render sections over all ten roots
    (kustomize 5.4.3 and a YAML-to-JSON stand-in for `oc`) with fifty-two broken RabbitMQ
    variants each caught. Never run: arm64, CRI-O or MicroShift, the embed under the vendor
    image's `policy.json`, ESO's generator, cert-manager issuing, topolvm's fsGroup, cgroup v2's
    CPU quota. Not done: client certificates, a metrics exporter, the management UI,
    MQTT/STOMP/streams, replicas, a user or vhost per client.
  **Resources rule**, every root: memory request = limit (OOM-killed at its own ceiling, never
  evicted for outgrowing a request), CPU limit = 4 × request (burst room at start-up). Pods
  stay Burstable. Upstream sets almost none of this.
  **Images are derived from the render**: the version ARGs are the only pin, except Valkey's,
  MongoDB's, PostgreSQL's and RabbitMQ's, each the tag in its StatefulSet. Eleven today
  (`015`/`025` add none): cert-manager ×3, External Secrets, `kserve-controller`,
  `kube-rbac-proxy`, `valkey:9.1.1-alpine3.24`, `percona-server-mongodb:8.0.38-16`,
  `hi/postgresql:18.7-1795672513`, `hi/rabbitmq:4.3.8-1796177692` and
  `tritonserver:25.02-py3-igpu` (the largest). The scan
  reads only `image:` fields, so a
  model's `oci://` image, and images named inside `inferenceservice-config`, go in
  `SERVICE_IMAGES` when used.
  **Smoke test**: renders every root with `oc kustomize` and checks the workload set per root;
  External Secrets without `runAsUser`, with `runAsNonRoot`, in its own namespace and naming
  `default` nowhere outside its CRDs; `inferenceservice-config` values; every pod template and
  serving-runtime container admissible under restricted-v2; requests, limits and ratios; no
  container whose pull policy is, or defaults to, `Always`; every image qualified and embedded;
  every `mapping.txt` reference pinned by `crio config`; no `ClusterStorageContainer`; one
  KServe tag; and for Valkey (every failure lists the root): in the `users.acl` template every
  line `user <name>`, `user default off -@all` and `user probe on nopass -@all +ping` as whole
  lines (token checks missed ACL aliases, `%RW~` patterns and selectors), `nopass` only on
  `probe`, no `>` password or `#` hash, every other user taking
  `#@VALKEY_<USER>_PASSWORD_SHA256@`, token by token (no `>` token, no `#` token but the
  user's own placeholder), `root` and `app` among them; in `valkey.conf` no `user`
  lines or `protected-mode no`, `port 0` with a `tls-port`, the three TLS files in one
  directory, a reload interval; in the render Valkey reading its ACL from a memory `emptyDir`
  an init container running `render-acl.sh` writes, the template's users and the projected
  password files the same set, each a `CreatedOnce`, `Orphan` ExternalSecret's from a
  `Password` generator (length ≥ 32, `allowRepeat`), no Role reaching root's Secret or every
  Secret, no binding to a role outside the render (whose rules it cannot see), each
  `ClusterExternalSecret`'s namespace selector neither `{}` nor different from its store's
  `conditions`, the TLS Secret a `Certificate`'s from `ClusterIssuer/device-ca` that names
  every Service, and a headless `serviceName`. Those last checks are shared helpers
  (`generated_once`, `passwords_generated`, `distribution_limited`, `certificate_at`,
  `headless_service`; the two branches each wrote their own and were merged onto these) that
  the next three sections run too, with `mounted_file` (a file as the pod mounts it from a
  ConfigMap). For MongoDB: no `command:` (the entrypoint makes the users),
  `mongod` with `--auth`, `PERCONA_TELEMETRY_DISABLE` a non-zero integer, no password variable
  with a plain value, `root` from a file in the projected passwords, a ConfigMap at
  `/docker-entrypoint-initdb.d` whose scripts read every other projected file, `root` and
  `app` among them. For PostgreSQL, after reading the `postgresql.conf` and `pg_hba.conf` the pod
  mounts from the render's ConfigMap (not the root's files): `-c config_file=` in the command,
  `ssl = on`, `allow_alter_system = off`, scram storage, key and cert in one Secret volume of
  mode 0440 (no other bits, group read); in `pg_hba.conf` only `local`/`hostssl`, only
  `scram-sha-256`/`reject`, no options, no `@`/`+`/`/`, the first `hostssl` line that can match
  `postgres` from beyond loopback a `reject`, every other accepting one `sameuser`; the socket a
  memory emptyDir that `tls-reload` is given and shares; three `pg_isready -h <socket> -U`
  probes; one `PGDATA` in init and server, below a claim's mount, `-D $(PGDATA)`,
  `OnRootMismatch`, a fast preStop; `init-db.sh` given the password directory, `postgres` and
  `app` among its files, role names `init-db.sh` takes. For RabbitMQ, from the `rabbitmq.conf`
  and `enabled_plugins` the pod mounts: no variable moving its config or data, no
  `advanced.config`, `listeners.tcp = none` and no named TCP listener, `listeners.ssl.default`
  the container's `amqps` port, key and cert in one directory, no `loopback_users` at
  `none`/`false`, distribution and epmd on 127.0.0.1, a `@localhost` node, `HOME` a memory
  emptyDir, a claim at `/var/lib/rabbitmq`, an absolute watermark at most half the limit and
  no relative one, `enabled_plugins` `[].`; the definitions file a memory emptyDir an init
  container running `render-definitions.sh` writes, given the projected password directory;
  in the template (read from the init container's ConfigMap) every user taking only its own
  placeholder and the sha256 scheme, no `password` field, no `guest`, `root` and `app` among
  them, `app` untagged and allowed on the vhost the credentials name, no dangling permission,
  and the users and password files the same set. It prints `du -sh` of the cache, which the
  eMMC pays for twice (`/usr` and containers-storage). Pods KServe builds at run time are in
  no render: their admission and GPU access are hardware questions.
- `config.toml` — project-wide bib config with a **custom kickstart** (bib then adds only
  `ostreecontainer`; `[customizations.user]`/`filesystem` cannot be combined with it):
  `text --non-interactive`, `timezone Asia/Jerusalem --utc`, static `192.168.1.10/24` gw
  `192.168.1.254` on `eth0`, `--nameserver=192.168.1.1` (must answer, or every lookup waits out
  the glibc timeout), `--no-activate` (anaconda otherwise brings up the first `network` device
  and waits for it; the install reads only the ISO, so no cable is needed),
  `--ipv4-dns-search=cloudlet.local` (there is no `--domain`; an unknown option fails the parse
  and stops the installer before its UI), `--hostname=jetson-1`,
  `ignoredisk --only-use=mmcblk0`, `clearpart --all`, `reqpart --add-boot`, VG `rhel` with a
  40 GiB xfs root, **no swap**, and **~16.5 GiB left free for LVMS** (fill the VG and the
  cluster has no dynamic PVs). Root locked; user `cloudlet` in `wheel` from
  `@JETSON_SSH_PUBKEY@`/`@JETSON_PASSWORD_HASH@`; `reboot --eject`. ISO label
  `ULTRON`. Address and hostname are baked in, so two devices from
  one ISO collide. No `%post`: the extra API SAN and the `/etc/hosts` entry were removed, so
  the laptop reaches 6443 through an SSH tunnel with the loopback kubeconfig.
- **Node IP on `lo`** (`microshift/stable-microshift.nmconnection`,
  `microshift/config.d/10-node-ip.yaml`) — Red Hat's fully-disconnected procedure. Without
  `nodeIP`, MicroShift uses the default-route address and `sysconfwatch` restarts it whenever
  that changes, which pulling the cable does. The keyfile puts `10.44.0.1/32` on `lo` with a
  placeholder nameserver `10.44.1.1` at `dns-priority=200`; it was generated once with
  `nmcli --offline` (fixed UUID) and is `COPY`d `0600` (NM ignores readable keyfiles).
  `ignore-carrier` was rejected: it keeps MicroShift tied to `eth0`. A node initialised on
  `192.168.1.10` needs `microshift-cleanup-data --ovn` or a re-image. A clock step over 10 s
  (first chrony sync) can still cost one restart.
- **Split DNS** — NM's `dns=dnsmasq` plus `server=/cluster.local/10.43.0.10` (CoreDNS) lets
  the node resolve full `<svc>.<ns>.svc.cluster.local` names. dnsmasq, not systemd-resolved
  (Tech Preview on RHEL 9). `/etc/resolv.conf` becomes `127.0.0.1`, so
  `config.d/20-kubelet-resolv-conf.yaml` points kubelet (and so CoreDNS's upstream) at
  `/run/NetworkManager/no-stub-resolv.conf`. Unverified on hardware.
- `.github/workflows/build-image.yml` — **reusable**: register, bind storage for native
  overlay, write the pull secret, build, run the smoke test inside the result, push
  `ghcr.io/<owner>/ultron-bootc-<name>`, output the digest-pinned ref, and report the
  layer size as a `::notice`. Tags: `<YYYYMMDD-sha8>` on every build; `latest` and `stable`
  only when `GITHUB_REF` is `refs/heads/main` (the caller's ref), so dispatching a branch to
  test it moves neither. No MicroShift-version tag: it is the `MICROSHIFT_VERSION`
  repository variable (decision 9). The `also-as` name is validated before the build. `also-as` pushes
  the same tags under a second name: `services` is also `ghcr.io/<owner>/ultron-bootc`, the finished
  OS under the project's name, output as `also-image-ref` (its own digest). Its digest should
  equal the first (same compressed layers); a mismatch is a `::warning`, not a failure. The
  chain builds on `ultron-bootc-services`; the ISO installs `ultron-bootc` by digest, so it
  names no layer.
  `rechunk: true` (services only) runs `bootc-base-imagectl rechunk` between build and smoke
  test, inside the image it rewrites (that is where the tool and `rpm-ostree` are), with the
  builder's store and `storage.conf` mounted in; it wraps `rpm-ostree experimental compose
  build-chunked-oci --bootc --format-version=1`. Tags move onto the result, which must pass
  `bootc container lint`, so the push, `also-as` included, carries the rechunked image; layer
  count is a `::notice`, per-layer sizes go to the log. Why:
  a plain build stamps every layer with the build's mtimes, so an unchanged rebuild gets new
  digests and a node or mirror re-fetches everything. Rechunked, `services` shares no blobs
  with the layers below. Run 36 went green end to end, ISO included: ~6.5 min nested in the UBI
  container (683 packages, 46615 objects, 3.85 GB of RPM content), 65 layers, lint and smoke
  test pass on the output, 88 GB still free, 9506 MiB image. But one layer,
  `rpmostree-unpackaged-content and initramfs`, is **6.35 GB**: the whole image cache (5.7 GB,
  17 images) and every other file no RPM owns, rpmdb and `/etc` edits included. So only the
  ~3 GB of RPM content splits per package; the big layer most likely changes on every build.
  Still unverified: whether two builds of unchanged content share any digests.
  **What a node follows is not settled.** bib installs `ultron-bootc` pinned by digest
  from GHCR, so `bootc upgrade` has nothing to re-resolve and could not reach it anyway.
  `ostreecontainer` has no `--target-imgref`. Pointing the origin at the air-gapped `stable`
  needs a one-time `bootc switch` or a retag before bib; the node also needs
  `/etc/ostree/auth.json`. Until then a node cannot upgrade. Check
  `bootc-fetch-apply-updates.timer`: it fails every day the registry is unreachable.
- `.github/workflows/build-iso.yml` — **reusable**: register, substitute the `@JETSON_*@`
  placeholders in bash with secrets in `env:` (a `&`, quote or newline would break `sed`),
  reject an empty or non-crypt password hash, validate the rendered kickstart with RHEL's
  `ksvalidator -v RHEL9` (bib does not, and a parse failure only shows on hardware), run
  `registry.redhat.io/rhel9/bootc-image-builder --type anaconda-iso`, then rewrite the ISO's
  GRUB menu timeout from 60 s to 5 s with `xorriso`/`mtools`: in `/EFI/BOOT/grub.cfg` and in
  the copy inside `images/efiboot.img`, which is the one UEFI GRUB reads
  (`-boot_image any replay` keeps the El Torito entry and volume ID). The rewrite drops the
  implanted md5, so "Test this media" cannot verify the stick; unused, not restored. Upload
  the `*.iso` alone (no checksum file) at zip `compression-level: 9`, the maintainer's call; it is
  mostly gzip'd layers and squashfs, so the saving is small and the upload slower.
- `.github/workflows/ultron.yml` — the only caller, on push to `main` under
  `base/**`, `bound-images/**`, `kiosk/**`, `microshift/**`, `services/**`, `config.toml` or
  the workflows, and on `workflow_dispatch`. **Nothing runs on a pull request.**

**Secrets**: `RH_REGISTRY_USER`/`RH_REGISTRY_PASSWORD` (vendor base and bib pulls), `RHSM_USERNAME`/`RHSM_PASSWORD`
(every job registers, and unregisters in `if: always()`), `OPENSHIFT_PULL_SECRET` (build-time
image pulls, never in the image), `JETSON_SSH_PUBKEY`, `JETSON_PASSWORD_HASH`
(`openssl passwd -6`), `JETSON_KIOSK_PASSWORD_HASH` (`openssl passwd -6`, the kiosk login; in
the image, passed to every layer build and mounted only by `kiosk/`). Valkey's, MongoDB's,
PostgreSQL's and RabbitMQ's passwords are no secret here: ESO generates them on each node. Registration replaced an entitlement-cert tarball. Username/password is
maintainer preference; an org ID + activation key is narrower and needed for SSO/2FA accounts.
Credentials go through `env:`. With Simple Content Access off, register needs `--auto-attach`.
The subscription needs OpenShift and ACM entitlements, or `rhocp` and `rhacm` never appear. A self-hosted registered RHEL 9 aarch64 runner would remove registration entirely.

**bib**: `registry.redhat.io/rhel9/bootc-image-builder` is the supported path for RHEL
content; output is `output/bootiso/install.iso`. The installer boots the stock RHEL kernel, and
the eMMC appears only if it has `sdhci-tegra`. If the installer shows no `mmcblk0`, check that
first (`lsblk`, `modprobe sdhci-tegra` on Ctrl-Alt-F2), not the kickstart. Unverified on
hardware.

## Next step: validate on hardware, then the app services

1. Dispatch `ultron.yml`, `dd` the ISO, boot the devkit (QSPI from R36.5.x). Check
   `bootc status` (expect a digest-pinned GHCR origin, which cannot upgrade), `lsmod | grep
   nvgpu`, `nvidia-ctk cdi list` → `nvidia.com/gpu=all` (the vendor's unit writes `/etc/cdi`,
   the toolkit's `nvidia-cdi-refresh` `/var/run/cdi`, as on the old image; neither failed),
   a GPU container, `systemctl
   is-enabled bootc-fetch-apply-updates.timer`, whether `jtop` works, and that
   `journalctl -b -u greenboot-healthcheck` ends green after a `bootc upgrade` (the
   rollback above). Separately, dispatch twice with no change and compare the `services`
   layer digests (`skopeo inspect`): the rechunk is only worth its runner time if most of
   them match.
2. MicroShift: `systemctl status microshift`, `oc get pods -A` all running with no registry,
   `vgs` shows free extents, a PVC binds on topolvm. `ip addr show lo` has `10.44.0.1/32` and
   `oc get node -o wide` shows it; pull the cable for a minute and `NRestarts` must not move.
   `getent hosts kubernetes.default.svc.cluster.local` → `10.43.0.1`, and a pod still
   resolves a `cloudlet.local` name. Then `oc` from the laptop. Pins: `crictl images -o json |
   jq '.images[] | {repoTags, repoDigests, pinned}'` shows `pinned: true` for every embedded
   image (digest-only names included), `crio config | grep -A12 pinned_images` shows our list
   and nothing from the MicroShift RPM was replaced, and an image a new OS drops is still
   removed by the prune.
3. Device plugin: the DaemonSet runs and allocatable `nvidia.com/gpu` equals the replica
   count. Run that many GPU pods at once and watch for OOM.
4. Services: pods Running in `cert-manager` (3), `external-secrets-operator` (3), `kserve`
   (1), `valkey` (1), `mongodb` (1), `postgresql` (1, three containers counting init) and
   `rabbitmq` (1, two counting init), with no registry. A failing `runAsUser` patch shows in `oc describe
   rs`. Check resources survived (`oc get deploy -A -o jsonpath`). `journalctl -u microshift |
   grep -i kustomization` shows a root still retrying — watch `040`. Every services pod's
   `openshift.io/scc` annotation should be `restricted-v2`.
   Device CA: `oc get certificate,clusterissuer -A` Ready; `oc get secret -n cert-manager
   device-ca-public -o jsonpath='{.data}'` has `ca.crt` only; `oc get cm -A
   --field-selector metadata.name=device-ca-bundle` lists every namespace, and a new namespace
   gets one within a minute; `oc get clustersecretstore,secretstore -A` Valid (proves
   `system:basic-user` and `kube-root-ca.crt` hold on MicroShift); a leaf from `device-ca`
   verifies with `openssl verify -CAfile` against the ConfigMap. `oc auth can-i get
   secret/device-ca -n cert-manager --as=system:serviceaccount:cert-manager:device-ca-bundle-reader`
   → no.
   Valkey: `oc get certificate -n valkey` Ready; `oc get externalsecret,secret -n valkey`
   has both password Secrets, unchanged after a reboot and a MicroShift restart
   (`CreatedOnce`); Ready (the init container ran, the probe user works); `oc label ns <ns>
   ultron/valkey-client=true` and `ultron-valkey-credentials` appears there within a minute,
   and is gone after unlabelling; an ExternalSecret naming the store from an unlabelled
   namespace is refused; from a labelled namespace, `valkey-cli --tls --cacert <ca-bundle
   ca.crt> -h valkey.valkey.svc.cluster.local ping` verifies and gets `NOAUTH`, `--user app`
   with `ultron-valkey-credentials`' password works, a wrong one gets `WRONGPASS`, `app`'s `CONFIG GET
   maxmemory` gets `NOPERM` and `root`'s works; a plaintext connection to 6379 fails; `oc
   delete secret -n valkey valkey-tls`, cert-manager reissues, and within an hour `openssl
   s_client` shows the new serial with no pod restart (`tls-auto-reload-interval`); the
   rotation procedure above leaves clients failing for seconds at most, and the password
   Secrets survive deleting their ExternalSecrets (`Orphan`);
   `oc exec valkey-0 -- ls -ldn /data` is writable by the assigned UID (topolvm must apply the
   fsGroup, unverified; a failed save in `INFO persistence` says otherwise); `SET`, `SAVE`,
   delete the pod and reboot, the key survives; the log's `vm.overcommit_memory` and
   Transparent Huge Pages warnings matter for the snapshot fork (a `sysctl.d` drop-in and
   `transparent_hugepage=madvise` would fix them, neither is added); the arm64 variant of the
   tag pulls and starts.
   MongoDB: `oc get externalsecret,secret -n mongodb` has both password Secrets, unchanged
   after a reboot; `oc logs mongodb-0` shows `MongoDB init process complete` on the first
   boot only and no telemetry agent; label a namespace `ultron/mongodb-client=true` and
   `ultron-mongodb-credentials` appears; from there `mongosh "mongodb://app:…@mongodb.mongodb.svc.cluster.local/test?authSource=admin"`
   inserts, unauthenticated `show dbs` is refused, `app`'s `db.createUser` is refused and
   root's works; `oc exec mongodb-0 -- ls -ldn /data/db` is writable by the assigned UID
   (topolvm's fsGroup); insert, delete the pod and reboot, the document survives; the log's
   startup warnings (THP: 8.0's TCMalloc wants `always`, the opposite of older advice; the
   open-files limit) are noted, not fixed; the arm64 image starts on the Orin's ARMv8.2 cores.
   PostgreSQL: the same certificate, ExternalSecret, `CreatedOnce`, `Orphan`, label and refused
   unlabelled-store checks with `postgresql` names; `oc logs postgresql-0 -c init` ends in
   `roles: app postgres`; `oc exec postgresql-0 -c postgresql -- ls -ldn /var/lib/postgresql
   /var/lib/postgresql/data` (root and the fsGroup; the assigned UID, `drwx------`); from a
   labelled namespace, `psql "$uri"` with `PGSSLROOTCERT` at the `device-ca-bundle` verifies,
   `sslmode=disable` gets `no pg_hba.conf entry`, `postgres` from there gets `rejects
   connection`, `app` to `dbname=postgres` is refused; `CREATE TABLE`, insert, delete the pod,
   reboot, the row survives; pull the power while writing, and the next start's init log shows
   recovery and the pod comes up (and `oc logs -c init` shows no `/etc/passwd` refusal: OpenShift
   ran it in group 0); `oc delete secret -n postgresql postgresql-tls`, and within an
   hour `openssl s_client -starttls postgres` shows the new serial with no restart; rotation
   leaves clients failing for seconds at most; `oc exec ... -c tls-reload -- psql ... -c 'show
   data_checksums'` → `on`; the restart of a deleted pod takes no 30 s for `tls-reload`
   (`oc get events`).
   RabbitMQ: the same certificate, ExternalSecret, `CreatedOnce`, `Orphan`, label and refused
   unlabelled-store checks with `rabbitmq` names; `oc logs rabbitmq-0` shows `Will not seed
   default virtual host and user`, the 256 MiB watermark and `Server startup complete`, and
   `oc exec rabbitmq-0 -- rabbitmqctl list_users` lists `app` and `root` only; from a labelled
   namespace a client with `uri` and the `device-ca-bundle` publishes and consumes, while
   `guest`, vhost `/`, a wrong password and plaintext 5672 are refused, and 25672 and 4369 on
   the pod IP do not answer; `oc delete secret -n rabbitmq rabbitmq-tls` and within a few
   minutes `openssl s_client -connect` shows the new serial with no restart; a durable message
   survives deleting the pod and a reboot; `ls -ldn /var/lib/rabbitmq` writable by the assigned
   UID (topolvm's fsGroup); `rabbitmqctl eval 'erlang:system_info(schedulers_online).'` is 1
   (cgroup v2's quota); the arm64 image starts.
5. Serve a model: first `pvc://` (model repository `oc cp`'d into a topolvm PVC), proving the
   Triton tag runs on r36.5 and an SCC-assigned UID can open the GPU (`id`, `ls -ln
   /dev/nvhost-ctrl-gpu /dev/nvmap`; if `root:video 0660`, add `supplementalGroups` on the
   InferenceService or CRI-O's `device_ownership_from_security_context`). Then `oci://` with an
   embedded modelcar image, proving the `uidModelcar` change.
6. Kiosk, with a monitor on DP **from power-on** and UEFI's display hand-off at Never:
   `lsmod | grep -E 'nvidia_drm|nvidia_modeset'` and `/dev/dri/card*`; `loginctl
   show-session <id> -p Type` says `wayland` for the login screen and the kiosk session, and
   `/run/gdm/custom.conf` does not exist; `lsof` shows `gnome-shell` (`gdm`) and the kiosk's
   processes holding `/dev/nvmap`; the login screen still appears with GNOME
   Shell's session files deleted, and its gear lists only the kiosk session; it lists only `kiosk`,
   with `avatar.png` as its picture, `login-logo.png` where Red Hat's logo was and
   `login-background.png` filling the screen (not tiled, not grey: St parsed the rule), the image's
   password logs in, `ssh kiosk@` is refused, Ctrl-Alt-F3 and the serial console
   refuse `kiosk` and take `cloudlet`, `nmcli con mod` and `systemctl reboot` as `kiosk` are
   denied, `journalctl -b | grep -i polkit` shows nothing from the kiosk session breaking,
   `/usr/lib/jetson-kiosk/password-hash` is `0600 root`; Firefox opens on the URL; replug
   the cable and the picture returns; the screen does not blank; a USB keyboard, mouse and touch
   screen all drive the page, and whether the login screen offers an on-screen keyboard on touch;
   Shift held while Firefox restarts opens no troubleshoot dialog, Ctrl-P prints nothing;
   `journalctl -b | grep -E 'avc: +denied'` clean (`ausearch` is not installed); `systemctl
   suspend` refused; `railgate_enable` is `0` and the pointer does not stall over the user
   entry; `tegrastats` and
   Triton's p99 latency with the screen on and off. If the frontend plays H.264, it is a black
   box.
7. Later layers `FROM` the k8s image: a `bootc switch` unit for the air-gapped registry,
   greenboot health checks, a signature policy in `/etc/containers/policy.json`.

**Open decisions** (confirm with the maintainer first): who may get certificates from
`device-ca` (upstream aggregates `Certificate` create into every namespace's admin/edit, so an
`isCA` sub-CA too; approver-policy or `nameConstraints` would bound it), and whether
`device-ca-bundle` belongs in every namespace or only labelled ones; the Triton `-igpu` tag for
JetPack 6.2.3 and the 8Gi slice size; where InferenceServices live, and whether models get their
own layer above `services/`; what External Secrets reads from; NVMe before real apps land;
registration vs. a self-hosted runner; per-device address and hostname before a second node;
how `/etc/flightctl/config.yaml` reaches a node, and greenboot; `bootc switch` vs. retag for the
node's origin, and whether `stable` should wait for a hardware boot (today it moves on every green build of
`main`);
lowering kubelet's image GC thresholds below the eviction line (only matters once images are
pulled); whether the `services/` resource sizes survive hardware (the ratios are enforced, the
sizes are guesses); Valkey: a cache or a data store that must survive reboots (the PVC,
`noeviction` and RDB-only assume the latter), client certificates, and whether a client gets its own prefix-scoped
user; MongoDB: TLS (and how a renewed certificate reaches `mongod`), and a user per client
scoped to its own database instead of the shared `app`; PostgreSQL: who its users are (one
`app` role and database today; a role per client is a password file and an ExternalSecret
away), the 4Gi PVC and 1Gi memory, and moving to 19 once the hardened image has a 19 stream;
RabbitMQ: whether clients need the management UI or Prometheus metrics (each a plugin and a
TLS-only listener), a user and vhost per client instead of the shared `app`, classic or quorum
as the default queue type on the eMMC, the 2Gi PVC and 512Mi, and 4.4 once the hardened image
has a 4.4 stream;
the kiosk's `KIOSK_URL`, what the screen costs Triton once measured, and
the frontend's video codec, preview size and on-screen keyboard.

## How to work in this repo

**Style — this matters as much as correctness.**

- Lean and minimal. No features nobody asked for: no EPEL, no extra entitlement plumbing, no
  SHA256 verification (tried, removed), no rootfs download. Mention omissions in the reply.
- One script, one job. Flashing, mirroring, offline install and image building stay separate.
- No stray side effects: no empty directories, nothing installed on the build host, nothing
  outside the declared output dir.
- Validate inputs before expensive work. `set -euo pipefail` everywhere.
- Keep `gpgcheck=1` offline. Use `reposync --download-metadata`, not `createrepo_c`, so signed
  modular metadata survives.
- Bash: `getopts` with short flags and a `usage()` showing defaults. `bash -n` + a real run over
  test frameworks.
- Explanations in replies should be deep and line-by-line, not headline summaries.

**Things that bit us — do not repeat.**

- Greenboot runs every required check on every new deployment, and an RPM can bring one
  (`flightctl-agent` did). A check that cannot pass on an unenrolled or disconnected node rolls
  each upgrade back after the boot counter runs out. List `rpm -ql | grep greenboot/check`
  for every package a layer adds.

- bib's `[customizations.installer.bootloader.grub2] menu-timeout` parses but does nothing for
  `anaconda-iso`: osbuild/images honours it for bootc ISOs only from v80, and bib vendors
  v0.251. The GRUB menu sat at 60 s on hardware. A bib key is proven only by the built ISO.
- RHEL ships the C preprocessor as `cpp`; `flash.sh` dies with `FileNotFoundError: cpp`
  without it.
- `apt-get --download-only install` skips installed packages; a Debian bundle needs a clean
  container with separate download and index stages (legacy, from the Ubuntu evaluation).
- `rockylinux:9`, not UBI, for any RPM-bundling builder; UBI lacks packages.
- A monitor plugged in after boot hides the display hand-off failure: test with DP connected
  from power-on. `libEGL warning: DRI3 error` in the journal means Mesa's EGL answered, not
  NVIDIA's. Restarting GDM is not a test of the display; a reboot is.
- Every base-image bump can break the GPU (the kmod is tied to one kernel). A container smoke
  test proves nothing about the GPU; boot hardware before promoting a tag.
- `nvidia-ctk runtime configure --config=…/99-nvidia.conf` writes `99-nvidia.toml` and exits 0.
  CRI-O reads either; only a check spelling the name notices. Ask for `.toml`.
- A kickstart option anaconda does not know (`--domain` was one) stops the installer at the
  systemd log with no visible error, and bib builds the ISO anyway. `build-iso.yml` runs
  `ksvalidator -v RHEL9` on the rendered `contents`; locally, pip `pykickstart` does the same.
- A bare `test` exits 1 silently. Every check names what it looked for and lists the directory.
- podman in a `container:` job silently loses the native overlay diff (overlayfs storage, or
  `metacopy=on`). Keep the `/scratch` bind, the `metacopy` strip and the check.
- A Deployment patch matching nothing fails kustomize — the safety net under `services/`. An
  `images:` entry matching nothing does not, nor does a field a patch no longer needs to
  delete; those need a check on the render.
- An apostrophe inside an `awk` program ends the shell quoting and surfaces as a syntax error
  at `$0`. No contractions in awk comments.
- Smoke tests parse renders with `oc patch --local -f - --type=merge -p '{}' -o json` and query
  them with `jq`, not awk over YAML (which broke on list shapes). They do not re-check what
  already fails the build or a lower layer's test — except `systemctl enable`, which only warns
  on a bad `[Install]`, and agreement between separately copied files (keyfile address vs.
  `nodeIP`).
- `imagePullPolicy: Always` pulls even with the image in containers-storage, so on a node with
  no registry an embedded image still ends in ImagePullBackOff. Unset, it defaults to `Always`
  for `:latest` or no tag. Upstream KServe's manager ships with it; check each new upstream.
- `podman untag IMAGE` with no name removes **every** name from the image. Retagging and then
  `untag`ging the temporary name alone stripped the real tags too (run 33); name both.
- jq's `a // b` treats `false` as missing. Where an explicit `false` must win over a fallback,
  test for `null`.
- ESO's `target.manifest` (ConfigMap output) exists from v1.0 only, needs
  `--unsafe-allow-generic-targets` and a ConfigMap-writing role; an older CRD does not know the
  field, so depending on the client's field validation it is refused or dropped, and a Secret
  written instead. v1.3.0 has no `external-secrets.yaml` release asset;
  `releases/latest` is a Helm chart tag.
- A render-time check cannot see what a webhook injects. For KServe's `uidModelcar` the only
  handle is the ConfigMap key.

**Git / delivery.** Develop on the session's branch, commit with a message that says *why*,
push, and open a PR only when asked. Always state which files changed. Nothing runs CI on a PR,
so a branch is validated by dispatching `ultron.yml` against it; a claim that
something is tested should say whether that means locally or dispatched.

## Quick reference

```bash
# Online RHEL host — build the repo bundle (incremental)
./mirror.sh -o /run/media/$USER/USBKEY/dist

# Air-gapped station — provision (as root, from the bundle dir)
sudo ./install-offline.sh

# Air-gapped station — flash QSPI (devkit in recovery: hold Force Recovery, tap Reset, release)
lsusb | grep 0955
cd /opt/nvidia/Linux_for_Tegra && sudo ./flash.sh p3737-0000-p3701-0000-qspi external

# Local image build on a subscribed RHEL 9 aarch64 box, from the repo root. Each layer FROM the
# one before it; the workflow passes BASE_IMAGE as a digest. Export the repository variables'
# values (decision 9) under the same names first; the Containerfiles have no defaults.
sudo podman build -f base/Containerfile         -t localhost/ultron-bootc-base:dev \
    --build-arg BASE=$JETPACK_IMAGE --build-arg RHEL_VERSION=$RHEL_VERSION \
    --build-arg NVCTK_VER=$NVIDIA_CTK_VERSION --build-arg JTOP_VER=$JTOP_VERSION .
sudo podman build -f bound-images/Containerfile -t localhost/ultron-bootc-bound-images:dev \
    --build-arg RHEL_VERSION=$RHEL_VERSION --build-arg ACM_VER=$ACM_VERSION \
    --build-arg BASE_IMAGE=localhost/ultron-bootc-base:dev .
openssl passwd -6 > /tmp/kiosk-hash   # the kiosk login's password
sudo podman build -f kiosk/Containerfile         -t localhost/ultron-bootc-kiosk:dev \
    --secret id=kiosk_password_hash,src=/tmp/kiosk-hash \
    --build-arg BASE_IMAGE=localhost/ultron-bootc-bound-images:dev .
sudo podman build -f microshift/Containerfile    -t localhost/ultron-bootc-microshift:dev \
    --secret id=pullsecret,src=$HOME/pull-secret.json \
    --build-arg RHEL_VERSION=$RHEL_VERSION --build-arg USHIFT_VER=$MICROSHIFT_VERSION \
    --build-arg NVIDIA_DEVICE_PLUGIN_VER=$NVIDIA_DEVICE_PLUGIN_VERSION \
    --build-arg BASE_IMAGE=localhost/ultron-bootc-kiosk:dev .
sudo podman build -f services/Containerfile      -t localhost/ultron-bootc-services:dev \
    --secret id=pullsecret,src=$HOME/pull-secret.json \
    --build-arg CERT_MANAGER_VER=$CERT_MANAGER_VERSION \
    --build-arg EXTERNAL_SECRETS_VER=$EXTERNAL_SECRETS_VERSION --build-arg KSERVE_VER=$KSERVE_VERSION \
    --build-arg BASE_IMAGE=localhost/ultron-bootc-microshift:dev .
# Smoke tests are fed on stdin, the same way the workflow runs them
podman run --rm -i localhost/ultron-bootc-services:dev bash -s < services/smoke-test.sh

# ISO from the top of the chain
sed -e "s|@JETSON_SSH_PUBKEY@|$(cat ~/.ssh/id_ed25519.pub)|" \
    -e "s|@JETSON_PASSWORD_HASH@|$(openssl passwd -6)|" \
    config.toml > /tmp/config.toml
sudo podman run --rm --privileged --pull=newer --security-opt label=type:unconfined_t \
  -v /tmp/config.toml:/config.toml:ro -v ./output:/output \
  -v /var/lib/containers/storage:/var/lib/containers/storage \
  registry.redhat.io/rhel9/bootc-image-builder:latest \
  --type anaconda-iso --config /config.toml localhost/ultron-bootc-services:dev
# -> output/bootiso/install.iso

# On the device
cat /etc/nv_tegra_release      # R36 REVISION 5.x
lsmod | grep nvgpu
systemctl status nvidia-ctk && nvidia-ctk cdi list   # expect nvidia.com/gpu=all
bootc status
```
