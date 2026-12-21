# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: 2026 Aryan Ameri <github@aryan.ameri.coffee>

# Renovate moves these two in one PR; its regex needs them adjacent and in
# this order, and follows Radarr's stable releases alone. The version is
# all four numbers: the image is tagged with it (app-publish.yml reads it
# from this line, by the name build.yml gives as version-arg), the
# assemblies carry it, and the probe compares it with the version Radarr
# reports. The fetch stage checks out the commit and asserts the release's
# tag still names it.
ARG RADARR_VERSION=7.1.2.11103
ARG RADARR_COMMIT=20851c9cdf742c91a2d2d44a025ff0bf5d86273b
# The runtime: Docker Hardened Images' ASP.NET Core on Debian 13, with ICU,
# OpenSSL and the .NET runtime the app runs on, no shell and no package
# manager, and its nonroot user 65532. The app is built framework-dependent,
# so a rebuild of this image patches the runtime. CI verifies its signature
# by Docker before anything is built, as it does every stage's image below.
ARG RUNTIME_IMAGE=dhi.io/aspnetcore:10.0.16-debian13@sha256:e6e78047cc75887e73e2bf5f46be890244da32f93fff9c5f6bb2afe459f49fd0

# The same image as the frontend's, which ships git and CA certificates.
FROM dhi.io/node:26.15.1-debian13-dev@sha256:ccd41e196d97e7240b33b7c1cb99ffa239da64172c71170637927d558893725f AS fetch
ARG RADARR_VERSION
ARG RADARR_COMMIT
# git checks a fetch by commit against its hash. The tag is asked for
# separately, peeled if it is ever annotated, so a tag moved upstream fails
# the build instead of shipping a commit no release names. The fetch and
# the tag lookup each get three retries, 10s, 30s and 90s apart, so one
# dropped connection does not cost the daily slot. The remote is named so
# that the .NET build's Source Link finds the repository it came from.
RUN set -eux; \
    retry() { \
        for delay in 10 30 90; do "$@" && return 0; sleep "${delay}"; done; \
        "$@"; \
    }; \
    git init -q /src; \
    git -C /src remote add origin https://github.com/Radarr/Radarr.git; \
    retry git -C /src fetch -q --depth 1 origin "${RADARR_COMMIT}"; \
    git -C /src checkout -q --detach FETCH_HEAD; \
    head=$(git -C /src rev-parse HEAD); \
    test "${head}" = "${RADARR_COMMIT}"; \
    retry git -C /src ls-remote origin \
        "refs/tags/v${RADARR_VERSION}" "refs/tags/v${RADARR_VERSION}^{}" >/tmp/tag; \
    tagged=$(awk -v tag="refs/tags/v${RADARR_VERSION}" \
        '$2 == tag "^{}" { peeled = $1 } $2 == tag { plain = $1 } END { print (peeled != "" ? peeled : plain) }' /tmp/tag); \
    if [ "${tagged}" != "${RADARR_COMMIT}" ]; then \
        echo "tag v${RADARR_VERSION} names '${tagged}', the Containerfile pins ${RADARR_COMMIT}" >&2; \
        exit 1; \
    fi

# The UI, as upstream's build.sh builds it, with webpack, into _output/UI.
# yarn 1.22.22 ships in the image, and yarn.lock pins every package by its
# sha512. No dependency's install script runs: Radarr's own package.json
# has none, the build needs none, and an install script is how most
# malicious npm releases have run, so a compromised package that reaches
# yarn.lock through upstream has one way fewer to act. NODE_ENV stays unset
# for the install, where production would skip the devDependencies webpack
# is among; --env production makes webpack's build a production one.
FROM dhi.io/node:26.15.1-debian13-dev@sha256:ccd41e196d97e7240b33b7c1cb99ffa239da64172c71170637927d558893725f AS frontend
WORKDIR /src
COPY --from=fetch /src ./
RUN yarn install --frozen-lockfile --ignore-scripts --network-timeout 120000 \
    && yarn run build --env production

# The backend, framework-dependent for this stage's own architecture.
FROM dhi.io/dotnet:10.0.405-sdk-debian13@sha256:4a734644e31c0578132757a39745e93f9df036e2715db8e26dfa0382e6786e71 AS backend
ARG RADARR_VERSION
ARG TARGETARCH
# Upstream keeps no lock file, and pins every package by an exact version
# from nuget.org alone, which signs each one: NuGet checks those signatures
# here.
ENV DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    DOTNET_NUGET_SIGNATURE_VERIFICATION=true
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
WORKDIR /src
COPY --from=fetch /src ./
COPY test/global-json.sh /tmp/global-json.sh
# The one change made to an upstream file, which never leaves this stage.
# global.json pins the SDK with no roll-forward policy, which accepts only
# that feature band, so an SDK of a later band, which Renovate moves this
# stage's image to, would refuse to build. The script keeps upstream's
# version as the floor and accepts any later band of the same major and
# minor, after checking that major and minor are this image's: a .NET
# major on one side alone fails here, with the steps to take. dotnet asked
# from / reports the image's own SDK, since no global.json is in the way
# there; asked from the source, it would refuse before the rewrite.
# hadolint's DL3003 asks for WORKDIR in place of that cd, which lasts for
# the one command substitution: WORKDIR would move the whole RUN away from
# the source.
# hadolint ignore=DL3003
RUN sdk=$(cd / && dotnet --version); /tmp/global-json.sh global.json "${sdk}"
# The properties restore and publish share, one per line, in a response
# file both read. The version is passed rather than left at upstream's
# 10.0.0.*, which runs as a development build, with analytics and Sentry
# forced on whatever the user sets; -p: overrides it, and the branch,
# without editing Directory.Build.props. The branch is master, upstream's
# own name for its stable releases. Upstream treats every warning as an
# error, NuGet's audit of known advisories among them, so a new advisory
# against any package an already-pinned commit restores would fail the
# build, and hold back every update, the runtime's patches included, until
# upstream moves. Those four stay warnings here, printed in the build log:
# ci's scan already blocks a package with an advisory the image does not
# already ship. %3B is msbuild's escaped semicolon, which keeps the four in
# one property.
# Upstream sets TargetLatestRuntimePatch for its self-contained releases.
# In this framework-dependent build it would make the app need the runtime
# patch its SDK knows, so an SDK that DHI publishes before the matching
# runtime would build an app that does not start. Off, the app asks for
# 10.0.0 and runs on the runtime image's newest patch.
RUN case "${TARGETARCH}" in \
        amd64) rid=linux-x64 ;; \
        arm64) rid=linux-arm64 ;; \
        *) echo "no .NET runtime identifier for ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    printf '%s\n' -p:Configuration=Release -p:Platform=Posix -p:SelfContained=false \
        -p:TargetLatestRuntimePatch=false \
        "-p:RuntimeIdentifiers=${rid}" "-p:AssemblyVersion=${RADARR_VERSION}" \
        -p:AssemblyConfiguration=master -p:EnableAnalyzers=false -p:SentryUploadSymbols=false \
        -p:WarningsNotAsErrors=NU1901%3BNU1902%3BNU1903%3BNU1904 \
        >/tmp/build.rsp; \
    printf '%s\n' "${rid}" >/tmp/rid
RUN dotnet msbuild src/Radarr.sln -t:Restore @/tmp/build.rsp
# Everything it needs was restored above, so the publish runs offline.
RUN --network=none dotnet msbuild src/Radarr.sln -t:PublishAllRids @/tmp/build.rsp
# /app/bin as upstream's Linux package lays it out, without the Windows and
# service helpers, and without Radarr.Update, the in-app updater the image
# never runs, which publish writes to a folder of its own: package_info
# names Docker as the update mechanism, and upstream reads it only from
# beside a directory named bin. Publish writes the app under its target
# framework, _output/net10.0 today, which a .NET major moves, so the folder
# is found rather than named, and must be the only one: none means publish
# wrote it somewhere else, and with several nothing says which is the app.
# nullglob, for the find alone, makes no match an empty list rather than
# the pattern itself. Publish writes NuGet's ffprobe among the app's files,
# which the build needs restored; it is removed here, and nothing named
# ffprobe may remain in /out, because the image's ffprobe comes from the
# carrier below, and a second one is one more binary to patch. Branch is
# master, the branch upstream's stable releases come from.
RUN rid=$(</tmp/rid); \
    shopt -s nullglob; \
    published=(_output/net*/"${rid}"/publish); \
    shopt -u nullglob; \
    if ((${#published[@]} != 1)); then \
        echo "ERROR: ${#published[@]} folders match _output/net*/${rid}/publish, where publish writes the app to one: ${published[*]:-none}." >&2; \
        exit 1; \
    fi; \
    mkdir -p /out/config; \
    cp -a "${published[0]}" /out/bin; \
    rm /out/bin/Radarr.Windows.* /out/bin/ServiceInstall* /out/bin/ServiceUninstall*; \
    test ! -e /out/bin/Radarr.Update; \
    rm /out/bin/ffprobe; \
    if [ -n "$(find /out -iname 'ffprobe*')" ]; then \
        echo "ERROR: publish wrote ffprobe somewhere besides /out/bin/ffprobe, which the carrier's replaces: $(find /out -iname 'ffprobe*')" >&2; \
        exit 1; \
    fi; \
    printf '%s\n' "PackageVersion=${RADARR_VERSION}" \
        'PackageAuthor=[divbast](https://github.com/divbast/radarr-oci-image)' \
        UpdateMethod=Docker Branch=master >/out/package_info
COPY test/runtime-major.sh /tmp/runtime-major.sh
# With no default of its own, RUNTIME_IMAGE takes the global one at the
# top of this file, which the runtime stage is built FROM. It is declared
# here, for the check alone: BuildKit gives every ARG in scope to each
# later RUN as its environment, and so to its cache key, and declared any
# higher it would have a new runtime pin rebuild the restore and publish.
# It stands alone, with nothing after it on its line: Renovate reads ARG
# NAME VALUE as NAME=VALUE, so anything there would become the runtime
# pin it moves.
ARG RUNTIME_IMAGE
# An app built for one .NET does not start on another's runtime, and
# nothing else would say so: the script compares the .NET the shipped
# runtimeconfigs name with the one leading the runtime image's tag, and
# fails a mismatch with the steps to take. It reads /out/bin once nothing
# more is written there, so what it passes is what ships.
RUN /tmp/runtime-major.sh /out/bin "${RUNTIME_IMAGE}"

# ffprobe, which Radarr runs to read media files, built once in
# divbast/native-tools from FFmpeg's source and attested there: ci's
# divbast-verify-images checks the attestation of this digest before the
# image builds, and Renovate moves the digest. It holds ffprobe alone, with
# every video decoder, dav1d linked in and no network protocol, so it reads
# the bit depth and the HDR format of a file, which a decoder-less ffprobe
# does not. The one digest is every later stage's.
FROM ghcr.io/divbast/ffmpeg:servarr@sha256:686ecb35b6745871ac996eaf7c695c2fee48cd3dcb74016a6ee0f075f667e052 AS ffprobe

# The runtime image as a stage of its own, for the check below to read the
# libraries of: COPY --from takes no variable.
FROM ${RUNTIME_IMAGE} AS runtime

# The check ffprobe must pass: position-independent, bound at load, with a
# read-only relocation table, and needing no library the runtime image does
# not ship, read from that image's own tree. The Go -dev image has readelf.
# The binary the final image copies is the one this stage checked.
FROM dhi.io/golang:1.27.5-debian13-dev@sha256:96d806c2db501bfef331362e2e63e046978fe86702beae0024cf0b243eb03bbd AS ffprobe-check
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
COPY --from=runtime /usr/lib /runtime/usr/lib
RUN install -d /usr/local/bin && cat >/usr/local/bin/check-elf <<'EOF' && chmod 0755 /usr/local/bin/check-elf
#!/bin/bash
set -euo pipefail
bin=$1
# Each command's output is read to the end before it is matched: grep -q
# stops at the first match, and under pipefail the command it leaves
# writing can fail the pipeline at random. A command that fails leaves
# its output empty, so the check fails as it did.
hdr=$(readelf -h "${bin}") || hdr=
grep -q 'Type: *DYN' <<<"${hdr}" || { echo "ERROR: ${bin} is not position-independent" >&2; exit 1; }
dyn=$(readelf -d "${bin}") || dyn=
grep -Eq 'BIND_NOW|FLAGS_1.* NOW' <<<"${dyn}" || { echo "ERROR: ${bin} is not bound at load (BIND_NOW)" >&2; exit 1; }
seg=$(readelf -lW "${bin}") || seg=
grep -q GNU_RELRO <<<"${seg}" || { echo "ERROR: ${bin} has no RELRO segment" >&2; exit 1; }
for lib in $(readelf -d "${bin}" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'); do
    found=$(find /runtime -name "${lib}" -print -quit) || found=
    if [[ -z "${found}" ]]; then
        echo "ERROR: ${bin} needs ${lib}, which the runtime image does not ship" >&2
        exit 1
    fi
    echo "${bin} needs ${lib}"
done
EOF

COPY --from=ffprobe --chmod=0755 /bin/ffprobe /out/ffprobe
RUN check-elf /out/ffprobe

# The SBOM of what no scanner sees in the image: ffprobe, which the carrier
# describes in its own records, each component by the identifier the scan
# matches it by. ci's divbast-scan reads it through the label below. The
# components stay as the carrier gave them, with their versions, licences,
# sources, patches and CPEs; this adds only where the binary sits in this
# image, and fails the build if a component names nothing the scan can
# match it by.
FROM dhi.io/node:26.15.1-debian13-dev@sha256:ccd41e196d97e7240b33b7c1cb99ffa239da64172c71170637927d558893725f AS sbom
COPY --from=ffprobe /records/sbom.cdx.json /tmp/sbom/ffprobe.cdx.json
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
RUN install -d /out \
    && node - >/out/sbom.cdx.json <<'EOF'
const fs = require("fs");
const carrier = JSON.parse(fs.readFileSync("/tmp/sbom/ffprobe.cdx.json", "utf8"));
const components = carrier.components;
const names = components.map((c) => c.name).sort().join(",");
if (names !== "dav1d,ffmpeg") {
    console.error(`the carrier's SBOM must hold the components dav1d and ffmpeg, not: ${names}`);
    process.exit(1);
}
for (const c of components) {
    if (!c.cpe && !c.purl) {
        console.error(`the carrier's ${c.name} component has neither a cpe nor a purl, so the scan could not match it`);
        process.exit(1);
    }
    (c.properties ??= []).push({ name: "path", value: "/app/bin/ffprobe" });
}
process.stdout.write(JSON.stringify({ bomFormat: "CycloneDX", specVersion: "1.6", version: 1, components }, null, 2) + "\n");
EOF

# The image's health probe, static and on the standard library alone.
FROM dhi.io/golang:1.27.5-debian13-dev@sha256:96d806c2db501bfef331362e2e63e046978fe86702beae0024cf0b243eb03bbd AS probe
ARG RADARR_VERSION
WORKDIR /src
# go.mod's replace names ./.ci, which the build context leaves out: the
# probe imports nothing from divbast/ci, so Go never looks for it
COPY go.mod ./
COPY cmd/ cmd/
COPY internal/ internal/
RUN CGO_ENABLED=0 GOFLAGS=-mod=readonly GOTOOLCHAIN=local \
    go build -trimpath -ldflags "-s -w -X main.version=${RADARR_VERSION}" \
    -o /out/divbast-radarr ./cmd/divbast-radarr

FROM ${RUNTIME_IMAGE}
ARG RADARR_VERSION

# Root-owned, and never written: Radarr writes to /config and TMPDIR alone
COPY --from=backend /out/bin /app/bin
COPY --from=frontend /src/_output/UI /app/bin/UI
COPY --from=backend /out/package_info /app/package_info
# Radarr's licence, where upstream's release tarball puts it: its packaging
# copies it into the tarball's Radarr/ folder, which is this /app/bin
COPY --from=fetch /src/LICENSE /app/bin/LICENSE
# ffprobe, from the carrier through the stage that checked it, to where
# Radarr looks for it: beside its own binary. Its licences and the patches
# its build applied, which its licence asks to be passed on, and its SBOM,
# which the scan reads, come with it.
COPY --from=ffprobe-check /out/ffprobe /app/bin/ffprobe
COPY --from=ffprobe /doc/ffmpeg /usr/local/share/doc/ffmpeg
COPY --from=ffprobe /doc/dav1d /usr/local/share/doc/dav1d
COPY --from=sbom /out/sbom.cdx.json /usr/local/share/divbast/sbom.cdx.json
COPY --from=probe /out/divbast-radarr /usr/local/bin/divbast-radarr
# The data directory, empty and uid 65532's, and not a VOLUME: a new named
# volume mounted here takes its owner from it, so Radarr can write to it.
# Without a mount, the read-only root refuses every write, and Radarr
# exits at once, naming /config.
COPY --from=backend --chown=65532:65532 /out/config /config
# Radarr takes ASP.NET Core's content root from its working directory, and
# sets none of its own. It loads no appsettings.json and watches no file,
# so / would do as well, but the content root is then a folder Radarr's own
# files are in, never the whole filesystem.
WORKDIR /app/bin

# Any config.xml key can be set as RADARR__<SECTION>__<KEY>. The port is
# 8080, as every divbast image's. The runtime opens no diagnostics socket.
# PGGSSENCMODE stops Npgsql probing for GSS encryption, which matters only
# for PostgreSQL. Analytics and authentication stay as upstream ships them:
# analytics on, and the login chosen at the first-run setup prompt.
ENV RADARR__SERVER__PORT=8080 \
    DOTNET_EnableDiagnostics=0 \
    PGGSSENCMODE=disable \
    TMPDIR=/tmp

LABEL org.opencontainers.image.source="https://github.com/divbast/radarr-oci-image" \
    org.opencontainers.image.url="https://github.com/divbast/radarr-oci-image" \
    org.opencontainers.image.title="Radarr" \
    org.opencontainers.image.version="${RADARR_VERSION}" \
    org.opencontainers.image.licenses="GPL-3.0-only AND GPL-2.0-or-later AND BSD-2-Clause" \
    io.github.divbast.scan.sboms="/usr/local/share/divbast/sbom.cdx.json"

EXPOSE 8080
# Exec form: the shell form would need /bin/sh, which the image lacks.
# --timeout must clear divbast-radarr health's own budget: it allows each
# of its two exchanges 4 s and runs them one after the other, so a listener
# that accepts and never answers costs 8 s. A shorter timeout kills the
# probe mid-flight and records a bare engine timeout instead of the probe's
# own line, which is the only diagnostic there is. Podman reads no
# HEALTHCHECK from an image published as an OCI index: its users pass the
# same array as --health-cmd. Radarr listens only once its database
# migrations finish, and an older Radarr's database meeting this one runs
# every migration since: migrations that outlast the start period and
# three failed checks get the container marked unhealthy, and autoheal or
# a Swarm service would then kill it mid-migration. The first check that
# passes ends the start period, so a long one costs a healthy start
# nothing; it only delays the verdict on a start that never comes up.
# Hence 300 s. The contract suite's Healthcheck says the same, and must.
HEALTHCHECK --interval=30s --timeout=10s --start-period=300s --retries=3 \
    CMD ["/usr/local/bin/divbast-radarr", "health"]
USER 65532:65532
# Radarr itself runs as PID 1, with nothing before it. .NET handles SIGTERM
# there and reaps its child processes, so it needs no init; a restart from
# the UI happens inside the process. The apphost finds the runtime through
# the base's DOTNET_ROOT. -exitimmediately is upstream's own flag, read in
# one place: a startup failure upstream calls non-recoverable, such as a
# PID file it cannot write, then exits at once, where without it Radarr
# would wait an hour for a key that no one can press in a container, and
# the container would sit there looking alive.
ENTRYPOINT ["/app/bin/Radarr", "-nobrowser", "-exitimmediately", "-data=/config"]
