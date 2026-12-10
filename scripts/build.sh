#!/bin/bash
BUILD="${1:-${BUILD:-}}"
WORKDIR="${PWD}"
SCRIPT=$(readlink -f "$0")
SCRIPTDIR=$(dirname "${SCRIPT}")

source "$SCRIPTDIR/common.sh"
set -e

if [ -z "${BUILD}" ]; then
    BUILD="17"
elif ! [[ "${BUILD}" =~ ^[0-9]+$ ]]; then
    errorline "BUILD must be a number, got: ${BUILD}"
    exit 1
fi

PACKAGE_NAME="nagios-nrpe"
DEBIAN_MIRROR="${DEBIAN_MIRROR:-https://deb.debian.org/debian}"
SOURCE_SUITE="${SOURCE_SUITE:-unstable}"

# detect the build host distribution early: it selects a dedicated
# packaging overlay (debian.<codename>/) when one exists and becomes
# part of the package version suffix
DISTRO_CODENAME=$( . /etc/os-release 2>/dev/null; echo "${VERSION_CODENAME:-}" )
if [ -z "${DISTRO_CODENAME}" ]; then
    # EOL Debian releases (e.g. jessie) carry no VERSION_CODENAME;
    # the codename only appears parenthesized in VERSION
    DISTRO_CODENAME=$( . /etc/os-release 2>/dev/null; echo "${VERSION:-}" | sed -n 's/.*(\([^()]*\)).*/\1/p' )
fi
PACKAGING_OVERLAY=""
if [ -n "${DISTRO_CODENAME}" ] && [ -d "${SCRIPTDIR}/../debian.${DISTRO_CODENAME}" ]; then
    PACKAGING_OVERLAY="${SCRIPTDIR}/../debian.${DISTRO_CODENAME}"
fi

statusline "Run apt-get update to download source updates"
cd "${WORKDIR}"
apt-get update

# resolve the newest source package published in Debian so every
# supported distro is built from the same (latest) upstream release
statusline "Resolving latest ${PACKAGE_NAME} source package in Debian ${SOURCE_SUITE}"
# the index may carry multiple stanzas during version transitions;
# take only the first (newest) one
stanza=$(wget -qO- "${DEBIAN_MIRROR}/dists/${SOURCE_SUITE}/main/source/Sources.xz" \
    | xz -dc | sed -n "/^Package: ${PACKAGE_NAME}\$/,/^$/p" | sed '/^$/q')
BASE_VERSION=$(printf '%s\n' "${stanza}" | sed -n 's/^Version: //p' | head -n1)
SRC_DIRECTORY=$(printf '%s\n' "${stanza}" | sed -n 's/^Directory: //p' | head -n1)
mapfile -t SRC_FILES < <(printf '%s\n' "${stanza}" \
    | awk '/^Files:/{f=1;next} /^[^ \t]/{f=0} f && NF==3 {print $3}')
mapfile -t SRC_SHA256 < <(printf '%s\n' "${stanza}" \
    | awk '/^Checksums-Sha256:/{f=1;next} /^[^ \t]/{f=0} f && NF==3 {print $1"  "$3}')

if [ -z "${BASE_VERSION}" ] || [ -z "${SRC_DIRECTORY}" ] || [ "${#SRC_FILES[@]}" -eq 0 ]; then
    errorline "Failed to resolve latest ${PACKAGE_NAME} source package"
    exit 1
fi

BASE_MAJOR=$(echo "${BASE_VERSION}" | cut -d'-' -f1)
BASE_MINOR=$(echo "${BASE_VERSION}" | cut -d'-' -f2)
statusline "Found ${PACKAGE_NAME} ${BASE_VERSION}"

PACKAGES=("${PACKAGE_NAME}")

for PACKAGE in "${PACKAGES[@]}"; do
    CHECK_VERSION=1
    if [ -d "$SCRIPTDIR/download/${PACKAGE}-${BASE_MAJOR}" ]; then
        statusline "Copy local package ${PACKAGE}"
        cp -a "$SCRIPTDIR/download/${PACKAGE}-${BASE_MAJOR}" .
    elif [ -d "$SCRIPTDIR/download/${PACKAGE}" ]; then
        statusline "Copy local package ${PACKAGE}"
        cp -a "$SCRIPTDIR/download/${PACKAGE}" .
        CHECK_VERSION=0
    elif compgen -G "$SCRIPTDIR/download/${PACKAGE}_${BASE_MAJOR}.orig.tar.*" >/dev/null; then
        for tarball in "$SCRIPTDIR/download/${PACKAGE}_${BASE_MAJOR}".orig.tar.*; do
            statusline "Extracting $(basename "${tarball}")"
            tar xf "${tarball}"
        done

        # the debian tarball must be extracted into the source tree
        # extracted above, not into the working directory.
        srcdir=""
        for d in "${PACKAGE}"-*/; do
            if [ -d "$d" ]; then
                srcdir="${d%/}"
                break
            fi
        done

        for tarball in "$SCRIPTDIR/download/${PACKAGE}_${BASE_MAJOR}"-*.debian.tar.*; do
            [ -e "${tarball}" ] || continue
            if [ -z "${srcdir}" ]; then
                errorline "No ${PACKAGE}-* source directory found for $(basename "${tarball}")"
                exit 1
            fi
            statusline "Extracting $(basename "${tarball}") into ${srcdir}"
            tar xf "${tarball}" -C "${srcdir}"
        done
    else
        statusline "Fetching ${PACKAGE} ${BASE_VERSION}"
        for f in "${SRC_FILES[@]}"; do
            # wget -O forces overwrite; a plain wget would leave stale
            # files in place and write name collisions to ${f}.1
            wget -q -O "${f}" "${DEBIAN_MIRROR}/${SRC_DIRECTORY}/${f}"
        done
        # verify downloads against the sha256 checksums in the index
        if [ "${#SRC_SHA256[@]}" -gt 0 ]; then
            printf '%s\n' "${SRC_SHA256[@]}" | sha256sum -c - || {
                errorline "Checksum verification failed for downloaded source files"
                exit 1
            }
        fi
        dsc=$(printf '%s\n' "${SRC_FILES[@]}" | grep '\.dsc$' | head -n1)
        if [ -z "${dsc}" ]; then
            errorline "No .dsc file found for ${PACKAGE} ${BASE_VERSION}"
            exit 1
        fi
        # a previous run may have left an extracted tree behind;
        # dpkg-source -x refuses to overwrite an existing directory
        rm -rf "${PACKAGE}-${BASE_MAJOR}"
        dpkg-source -x "${dsc}"
    fi

    # switch to package (dpkg-source -x extracts to a deterministic dir name)
    if [ "$CHECK_VERSION" == "1" ]; then
        if [ -d "${PACKAGE}-${BASE_MAJOR}" ]; then
            cd "${PACKAGE}-${BASE_MAJOR}"
        else
            cd "${PACKAGE}"-*/
        fi
    else
        cd "${PACKAGE}"
    fi

    # swap in the dedicated packaging overlay when one exists for this
    # distribution (e.g. debian.jessie/ for debhelper-9-era systems)
    if [ -n "${PACKAGING_OVERLAY}" ]; then
        statusline "Using dedicated packaging debian.${DISTRO_CODENAME}"
        mv debian debian.upstream
        cp -a "${PACKAGING_OVERLAY}" debian
        # the overlay ships no quilt series: reuse upstream's, since its
        # patches were already applied to the tree by dpkg-source -x.
        # Also reuse the resolved source's changelog: the overlays only carry
        # build-system compatibility files and must not select the package
        # version.
        mkdir -p debian/patches
        cp -a debian.upstream/patches/. debian/patches/
        cp -a debian.upstream/changelog debian/changelog
        rm -rf debian.upstream
    fi

    # install build dependencies declared by the extracted debian/control
    statusline "Install build dependencies"
    missing=$(dpkg-checkbuilddeps 2>&1 | sed -n 's/.*[Uu]nmet build dependencies: //p' \
        | sed -e 's/([^)]*)//g; s/\[[^]]*\]//g; s/<[^>]*>//g; s/ *| *[^ ]*//g' \
              -e 's/\bdebhelper-compat\b/debhelper/g' \
        | tr ' ,' '\n' | sed -e 's/^[[:space:]]*//; s/[[:space:]]*$//' -e '/^$/d' | sort -u)
    if [ -n "${missing}" ]; then
        apt-get -y install --no-install-recommends ${missing}
        # fail loudly if some dependency still cannot be satisfied
        dpkg-checkbuilddeps
    fi

    if [ -e "$SCRIPTDIR/prepare/${PACKAGE}.sh" ]; then
        mkdir -p debian
        cp "$SCRIPTDIR/prepare/${PACKAGE}.sh" debian/prepare.sh
        statusline "Running prepare/${PACKAGE}.sh"
        # run in a subshell so its "set -euo pipefail" does not leak into us
        bash ./debian/prepare.sh
    fi

    # note: old dpkg-parsechangelog (jessie) requires the -l<file> form
    # with an attached argument, and defaults to debian/changelog anyway
    VERSION=$(dpkg-parsechangelog -S Version)
    if [ -z "$VERSION" ]; then
        errorline "Failed to fetch package version!"
        exit 1
    fi

    MAJOR=$(echo "${VERSION}" | cut -d'-' -f1)
    MINOR=$(echo "${VERSION}" | cut -d'-' -f2)
    statusline "Found ${PACKAGE} ${VERSION}"
    if [ "$CHECK_VERSION" == "1" ]; then
        if [ "$MAJOR" != "$BASE_MAJOR" ]; then
            errorline "Major $BASE_MAJOR does not match package major $MAJOR"
            exit 1
        fi

        if [ "$MINOR" != "$BASE_MINOR" ]; then
            errorline "WARN: Minor $BASE_MINOR does not match package minor $MINOR"
        fi
    else
        MINOR="1"
    fi

    # Debian/Ubuntu revisions can contain non-numeric suffixes
    # (e.g. "1ubuntu3" or "1+deb12u1") which break the arithmetic
    # below; use only the leading numeric part.
    MINOR_NUM="${MINOR%%[^0-9]*}"
    CUSTOM_MINOR=$((10#${MINOR_NUM:-0}*1000+${BUILD}))

    # append the distro codename so every target gets a unique package
    # version - the APT repo publisher dedups on name+version and
    # reprepro stores one pool file per version
    DISTRO_SUFFIX="~${DISTRO_CODENAME:-local}1"

    # dpkg expects the upstream tarball as <pkg>_<upstream-version>.orig.tar.*
    # (no Debian revision, no epoch). Only create it if it is not already
    # present - "apt source" downloads the real one, and repacking the
    # extracted tree would bake already-applied quilt patches into it.
    UPSTREAM="${MAJOR#*:}"
    if ! compgen -G "../${PACKAGE}_${UPSTREAM}.orig.tar.*" >/dev/null; then
        tar -cjf "../${PACKAGE}_${UPSTREAM}.orig.tar.bz2" --exclude=debian --exclude=.pc --exclude-vcs .
    fi
    if [ -d "$SCRIPTDIR/patches/${PACKAGE}" ]; then
        for x in "$SCRIPTDIR/patches/${PACKAGE}"/*; do
            [ -e "${x}" ] || continue
            # 'legacy_*' patches carry EOL-distribution compatibility
            # fixes; they must not be applied to the modern builds
            case "$(basename "${x}")" in
                legacy_*)
                    if [ -z "${PACKAGING_OVERLAY}" ]; then
                        continue
                    fi
                    ;;
            esac
            statusline "Add patch $(basename "${x}") to ${PACKAGE}"
            mkdir -p debian/patches/
            cp -v "${x}" debian/patches/
            basename "${x}" >> debian/patches/series
        done
    fi

    # dpkg-source can silently skip preparation of the remaining quilt series
    # when the next patch no longer applies. Apply the series explicitly and
    # verify every entry so a source-update patch mismatch can never produce
    # a deceptively successful but unhardened package.
    if [ -s debian/patches/series ]; then
        statusline "Verify quilt patch series"
        dpkg-source --before-build .
        missing_patches=""
        while IFS= read -r series_line; do
            patch_name=$(printf '%s\n' "${series_line}" | awk '{print $1}')
            case "${patch_name}" in
                ''|'#'*)
                    continue
                    ;;
            esac
            if ! grep -qxF "${patch_name}" .pc/applied-patches 2>/dev/null; then
                missing_patches="${missing_patches} ${patch_name}"
            fi
        done < debian/patches/series
        if [ -n "${missing_patches}" ]; then
            errorline "Quilt patches were not applied:${missing_patches}"
            exit 1
        fi
    fi

    cat <<EOF >debian/changelog.2
${PACKAGE} (${MAJOR}-${CUSTOM_MINOR}${DISTRO_SUFFIX}) stable; urgency=medium

  * Custom build

 -- Builder <domain@example.com>  $(LC_ALL=C date '+%a, %d %b %Y %H:%M:%S %z')

EOF
    cat debian/changelog >>debian/changelog.2
    mv debian/changelog.2 debian/changelog
    statusline "Start build process"
    DEB_BUILD_OPTIONS="noautodbgsym nocheck nodocs" dpkg-buildpackage -j"$(nproc)" -d -us -uc -b
    cd ..
done

statusline "FINISHED SUCCESSFULLY!"
