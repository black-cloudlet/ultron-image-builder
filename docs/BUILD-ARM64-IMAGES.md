# Building ARM64 Images on x86 with GitLab CI

The Jetson is ARM64. This guide sets up a GitLab Runner on an x86 RHEL 9 machine in the air-gapped network: it builds arm64 images with podman, and QEMU runs the `RUN` steps that execute arm64 binaries.

The model image from `DEPLOY-INFERENCE-SERVER.md` only copies files, so it builds for arm64 without QEMU. You need QEMU for any image that runs commands at build time.

## 1. Bring the files in

| What | From | To |
| --- | --- | --- |
| GitLab Runner 16.4.2 | `https://gitlab-runner-downloads.s3.amazonaws.com/v16.4.2/rpm/gitlab-runner_amd64.rpm` (~480 MB) | The build machine |
| QEMU registration image | `docker.io/tonistiigi/binfmt:qemu-v10.2.3`, amd64 | `<quay_host>/<quay_org>/binfmt:qemu-v10.2.3` |
| Your base images | For example `registry.access.redhat.com/ubi9/ubi-minimal:<ubi_tag>`, all architectures | `<quay_host>/<quay_org>/ubi-minimal:<ubi_tag>` |

- **Match the Runner to GitLab's major.minor version:** GitLab 16.4 takes Runner 16.4.x.
- **Copy base images with `--all`.** Without it, skopeo keeps only the copying machine's architecture (amd64), and an arm64 build of that base fails or silently gets amd64.

On a machine with internet access:

```bash
skopeo copy --override-arch amd64 docker://docker.io/tonistiigi/binfmt:qemu-v10.2.3 oci-archive:binfmt.tar
skopeo copy --all docker://registry.access.redhat.com/ubi9/ubi-minimal:<ubi_tag> oci-archive:ubi-minimal.tar
```

In the air-gapped network:

```bash
skopeo copy oci-archive:binfmt.tar docker://<quay_host>/<quay_org>/binfmt:qemu-v10.2.3
skopeo copy --all oci-archive:ubi-minimal.tar docker://<quay_host>/<quay_org>/ubi-minimal:<ubi_tag>
```

## 2. Install the Runner

On the build machine, with podman, git and git-lfs from your offline RHEL 9 repositories:

```bash
sudo dnf install -y podman git git-lfs ./gitlab-runner_amd64.rpm
sudo git lfs install --system
sudo cp <your_ca>.crt /etc/pki/ca-trust/source/anchors/ && sudo update-ca-trust
grep gitlab-runner /etc/subuid /etc/subgid
sudo loginctl enable-linger gitlab-runner
```

- **git-lfs** matters for models kept in Git LFS (step 5). The Runner fetches LFS files only if Git LFS is installed and initialised for the user that runs it, which `--system` does for everyone. Without it, a clone holds ~130-byte pointer files instead of the model.
- **The CA in the system trust** covers the Runner talking to GitLab, `git clone`, and podman talking to Quay.
- **Jobs run as the `gitlab-runner` user**, so podman runs rootless. It needs a subordinate ID range in both `/etc/subuid` and `/etc/subgid`. If `grep` prints nothing for either, add one: `sudo usermod --add-subuids 200000-265535 --add-subgids 200000-265535 gitlab-runner`.
- **Linger** gives `gitlab-runner` a `/run/user/<uid>` directory, which rootless podman needs.

## 3. Register QEMU at every boot

The registration lives in the kernel and is lost on reboot, so a systemd unit repeats it. `--pull=never` means boot needs no registry:

```bash
sudo podman pull <quay_host>/<quay_org>/binfmt:qemu-v10.2.3
sudo tee /etc/systemd/system/qemu-binfmt.service <<'EOF'
[Unit]
Description=Register QEMU for arm64 container builds

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/podman run --rm --privileged --pull=never <quay_host>/<quay_org>/binfmt:qemu-v10.2.3 --install arm64

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable --now qemu-binfmt.service
```

Check it, as the user jobs run as:

```bash
cat /proc/sys/fs/binfmt_misc/qemu-aarch64     # "enabled", flags include F
sudo -iu gitlab-runner podman run --rm --platform linux/arm64 \
  <quay_host>/<quay_org>/ubi-minimal:<ubi_tag> uname -m      # aarch64
```

Emulated `RUN` steps are much slower than native ones. Keep compiles and large installs out of arm64 builds where you can, for example with prebuilt wheels.

## 4. Connect it to GitLab

1. In your group: **Build > Runners > New group runner** (Owner role).
2. Tags: `arm64-build`. Create the runner, then copy its `glrt-` token: GitLab shows it only once.
3. On the build machine:

   ```bash
   sudo gitlab-runner register --non-interactive \
     --url https://<gitlab_host> \
     --token <glrt_token> \
     --executor shell \
     --description arm64-build
   ```

The runner shows as online under **Build > Runners**.

## 5. Build in a pipeline

Store the Quay robot's credentials as group CI/CD variables `QUAY_USER` and `QUAY_TOKEN`, with the token masked. `.gitlab-ci.yml`:

```yaml
build-image:
  tags: [arm64-build]
  variables:
    IMAGE: <quay_host>/<quay_org>/resnet50:$CI_COMMIT_SHORT_SHA
  script:
    - echo "$QUAY_TOKEN" | podman login --username "$QUAY_USER" --password-stdin <quay_host>
    - podman build --platform linux/arm64 -t "$IMAGE" .
    - podman push "$IMAGE"
  after_script:
    - podman rmi "$IMAGE" || true
    - podman logout <quay_host> || true
```

- **`$CI_COMMIT_SHORT_SHA`** gives every build a new tag, which the device needs to pull a new version.
- **`podman rmi`** keeps the runner's disk from filling with built images; base layers stay cached.
- **`podman logout`**: every job on this runner shares one login, as the same user.
- **Large models:** keep them in Git with LFS: run `git lfs track "*.onnx"` before the first commit. GitLab 16.4 has LFS on by default, and by default stores its objects on the GitLab server's own disk. The instance's maximum push size also applies, so tell your GitLab admin how big your models are.

## If something fails

| Symptom | Cause |
| --- | --- |
| `exec format error` in a `RUN` step | QEMU is not registered: `systemctl status qemu-binfmt`, `cat /proc/sys/fs/binfmt_misc/qemu-aarch64` |
| Warning `image platform (linux/amd64) does not match the expected platform (linux/arm64)` | The base image was copied without `--all`: the build uses amd64 layers |
| The image runs on the Jetson with `exec format error` | It was built without `--platform linux/arm64` |
| Job stays pending | No online runner has the job's tag |
| `x509: certificate signed by unknown authority` | The CA is not in the system trust (step 2) |
| `newuidmap` errors, or `there might not be enough IDs available` | `gitlab-runner` has no subordinate ID range (step 2) |
| `no systemd user session available` warning | Linger is off (step 2) |
| The model in the image is about 130 bytes, and Triton cannot load it | An LFS pointer: `git-lfs` is missing on the runner, or `git lfs install --system` was not run (step 2) |
