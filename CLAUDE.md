# CLAUDE.md — jetson-image-builder

Provisioning and image pipeline for NVIDIA Jetson AGX Orin edge nodes running RHEL image mode
(bootc) in a disconnected environment. The project is **Ultron**: images are
`ultron-bootc-<layer>`, the top one also `ultron-bootc`, the ISO `ultron-<tag>.iso`. Read this whole file before touching anything, and the part of `docs/PIPELINE.md` for what
you change.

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
  (Percona Server) and PostgreSQL (one standalone pod each), from `services/`. Still to come:
  RabbitMQ, the first `InferenceService`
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

The detail, layer by layer and workflow by workflow, with what was found on hardware, is in
[`docs/PIPELINE.md`](docs/PIPELINE.md). **Read the part for whatever you change before you
change it**; most lines there record a fix that is easy to undo by accident. In short:

- **Flashing station** (`jetson-installer-config`): `mirror.sh` and `install-offline.sh` have
  been run end to end; the station is provisioned and the devkit QSPI flashed.
- **Image chain**, each layer `FROM` the one before: `base/` (vendor image, toolkit, field
  tools, `jtop`) → `bound-images/` (embedded image cache, flightctl agent) → `kiosk/` →
  `microshift/` → `services/` (the numbered `manifests.d` roots, rechunked), then the ISO from
  `config.toml`'s kickstart. Every layer has a smoke test run inside the built image.
- **Workflows**: `ultron.yml` chains `build-image.yml` and `build-iso.yml`; a branch dispatch
  pushes only a dated tag. The chain has gone green end to end, ISO included.
- **Open from that record**: the rechunked image's unpackaged-content layer is 6.35 GB and
  likely changes every build, and what a node's `bootc upgrade` follows is not settled.

## Next step: validate on hardware, then the app services

1. Dispatch `ultron.yml`, `dd` the ISO, boot the devkit (QSPI from R36.5.x). Check
   `bootc status` (expect a digest-pinned GHCR origin, which cannot upgrade), `lsmod | grep
   nvgpu`, `nvidia-ctk cdi list` → `nvidia.com/gpu=all` (the vendor's unit writes `/etc/cdi`,
   the toolkit's `nvidia-cdi-refresh` `/var/run/cdi`, as on the old image; neither failed),
   a GPU container, `systemctl
   is-enabled bootc-fetch-apply-updates.timer`, whether `jtop` works, and that
   `journalctl -b -u greenboot-healthcheck` ends green after a `bootc upgrade` (the
   rollback in `docs/PIPELINE.md`). Separately, dispatch twice with no change and compare the `services`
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
   (1), `valkey` (1), `mongodb` (1) and `postgresql` (1, three containers counting init), with no registry. A failing `runAsUser` patch shows in `oc describe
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
   rotation procedure in `docs/PIPELINE.md` leaves clients failing for seconds at most, and the password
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
