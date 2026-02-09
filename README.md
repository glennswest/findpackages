# findpackage.sh

Find RPM package versions in OpenShift Container Platform (OCP) release images
by querying quay.io directly. No `oc` CLI required.

## Usage

```
findpackage.sh [--all] <package> <ocp-version> [arch]
```

### Check a specific release

```bash
# What version of systemd is in OCP 4.18.32?
./findpackage.sh systemd-252 4.18.32

# Check for openssl across all component images (not just RHCOS)
./findpackage.sh --all openssl 4.18.32
```

### Search across z-stream releases

```bash
# Find the earliest 4.18.z release with systemd >= 252-32.el9_4.9
./findpackage.sh systemd-252-32.el9_4.9 4.18.x

# Same for aarch64
./findpackage.sh systemd-252-32.el9_4.9 4.18.x aarch64
```

When the version ends in `.x`, the script uses binary search to efficiently
find the **earliest** z-stream release where the package is at or above the
requested version, and confirms the latest release also satisfies the
requirement.

### Arguments

| Argument | Description |
|----------|-------------|
| `package` | RPM name-version-release (e.g., `systemd-252-32.el9_4.9`). For single-version mode, a partial match works (e.g., `systemd` or `systemd-252`). |
| `ocp-version` | Specific version (`4.18.32`) or wildcard (`4.18.x`) for z-stream search. |
| `arch` | Architecture. Default: `x86_64`. Options: `x86_64`, `aarch64`, `s390x`, `ppc64le`. |

### Options

| Option | Description |
|--------|-------------|
| `--all` | Scan all ~190 component images, not just the RHCOS image. Slow. |
| `--help` | Show usage. |

### Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `MAX_JOBS` | `10` | Max parallel image checks (only used with `--all`). |

## Requirements

- **podman** or **docker** — pulls and queries container images from quay.io
- **jq** — parses JSON image references from the release payload
- **curl** — queries the Quay.io API for available z-stream tags (search mode only)
- **sort -V** — version-aware sorting for RPM version comparison (GNU coreutils)
- **Registry credentials** — a Red Hat pull secret with `quay.io` access, configured
  in `~/.config/containers/auth.json` (podman) or `~/.docker/config.json` (docker).
  Download from https://console.redhat.com/openshift/install/pull-secret

## Architecture

### OCP release image structure

An OCP release (e.g., `quay.io/openshift-release-dev/ocp-release:4.18.32-x86_64`)
is a container image containing:

- `/release-manifests/image-references` — an ImageStream JSON mapping ~190
  component names to their container image digests at
  `quay.io/openshift-release-dev/ocp-v4.0-art-dev@sha256:...`
- Operator deployment manifests consumed by the Cluster Version Operator (CVO)

The component images themselves are not stored inside the release image — they
are referenced by immutable SHA256 digest.

### Where RPM packages live

- **RHCOS packages** (systemd, kernel, openssl, etc.) are in the
  `machine-os-images` component (OCP 4.13+) or `machine-os-content` (older).
  This image contains the full RHCOS filesystem with its RPM database.
- **Operator packages** are in individual component images (e.g., the
  `cluster-kube-apiserver-operator` image has its own RPMs).

By default, the script only checks the RHCOS image since that is where
host-level packages live. Use `--all` to scan every component image.

### Single-version mode

```
findpackage.sh <package> <specific-version>
```

1. Pull the release payload image
2. Extract `image-references` via `podman create` + `podman cp`
3. Locate the RHCOS image (`machine-os-images` or `machine-os-content`)
4. Run `rpm -qa` inside the RHCOS image and grep for the package
5. With `--all`: repeat for all ~190 component images in parallel

### Z-stream search mode

```
findpackage.sh <package-nvr> <major.minor.x>
```

1. Query the Quay.io API for all available z-stream tags
2. Parse the package NVR into name + version-release
3. **Binary search** across z-stream releases (ascending order):
   - For each probe: pull the release payload, extract the RHCOS image
     reference, run `rpm -qa --queryformat` to get the exact package version
   - Compare using `sort -V` version sorting
   - Narrow the search: if version < target, search newer; if >= target, search older
4. Converge on the **earliest** release with version >= target (~5 probes for 34 releases)
5. Verify the latest release also has >= target (confirms monotonicity)

### Optimizations

- **Binary search** — O(log n) probes instead of O(n). For a stream with 34
  z-stream releases, typically 5-6 image pulls instead of 34.
- **Digest caching** — if two releases reference the same RHCOS image digest,
  the RPM query result is reused without re-pulling.
- **Shared base layers** — OCP component images share RHEL base layers. After
  the first pull, subsequent images reuse cached layers.

### RPM version comparison

The script parses RPM Name-Version-Release (NVR) strings using standard
conventions:

```
systemd-252-32.el9_4.9.x86_64
│       │   │            │
│       │   │            └─ arch (stripped for comparison)
│       │   └─ release: 32.el9_4.9
│       └─ version: 252
└─ name: systemd
```

Versions are compared using `sort -V` (GNU version sort), which correctly
handles numeric segments (`el9_4.9` < `el9_4.10`).
