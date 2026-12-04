# Building the Model Image with GitHub Actions

GitHub builds your arm64 model image on a native arm64 runner and pushes it to GitHub's registry, GHCR. GitHub cannot reach your air-gapped Quay, so someone then carries the image across by hand.

Because the runner is already arm64, `RUN` steps in the image run at full speed and you need no QEMU. This guide is the alternative to `BUILD-ARM64-IMAGES.md`, which builds inside the air-gapped network.

Your model and its source live on GitHub, so use this only for models that may leave your network.

## 1. Put the model in Git

```text
Containerfile
models/
└── resnet50/
    └── 1/
        └── model.onnx
.github/workflows/build.yml
```

GitHub reaches the internet, so the base comes from the public registry. The Quay copy of the base in `DEPLOY-INFERENCE-SERVER.md` is not needed on this path; the finished image carries its base layers across:

```dockerfile
FROM registry.access.redhat.com/ubi9/ubi-minimal:<ubi_tag>
COPY models/ /models/
```

**Model files over 100 MiB need Git LFS.** GitHub rejects a push containing one. Track them before the first commit:

```bash
git lfs install
git lfs track "*.onnx"
git add .gitattributes
```

A file in LFS can be up to 2 GB on GitHub Free and Pro, 4 GB on Team, 5 GB on Enterprise Cloud. Free and Pro include 10 GiB of LFS storage and 10 GiB of bandwidth per month; Team and Enterprise include 250 GiB of each.

## 2. The workflow

`.github/workflows/build.yml`:

```yaml
name: build-model-image
on:
  push:
    branches: [main]
    paths: [models/**, Containerfile]
  workflow_dispatch:

jobs:
  build:
    runs-on: ubuntu-24.04-arm
    permissions:
      contents: read
      packages: write
    steps:
      - uses: actions/checkout@v4
        with:
          lfs: true
      - name: Build and push
        env:
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
        run: |
          IMAGE="ghcr.io/${GITHUB_REPOSITORY_OWNER,,}/resnet50:${GITHUB_SHA::8}"
          chmod -R a+rX models/
          podman build --label "org.opencontainers.image.source=${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}" -t "$IMAGE" .
          echo "$GITHUB_TOKEN" | podman login ghcr.io -u "$GITHUB_ACTOR" --password-stdin
          podman push "$IMAGE"
          echo "Pushed $IMAGE" >> "$GITHUB_STEP_SUMMARY"
```

- **`ubuntu-24.04-arm`** is a native arm64 runner. Public repositories get 4 CPUs and 16 GB; private ones get 2 CPUs and 8 GB, drawn from the account's included compute and then charged per minute. The runner has podman installed.
- **`packages: write`** lets the built-in `GITHUB_TOKEN` push to GHCR. There is no secret to create, and the package is linked to the repository automatically.
- **`${GITHUB_REPOSITORY_OWNER,,}`** lowercases the owner: GHCR names must be lowercase.
- **The tag is the first 8 characters of the commit SHA**: a new tag for every version, as the device needs.
- **`chmod -R a+rX`**: the pod runs as a random UID.
- **The `org.opencontainers.image.source` label** ties the package to the repository, which keeps `GITHUB_TOKEN` allowed to push to it.
- **`lfs: true`**: without it, checkout leaves LFS pointer files, about 130 bytes of text, in place of the model.

Push to `main`, then open **Actions** to watch the run. The image name is in the run's summary.

## 3. Carry the image into Quay

On a machine with internet access:

```bash
skopeo login ghcr.io -u <github_user>          # only if the package is private
skopeo copy --all docker://ghcr.io/<github_owner>/resnet50:<tag> oci-archive:resnet50.tar
```

For a private package, `skopeo login` needs a personal access token (classic) with `read:packages`. Move `resnet50.tar` across on removable media. In the air-gapped network:

```bash
skopeo copy --all oci-archive:resnet50.tar docker://<quay_host>/<quay_org>/resnet50:<tag>
```

`--all` copies the image as it is, an image index included.

Then set `storageUri` to `oci://<quay_host>/<quay_org>/resnet50:<tag>` in Git, as in step 4 of `DEPLOY-INFERENCE-SERVER.md`.

## If something fails

| Symptom | Cause |
| --- | --- |
| The push to GHCR is denied | The workflow lacks `packages: write`, or the package already exists but is not linked to this repository: `GITHUB_TOKEN` cannot push to it. Link it in the package's settings |
| `git push` is rejected | A file is over 100 MiB: track it with Git LFS (step 1) |
| The model in the image is about 130 bytes, and Triton cannot load it | An LFS pointer: the checkout has no `lfs: true` |
| `exec format error` on the Jetson | The job ran on an x86 runner: the label must be `ubuntu-24.04-arm` |
| `unauthorized` from `skopeo copy` on GHCR | The package is private: `skopeo login` with a classic token that has `read:packages` |
