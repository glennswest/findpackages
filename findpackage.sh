#!/bin/bash
# findpackage.sh - Find RPM packages in OCP release component images
# Queries quay.io directly using podman/docker, no 'oc' required.
#
# Usage: findpackage.sh [--all] <package> <ocp-version> [arch]
# Examples:
#   findpackage.sh systemd-252-32.el9_4.9 4.18.32
#   findpackage.sh systemd-252-32.el9_4.9 4.18.x

set -euo pipefail

SCAN_ALL=false

usage() {
    cat <<EOF
Usage: $0 [--all] <package> <ocp-version> [arch]

Search OCP release images for a specific RPM package.

When ocp-version ends in .x (e.g., 4.18.x), uses binary search to find
the earliest z-stream release containing the requested package version
or higher, and confirms all later releases also satisfy the requirement.

Arguments:
  package       RPM name-version-release to search for (e.g., systemd-252-32.el9_4.9)
  ocp-version   OCP version (e.g., 4.18.32) or wildcard (e.g., 4.18.x)
  arch          Architecture (default: x86_64)

Options:
  --all         Scan all component images, not just RHCOS

Environment:
  MAX_JOBS      Max parallel image checks (default: 10)

Examples:
  $0 systemd-252-32.el9_4.9 4.18.32
  $0 systemd-252-32.el9_4.9 4.18.x
  $0 --all openssl 4.17.10
EOF
    exit 1
}

# Parse options
while [[ "${1:-}" == --* ]]; do
    case "$1" in
        --all) SCAN_ALL=true; shift ;;
        --help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

[ $# -lt 2 ] && usage

PACKAGE="$1"
OCP_VERSION="$2"
ARCH="${3:-x86_64}"
MAX_JOBS="${MAX_JOBS:-10}"

# Detect container runtime
if command -v podman &>/dev/null; then
    RUNTIME=podman
elif command -v docker &>/dev/null; then
    RUNTIME=docker
else
    echo "Error: podman or docker is required" >&2
    exit 1
fi

# Check for sort -V
if ! printf '1\n2\n' | sort -V &>/dev/null; then
    echo "Error: sort -V not available. Install coreutils." >&2
    exit 1
fi

# --- NVR parsing ---
# Parse RPM name-version-release string into components
# Input: systemd-252-32.el9_4.9 or systemd-252-32.el9_4.9.x86_64
# Output: NAME VERSION-RELEASE
parse_nvr() {
    local nvr="$1"
    # Strip arch suffix if present
    nvr=$(echo "$nvr" | sed -E 's/\.(x86_64|aarch64|s390x|ppc64le|noarch)$//')
    local release="${nvr##*-}"
    local name_ver="${nvr%-*}"
    local version="${name_ver##*-}"
    local name="${name_ver%-*}"
    echo "$name" "$version-$release"
}

# Compare two version-release strings
# Returns: lt, eq, or gt
compare_vr() {
    local vr1="$1" vr2="$2"
    if [ "$vr1" = "$vr2" ]; then
        echo "eq"
    elif [ "$(printf '%s\n%s\n' "$vr1" "$vr2" | sort -V | head -1)" = "$vr1" ]; then
        echo "lt"
    else
        echo "gt"
    fi
}

# --- Registry helpers ---

# Get sorted z-stream releases for a major.minor version (descending)
get_zstream_releases() {
    local major_minor="$1" arch="$2"
    local escaped="${major_minor//./\\.}"
    curl -s "https://quay.io/api/v1/repository/openshift-release-dev/ocp-release/tag/?limit=200&filter_tag_name=like:${major_minor}.%25-${arch}" 2>/dev/null | \
        jq -r '.tags[].name' 2>/dev/null | \
        grep -E "^${escaped}\.[0-9]+-${arch}$" | \
        sed "s/-${arch}$//" | \
        sort -V -r
}

# Extract RHCOS image pullspec from a release payload
# Outputs: component_name<TAB>image_pullspec
get_rhcos_ref() {
    local release_image="$1" tmpdir="$2"
    local cid refs

    cid=$($RUNTIME create --quiet "$release_image" 2>/dev/null) || return 1
    $RUNTIME cp "$cid:/release-manifests/image-references" "$tmpdir/refs.json" 2>/dev/null
    $RUNTIME rm "$cid" &>/dev/null

    for candidate in machine-os-images machine-os-content; do
        local ref
        ref=$(jq -r ".spec.tags[] | select(.name == \"$candidate\") | .from.name" "$tmpdir/refs.json" 2>/dev/null)
        if [ -n "$ref" ] && [ "$ref" != "null" ]; then
            printf '%s\t%s\n' "$candidate" "$ref"
            return 0
        fi
    done
    return 1
}

# Query RPM packages from an image, output as NAME<TAB>VERSION-RELEASE lines
query_rpms() {
    local image="$1"
    $RUNTIME run --rm "$image" rpm -qa --queryformat '%{NAME}\t%{VERSION}-%{RELEASE}\n' 2>/dev/null
}

# --- Check a single image for the package (used by --all mode) ---
check_image() {
    local name="$1" image="$2" package="$3" tmpdir="$4" runtime="$5"
    local rpms match

    rpms=$($runtime run --rm "$image" rpm -qa 2>/dev/null) || {
        touch "$tmpdir/fail/$name"
        return 0
    }

    match=$(echo "$rpms" | grep -F "$package") || true

    if [ -n "$match" ]; then
        {
            echo "$name"
            echo "$image"
            echo "$match"
        } > "$tmpdir/out/$name"
    fi
    touch "$tmpdir/done/$name"
}

export -f check_image

# =======================================================================
# Main
# =======================================================================

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

if [[ "$OCP_VERSION" == *.x ]]; then
    # ---------------------------------------------------------------
    # SEARCH MODE: binary search through z-streams
    # ---------------------------------------------------------------
    MAJOR_MINOR="${OCP_VERSION%.x}"

    read -r PKG_NAME TARGET_VR <<< "$(parse_nvr "$PACKAGE")"

    echo "Package name:    $PKG_NAME"
    echo "Target version:  $TARGET_VR"
    echo "Release stream:  $MAJOR_MINOR.z ($ARCH)"
    echo "Runtime:         $RUNTIME"
    echo ""

    echo "Fetching available releases..."
    RELEASES_DESC=$(get_zstream_releases "$MAJOR_MINOR" "$ARCH")
    # Store in ascending order for binary search
    RELEASES_ASC=$(echo "$RELEASES_DESC" | sort -V)
    REL_COUNT=$(echo "$RELEASES_ASC" | wc -l | tr -d ' ')
    echo "Found $REL_COUNT z-stream releases"
    echo ""

    # Convert to indexed array (bash 3.2 compatible)
    i=0
    while IFS= read -r rel; do
        eval "REL_ARR_$i=\"$rel\""
        i=$((i + 1))
    done <<< "$RELEASES_ASC"

    # Digest → VR cache (file-based for bash 3.2 compat)
    mkdir -p "$TMPDIR/vr_cache"

    # Check a release, return VR via $TMPDIR/last_vr
    # Also caches by RHCOS digest to avoid re-pulling same image
    check_release() {
        local rel="$1"
        local release_image="quay.io/openshift-release-dev/ocp-release:${rel}-${ARCH}"

        # Get RHCOS ref
        local rhcos_line rhcos_image rhcos_digest
        rhcos_line=$(get_rhcos_ref "$release_image" "$TMPDIR") || {
            echo "" > "$TMPDIR/last_vr"
            echo "" > "$TMPDIR/last_image"
            return 1
        }
        rhcos_image=$(echo "$rhcos_line" | cut -f2)
        rhcos_digest=$(echo "$rhcos_image" | grep -o 'sha256:.*')
        echo "$rhcos_image" > "$TMPDIR/last_image"

        # Check digest cache
        local cache_file="$TMPDIR/vr_cache/${rhcos_digest//\//_}"
        if [ -f "$cache_file" ]; then
            cat "$cache_file" > "$TMPDIR/last_vr"
            printf "(cached) "
            return 0
        fi

        # Pull and query RPMs
        local rpms found_line found_vr
        rpms=$(query_rpms "$rhcos_image") || {
            echo "" > "$TMPDIR/last_vr"
            echo "" > "$cache_file"
            return 1
        }

        found_line=$(echo "$rpms" | awk -F'\t' -v pkg="$PKG_NAME" '$1 == pkg {print; exit}')
        found_vr=$(echo "$found_line" | cut -f2)

        echo "$found_vr" > "$TMPDIR/last_vr"
        echo "$found_vr" > "$cache_file"
    }

    echo "Binary search across $REL_COUNT releases..."
    echo "(looking for earliest release with $PKG_NAME >= $TARGET_VR)"
    echo ""

    # Binary search: find the leftmost release where version >= target.
    # Assumes package versions are monotonically non-decreasing across z-streams.
    lo=0
    hi=$((REL_COUNT - 1))
    STEP=1

    while [ "$lo" -lt "$hi" ]; do
        mid=$(( (lo + hi) / 2 ))
        eval "rel=\$REL_ARR_$mid"

        printf "  [step %d] OCP %-12s " "$STEP" "$rel:"

        check_release "$rel" 2>/dev/null

        found_vr=$(cat "$TMPDIR/last_vr")

        if [ -z "$found_vr" ]; then
            printf "%s not present\n" "$PKG_NAME"
            # Package missing — treat as lower, search newer releases
            lo=$((mid + 1))
        else
            cmp=$(compare_vr "$found_vr" "$TARGET_VR")
            case "$cmp" in
                lt) printf "%s-%s  (lower)\n" "$PKG_NAME" "$found_vr"
                    lo=$((mid + 1))
                    ;;
                eq|gt)
                    if [ "$cmp" = "eq" ]; then
                        printf "%s-%s  (exact match)\n" "$PKG_NAME" "$found_vr"
                    else
                        printf "%s-%s  (>= target)\n" "$PKG_NAME" "$found_vr"
                    fi
                    hi=$mid
                    ;;
            esac
        fi
        STEP=$((STEP + 1))
    done

    # lo == hi — this is our candidate for earliest release with >= target
    eval "RESULT_REL=\$REL_ARR_$lo"

    printf "\n  Verifying OCP %-12s " "$RESULT_REL:"
    check_release "$RESULT_REL" 2>/dev/null
    RESULT_VR=$(cat "$TMPDIR/last_vr")
    RESULT_IMAGE=$(cat "$TMPDIR/last_image")

    if [ -z "$RESULT_VR" ]; then
        printf "%s not present\n" "$PKG_NAME"
        echo ""
        echo "$PKG_NAME >= $TARGET_VR not found in any $MAJOR_MINOR.z release"
        exit 1
    fi

    RESULT_CMP=$(compare_vr "$RESULT_VR" "$TARGET_VR")

    if [ "$RESULT_CMP" = "lt" ]; then
        printf "%s-%s  (lower)\n" "$PKG_NAME" "$RESULT_VR"
        echo ""
        echo "=== Result ==="
        echo "No $MAJOR_MINOR.z release contains $PKG_NAME >= $TARGET_VR"
        echo "Latest available: $PKG_NAME-$RESULT_VR in OCP $RESULT_REL"
        exit 1
    fi

    if [ "$RESULT_CMP" = "eq" ]; then
        printf "%s-%s  (exact match)\n" "$PKG_NAME" "$RESULT_VR"
    else
        printf "%s-%s  (>= target)\n" "$PKG_NAME" "$RESULT_VR"
    fi

    # Verify every release from the found one to the latest
    eval "LATEST_REL=\$REL_ARR_$((REL_COUNT - 1))"
    VERIFY_OK=true
    VERIFY_WARN=""

    if [ "$lo" -lt "$((REL_COUNT - 1))" ]; then
        echo ""
        echo "Verifying all releases from $RESULT_REL to $LATEST_REL..."
        idx=$((lo + 1))
        while [ "$idx" -lt "$REL_COUNT" ]; do
            eval "vrel=\$REL_ARR_$idx"
            printf "  OCP %-12s " "$vrel:"

            check_release "$vrel" 2>/dev/null
            vvr=$(cat "$TMPDIR/last_vr")

            if [ -z "$vvr" ]; then
                printf "%s not present (WARNING)\n" "$PKG_NAME"
                VERIFY_OK=false
                VERIFY_WARN="$VERIFY_WARN $vrel(missing)"
            else
                vcmp=$(compare_vr "$vvr" "$TARGET_VR")
                if [ "$vcmp" = "lt" ]; then
                    printf "%s-%s  (WARNING: lower!)\n" "$PKG_NAME" "$vvr"
                    VERIFY_OK=false
                    VERIFY_WARN="$VERIFY_WARN $vrel($PKG_NAME-$vvr)"
                else
                    printf "%s-%s  (ok)\n" "$PKG_NAME" "$vvr"
                fi
            fi
            idx=$((idx + 1))
        done
    fi

    echo ""
    echo "=== Result ==="
    echo "Earliest release with $PKG_NAME >= $TARGET_VR: OCP $RESULT_REL"
    echo "  Version: $PKG_NAME-$RESULT_VR"
    echo "  RHCOS:   $RESULT_IMAGE"
    if [ "$VERIFY_OK" = true ]; then
        echo "  All releases from $RESULT_REL to $LATEST_REL verified >= $TARGET_VR"
    else
        echo "  WARNING: some releases did NOT satisfy >= $TARGET_VR:$VERIFY_WARN"
    fi

else
    # ---------------------------------------------------------------
    # SINGLE VERSION MODE
    # ---------------------------------------------------------------
    RELEASE_IMAGE="quay.io/openshift-release-dev/ocp-release:${OCP_VERSION}-${ARCH}"

    echo "Release: $RELEASE_IMAGE"
    echo "Package: $PACKAGE"
    echo "Runtime: $RUNTIME"
    echo ""

    echo "Pulling release payload..."
    CID=$($RUNTIME create --quiet "$RELEASE_IMAGE" 2>/dev/null) || {
        echo "Error: failed to pull $RELEASE_IMAGE" >&2
        exit 1
    }
    $RUNTIME cp "$CID:/release-manifests/image-references" "$TMPDIR/refs.json"
    $RUNTIME rm "$CID" &>/dev/null

    TOTAL=$(jq '.spec.tags | length' "$TMPDIR/refs.json")
    echo "Found $TOTAL component images"
    echo ""

    jq -r '.spec.tags[] | "\(.name)\t\(.from.name)"' "$TMPDIR/refs.json" > "$TMPDIR/components.tsv"

    mkdir -p "$TMPDIR/out" "$TMPDIR/done" "$TMPDIR/fail"

    # Check RHCOS image first
    RHCOS_NAME=""
    RHCOS_IMAGE=""

    for candidate in machine-os-images machine-os-content; do
        line=$(grep "^${candidate}"$'\t' "$TMPDIR/components.tsv" 2>/dev/null || true)
        if [ -n "$line" ]; then
            RHCOS_NAME=$(echo "$line" | cut -f1)
            RHCOS_IMAGE=$(echo "$line" | cut -f2)
            break
        fi
    done

    if [ -n "$RHCOS_IMAGE" ]; then
        echo "Checking RHCOS image ($RHCOS_NAME)..."
        rpms=$($RUNTIME run --rm "$RHCOS_IMAGE" rpm -qa 2>/dev/null) || rpms=""

        if [ -n "$rpms" ]; then
            match=$(echo "$rpms" | grep -F "$PACKAGE") || true
            if [ -n "$match" ]; then
                echo ""
                echo "=== RHCOS Packages ==="
                echo "$match"
                echo "  Image: $RHCOS_IMAGE"
                {
                    echo "$RHCOS_NAME"
                    echo "$RHCOS_IMAGE"
                    echo "$match"
                } > "$TMPDIR/out/$RHCOS_NAME"
            else
                echo "  Not found in RHCOS image"
            fi
            touch "$TMPDIR/done/$RHCOS_NAME"
        else
            echo "  Warning: failed to query RHCOS image"
            touch "$TMPDIR/fail/$RHCOS_NAME"
        fi
        echo ""
    else
        echo "Warning: no RHCOS image found in release"
        echo ""
    fi

    # Optionally scan all remaining component images
    if [ "$SCAN_ALL" = true ]; then
        echo "Scanning all remaining component images (max $MAX_JOBS parallel)..."
        echo ""

        LAUNCHED=0
        while IFS=$'\t' read -r NAME IMAGE; do
            [ "$NAME" = "$RHCOS_NAME" ] && continue

            check_image "$NAME" "$IMAGE" "$PACKAGE" "$TMPDIR" "$RUNTIME" &
            LAUNCHED=$((LAUNCHED + 1))

            while [ "$(jobs -r | wc -l)" -ge "$MAX_JOBS" ]; do
                DONE_COUNT=$(ls "$TMPDIR/done" 2>/dev/null | wc -l | tr -d ' ')
                MATCH_COUNT=$(ls "$TMPDIR/out" 2>/dev/null | wc -l | tr -d ' ')
                printf '\r  [%d/%d checked, %d matches so far]' "$DONE_COUNT" "$TOTAL" "$MATCH_COUNT"
                sleep 1
            done
        done < "$TMPDIR/components.tsv"

        while [ "$(jobs -r | wc -l)" -gt 0 ]; do
            DONE_COUNT=$(ls "$TMPDIR/done" 2>/dev/null | wc -l | tr -d ' ')
            MATCH_COUNT=$(ls "$TMPDIR/out" 2>/dev/null | wc -l | tr -d ' ')
            printf '\r  [%d/%d checked, %d matches so far]' "$DONE_COUNT" "$TOTAL" "$MATCH_COUNT"
            sleep 1
        done
        wait

        printf '\r  [%d/%d checked, done]                    \n' "$TOTAL" "$TOTAL"
    fi

    # Report results
    FAIL_COUNT=$(ls "$TMPDIR/fail" 2>/dev/null | wc -l | tr -d ' ')
    if [ "$FAIL_COUNT" -gt 0 ]; then
        echo ""
        echo "Warning: $FAIL_COUNT image(s) failed to check (pull error or no rpm)"
    fi

    echo ""
    echo "=== Results ==="

    FOUND=0
    for f in "$TMPDIR/out"/*; do
        [ -f "$f" ] || continue
        name=$(sed -n '1p' "$f")
        image=$(sed -n '2p' "$f")
        echo "Component: $name"
        echo "  Image:   $image"
        echo "  Packages:"
        sed -n '3,$p' "$f" | while read -r pkg; do
            echo "    $pkg"
        done
        echo ""
        FOUND=$((FOUND + 1))
    done

    if [ "$FOUND" -eq 0 ]; then
        echo "No matches found for '$PACKAGE'"
    else
        echo "Found in $FOUND component image(s)"
    fi
fi
