#!/bin/sh

set -eu

REPO_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
CLEAN_YML="$REPO_ROOT/.github/workflows/clean.yml"
ENTRYPOINT="$REPO_ROOT/entrypoint.sh"

# Extract the live exclude-tags regex from clean.yml
EXCLUDE_REGEX=$(sed -n "s/^[[:space:]]*exclude-tags:[[:space:]]*'\([^']*\)'.*/\1/p" "$CLEAN_YML")
if [ -z "$EXCLUDE_REGEX" ]; then
	printf 'FAIL: could not extract exclude-tags regex from %s\n' "$CLEAN_YML" >&2
	exit 1
fi

assert_tag_matches() {
	tag="$1"
	if ! printf '%s\n' "$tag" | grep -Eq "$EXCLUDE_REGEX"; then
		printf 'FAIL: expected exclude-tags regex to match tag %s\n' "$tag" >&2
		exit 1
	fi
}

assert_tag_rejected() {
	tag="$1"
	if printf '%s\n' "$tag" | grep -Eq "$EXCLUDE_REGEX"; then
		printf 'FAIL: expected exclude-tags regex to reject tag %s\n' "$tag" >&2
		exit 1
	fi
}

# Positive retention assertions
assert_tag_matches "main"
assert_tag_matches "latest"
assert_tag_matches "main-headless"
assert_tag_matches "main-headless-amd64"
assert_tag_matches "main-headless-arm64"
assert_tag_matches "v1.3.18.6-headless"
assert_tag_matches "v1.3.18.6-headless-amd64"
assert_tag_matches "v1.4.0-headless"

# Negative retention assertions (must not be excluded from pruning)
assert_tag_rejected ""
assert_tag_rejected "pr-69-headless"
assert_tag_rejected "25.10"
assert_tag_rejected "v1.3-headless"
assert_tag_rejected "v1.3.18.6"
assert_tag_rejected "main-foo"
assert_tag_rejected "nightly-main-headless"

# Entrypoint behavior and negative exit-code propagation tests
TMP_BIN=$(mktemp -d)
trap 'rm -rf "$TMP_BIN"' EXIT

cat > "$TMP_BIN/aseprite" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "--version" ]; then
	printf 'Aseprite 1.3.18.6-x64\n'
	exit 0
fi
printf 'aseprite mock: unsupported args: %s\n' "$*" >&2
exit 42
EOF
chmod +x "$TMP_BIN/aseprite"

# Positive: flag-first invocation forwards to aseprite
PATH="$TMP_BIN:$PATH" sh "$ENTRYPOINT" --version > /dev/null

# Positive: non-flag command executes directly without prepending aseprite
PATH="$TMP_BIN:$PATH" sh "$ENTRYPOINT" sh -c 'exit 0'

# Negative: flag-first failure propagates non-zero exit code from aseprite
set +e
PATH="$TMP_BIN:$PATH" sh "$ENTRYPOINT" --invalid-flag 2>/dev/null
rc=$?
set -e
if [ "$rc" -ne 42 ]; then
	printf 'FAIL: expected entrypoint flag failure exit code 42, got %s\n' "$rc" >&2
	exit 1
fi

# Negative: explicit command failure propagates exact non-zero exit code
set +e
PATH="$TMP_BIN:$PATH" sh "$ENTRYPOINT" sh -c 'exit 17'
rc=$?
set -e
if [ "$rc" -ne 17 ]; then
	printf 'FAIL: expected entrypoint command failure exit code 17, got %s\n' "$rc" >&2
	exit 1
fi

# Negative: missing executable fails with non-zero exit code
set +e
PATH="$TMP_BIN:$PATH" sh "$ENTRYPOINT" nonexistent-command-xyz 2>/dev/null
rc=$?
set -e
if [ "$rc" -eq 0 ]; then
	printf 'FAIL: expected non-zero exit code for missing command\n' >&2
	exit 1
fi

# Dockerfile & CI workflow invariant checks (positive, negative, and semantic assertions)
DOCKERFILE="$REPO_ROOT/Dockerfile"
LINT_YML="$REPO_ROOT/.github/workflows/lint.yml"
BASE_YML="$REPO_ROOT/.github/workflows/base.yml"
TASKFILE="$REPO_ROOT/Taskfile.yml"

if ! grep -Eq 'ghcr\.io/jqlang/jq@sha256:[0-9a-f]{64}' "$TASKFILE"; then
	printf 'FAIL: Taskfile.yml must pin ghcr.io/jqlang/jq by immutable @sha256 digest\n' >&2
	exit 1
fi
if grep -Eq 'ghcr\.io/jqlang/jq:[^[:space:]]+' "$TASKFILE"; then
	printf 'FAIL: Taskfile.yml must not use an unpinned ghcr.io/jqlang/jq tag\n' >&2
	exit 1
fi
expected_jq_ver=$(sed -n 's/^[[:space:]]*# Pin ghcr\.io\/jqlang\/jq v\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' "$TASKFILE" | head -n 1)
if [ -z "$expected_jq_ver" ]; then
	printf 'FAIL: Taskfile.yml must document the pinned ghcr.io/jqlang/jq vX.Y.Z version\n' >&2
	exit 1
fi
if [ "${DOCKER_TEST_HARNESS:-0}" = "1" ]; then
	actual_jq_ver=$(jq --version)
	if [ "$actual_jq_ver" != "jq-${expected_jq_ver}" ]; then
		printf 'FAIL: pinned jq digest resolved to %s, expected jq-%s\n' "$actual_jq_ver" "$expected_jq_ver" >&2
		exit 1
	fi
fi

# Semantic test of the live Dockerfile git clone + commit-SHA fallback block
# shellcheck disable=SC2016
CLONE_SNIPPET=$(sed -n '/^RUN if ! git clone/,/^[[:space:]]*fi$/p' "$DOCKERFILE" | sed '1s/^RUN //; s|/opt/aseprite|"$CLONE_TARGET"|g')
if [ -z "$CLONE_SNIPPET" ]; then
	printf 'FAIL: could not extract git clone fallback block from %s\n' "$DOCKERFILE" >&2
	exit 1
fi

GIT_LOG="$TMP_BIN/git.log"
CLONE_TARGET="$TMP_BIN/aseprite-src"
cat > "$TMP_BIN/git" <<'EOF'
#!/bin/sh
set -eu
printf '%s\n' "$*" >> "$GIT_LOG"
case "${1:-}" in
	clone)
		mkdir -p "$CLONE_TARGET"
		if [ "${MOCK_CLONE_FAIL:-0}" = "1" ]; then
			: > "$CLONE_TARGET/partial-clone-marker"
			exit 1
		fi
		mkdir -p "$CLONE_TARGET/.git"
		exit 0
		;;
	init)
		target="${2:?}"
		if [ -e "$target/partial-clone-marker" ]; then
			printf 'FAIL: partial clone directory was not cleaned before git init\n' >&2
			exit 99
		fi
		mkdir -p "$target/.git"
		exit 0
		;;
	-C)
		shift 2
		case "${1:-}" in
			fetch)
				if [ "${MOCK_FETCH_FAIL:-0}" = "1" ]; then
					exit 1
				fi
				exit 0
				;;
			remote|checkout|submodule)
				exit 0
				;;
		esac
		;;
esac
printf 'FAIL: unexpected mock git invocation: %s\n' "$*" >&2
exit 98
EOF
chmod +x "$TMP_BIN/git"

# Case A: branch/tag clone succeeds on primary path with shallow flags and without invoking fallback fetch
: > "$GIT_LOG"
rm -rf "$CLONE_TARGET"
PATH="$TMP_BIN:$PATH" GIT_LOG="$GIT_LOG" CLONE_TARGET="$CLONE_TARGET" aseprite_git_ref="v1.3.18.6" MOCK_CLONE_FAIL=0 sh -ec "$CLONE_SNIPPET"
expected_clone="clone -b v1.3.18.6 --depth 1 --recursive --shallow-submodules https://github.com/aseprite/aseprite.git $CLONE_TARGET"
if ! grep -Fq -- "$expected_clone" "$GIT_LOG"; then
	printf 'FAIL: primary clone missing expected shallow flags: %s\n' "$expected_clone" >&2
	exit 1
fi
if grep -q 'fetch --depth 1 origin' "$GIT_LOG"; then
	printf 'FAIL: tag clone path should not invoke commit-SHA fallback fetch\n' >&2
	exit 1
fi

# Case B: commit-SHA clone fails, partial dir is cleaned, and fallback fetch/checkout/submodule sequence runs
: > "$GIT_LOG"
rm -rf "$CLONE_TARGET"
SHA_REF="0123456789abcdef0123456789abcdef01234567"
PATH="$TMP_BIN:$PATH" GIT_LOG="$GIT_LOG" CLONE_TARGET="$CLONE_TARGET" aseprite_git_ref="$SHA_REF" MOCK_CLONE_FAIL=1 sh -ec "$CLONE_SNIPPET"
for expected_cmd in \
	"init $CLONE_TARGET" \
	"-C $CLONE_TARGET remote add origin https://github.com/aseprite/aseprite.git" \
	"-C $CLONE_TARGET fetch --depth 1 origin $SHA_REF" \
	"-C $CLONE_TARGET checkout FETCH_HEAD" \
	"-C $CLONE_TARGET submodule update --init --recursive --depth 1"; do
	if ! grep -Fq -- "$expected_cmd" "$GIT_LOG"; then
		printf 'FAIL: commit-SHA fallback missing expected step: %s\n' "$expected_cmd" >&2
		exit 1
	fi
done

# Case C: negative - fetch failure in fallback propagates non-zero exit code
: > "$GIT_LOG"
rm -rf "$CLONE_TARGET"
set +e
PATH="$TMP_BIN:$PATH" GIT_LOG="$GIT_LOG" CLONE_TARGET="$CLONE_TARGET" aseprite_git_ref="$SHA_REF" MOCK_CLONE_FAIL=1 MOCK_FETCH_FAIL=1 sh -ec "$CLONE_SNIPPET" 2>/dev/null
rc=$?
set -e
if [ "$rc" -eq 0 ]; then
	printf 'FAIL: expected non-zero exit code when fallback git fetch fails\n' >&2
	exit 1
fi

if ! grep -Fq 'ENV HOME=/tmp' "$DOCKERFILE"; then
	printf 'FAIL: Dockerfile must set ENV HOME=/tmp for non-root --user runs\n' >&2
	exit 1
fi

# shellcheck disable=SC2016
if ! grep -Fq -- '--mount=type=cache,target=/root/.ccache,id=ccache-${TARGETARCH}' "$DOCKERFILE"; then
	printf 'FAIL: Dockerfile must mount per-arch BuildKit ccache\n' >&2
	exit 1
fi

if ! grep -Fq 'CCACHE_DIR=/root/.ccache' "$DOCKERFILE"; then
	printf 'FAIL: Dockerfile must explicitly pin CCACHE_DIR=/root/.ccache\n' >&2
	exit 1
fi

if ! grep -Eq 'CCACHE_MAXSIZE=[0-9]+[GM]' "$DOCKERFILE"; then
	printf 'FAIL: Dockerfile must bound ccache size via CCACHE_MAXSIZE\n' >&2
	exit 1
fi

if ! grep -Fq 'ccache -z' "$DOCKERFILE" || ! grep -Fq 'ccache -s' "$DOCKERFILE"; then
	printf 'FAIL: Dockerfile must reset and report ccache stats to monitor hit rate\n' >&2
	exit 1
fi

# Negative: third-party Trivy, cache, buildkit-cache-dance, and setup-task actions must be SHA-pinned (never mutable @vX tags)
for wf in "$LINT_YML" "$BASE_YML"; do
	if grep -Eq 'uses:[[:space:]]*(aquasecurity/trivy-action|actions/cache(/restore|/save)?|reproducible-containers/buildkit-cache-dance|arduino/setup-task)@v' "$wf"; then
		printf 'FAIL: %s must pin third-party actions to commit SHAs, not mutable tags\n' "$wf" >&2
		exit 1
	fi
done

if ! grep -Eq 'uses:[[:space:]]*aquasecurity/trivy-action@[0-9a-f]{40}' "$LINT_YML"; then
	printf 'FAIL: lint.yml must pin trivy-action to a 40-char commit SHA\n' >&2
	exit 1
fi

if ! grep -Eq 'uses:[[:space:]]*arduino/setup-task@[0-9a-f]{40}' "$LINT_YML"; then
	printf 'FAIL: lint.yml must pin setup-task to a 40-char commit SHA\n' >&2
	exit 1
fi

# shellcheck disable=SC2016
if ! grep -Fq '*.tags=${{ env.IMAGE_REF }}' "$LINT_YML" || ! grep -Fq 'image-ref: ${{ env.IMAGE_REF }}' "$LINT_YML"; then
	printf 'FAIL: lint.yml must align bake *.tags and trivy image-ref via env.IMAGE_REF\n' >&2
	exit 1
fi

if ! grep -Fq 'mirrors = ["mirror.gcr.io"]' "$LINT_YML" || ! grep -Fq 'mirrors = ["mirror.gcr.io"]' "$BASE_YML"; then
	printf 'FAIL: lint.yml and base.yml must configure mirror.gcr.io registry mirror for docker.io\n' >&2
	exit 1
fi

# Cache-budget & ref-hygiene invariants: PR lint.yml must be read-only for ccache & gha buildx cache
if grep -Eq 'uses:[[:space:]]*actions/cache@' "$LINT_YML"; then
	printf 'FAIL: lint.yml must use actions/cache/restore (read-only), not actions/cache save\n' >&2
	exit 1
fi

if ! grep -Eq 'uses:[[:space:]]*actions/cache/restore@[0-9a-f]{40}' "$LINT_YML"; then
	printf 'FAIL: lint.yml must use SHA-pinned actions/cache/restore\n' >&2
	exit 1
fi

if ! grep -Fq 'skip-extraction: true' "$LINT_YML"; then
	printf 'FAIL: lint.yml must set skip-extraction: true on buildkit-cache-dance\n' >&2
	exit 1
fi

if grep -Fq '*.cache-to=' "$LINT_YML"; then
	printf 'FAIL: lint.yml must not write *.cache-to on PR builds (protects 10GB repo cache)\n' >&2
	exit 1
fi

# shellcheck disable=SC2016
if ! grep -Fq '*.cache-from=type=gha,scope=${{ matrix.arch }}' "$LINT_YML"; then
	printf 'FAIL: lint.yml must consume GHA cache-from\n' >&2
	exit 1
fi

# shellcheck disable=SC2016
if grep -Eq '^[[:space:]]*ccache-\$\{\{ matrix\.arch \}\}-[[:space:]]*$' "$LINT_YML" "$BASE_YML"; then
	printf 'FAIL: restore-keys must not fall back to bare ref-agnostic ccache-<arch>-\n' >&2
	exit 1
fi

if ! grep -Fq 'task test:smoke' "$LINT_YML"; then
	printf 'FAIL: lint.yml build-and-test should run task test:smoke (avoiding redundant test:unit)\n' >&2
	exit 1
fi

if [ "$(grep -c 'uses:[[:space:]]*docker/bake-action@' "$BASE_YML")" -ne 1 ]; then
	printf 'FAIL: base.yml must use a single docker/bake-action step to prevent config drift\n' >&2
	exit 1
fi

# shellcheck disable=SC2016
if ! grep -Fq "if: inputs.aseprite-git-ref == 'main' && github.ref == 'refs/heads/main'" "$BASE_YML"; then
	printf 'FAIL: base.yml must gate cache writes strictly to main\n' >&2
	exit 1
fi

if ! grep -Fq "inputs.aseprite-git-ref == 'main' && github.ref == 'refs/heads/main' && format('*.cache-to=type=gha,mode=max,scope={0}', matrix.arch)" "$BASE_YML"; then
	printf 'FAIL: base.yml must configure conditional GHA cache-to export strictly for main builds\n' >&2
	exit 1
fi

# shellcheck disable=SC2016
if ! grep -Fq '/actions/caches/${id}' "$BASE_YML" || ! grep -Fq 'prune-ccache:' "$BASE_YML"; then
	printf 'FAIL: base.yml must prune older nightly ccache entries to protect the 10GB repo cache budget\n' >&2
	exit 1
fi

# Least-privilege permissions scoping: actions: write must not be granted workflow-wide in base.yml or batch.yml
BATCH_YML="$REPO_ROOT/.github/workflows/batch.yml"
for wf in "$BASE_YML" "$BATCH_YML"; do
	top_perms=$(sed -n '/^permissions:/,/^[a-zA-Z]/p' "$wf")
	if printf '%s\n' "$top_perms" | grep -q 'actions: write'; then
		printf 'FAIL: %s must not grant actions: write at workflow top level\n' "$wf" >&2
		exit 1
	fi
done
if ! sed -n '/^  prune-ccache:/,$p' "$BASE_YML" | grep -q 'actions: write'; then
	printf 'FAIL: base.yml must scope actions: write to the prune-ccache job\n' >&2
	exit 1
fi

# Semantic test of the live prune-ccache step in base.yml with mocked gh and real jq
if ! command -v jq >/dev/null 2>&1; then
	printf 'FAIL: real jq binary is required for prune-ccache semantic tests\n' >&2
	exit 1
fi

PRUNE_SNIPPET=$(awk '
	/^  prune-ccache:/ { in_job=1 }
	in_job && /run: \|/ { in_run=1; next }
	in_run {
		if (/^          /) {
			sub(/^          /, "")
			print
		} else if (/^$/) {
			print ""
		} else {
			exit
		}
	}
' "$BASE_YML")
if [ -z "$PRUNE_SNIPPET" ]; then
	printf 'FAIL: could not extract prune-ccache script from %s\n' "$BASE_YML" >&2
	exit 1
fi

GH_LOG="$TMP_BIN/gh.log"
cat > "$TMP_BIN/gh" <<'EOF'
#!/bin/sh
set -eu
printf '%s\n' "$*" >> "$GH_LOG"
if [ "${1:-}" = "api" ] && [ "${2:-}" = "-X" ] && [ "${3:-}" = "DELETE" ]; then
	if [ "${MOCK_GH_DELETE_FAIL:-0}" = "1" ]; then
		exit 1
	fi
	exit 0
fi
if [ "${1:-}" = "api" ] && [ "${2:-}" = "--paginate" ] && [ "${3:-}" = "--slurp" ]; then
	url="${4:-}"
	if [ "${MOCK_GH_LIST_FAIL:-0}" = "1" ]; then
		exit 1
	fi
	case "$url" in
		*"key=ccache-amd64-main-"*)
			printf '[{"actions_caches":[{"id":102,"created_at":"2026-11-16T01:00:00Z"},{"id":103,"created_at":"2026-11-15T01:00:00Z"}]},{"actions_caches":[{"id":101,"created_at":"2026-11-17T01:00:00Z"}]}]\n'
			;;
		*"key=ccache-arm64-main-"*)
			printf '[{"actions_caches":[{"id":201,"created_at":"2026-11-17T01:00:00Z"}]}]\n'
			;;
		*)
			printf '[{"actions_caches":[{"id":302,"key":"buildkit-blob-1-sha256:aaa","last_accessed_at":"2026-11-17T01:00:00Z","size_in_bytes":1000000000},{"id":301,"key":"index-amd64-1-abc#1","last_accessed_at":"2026-11-17T03:00:00Z","size_in_bytes":3000000000},{"id":304,"key":"cache-trivy-2026-11-17","last_accessed_at":"2026-11-10T01:00:00Z","size_in_bytes":5000000000},{"id":306,"key":"index-docs-v1","last_accessed_at":"2026-11-10T01:00:00Z","size_in_bytes":5000000000},{"id":101,"key":"ccache-amd64-main-1","last_accessed_at":"2026-11-10T01:00:00Z","size_in_bytes":2000000000}]},{"actions_caches":[{"id":303,"key":"buildkit-blob-1-sha256:bbb","created_at":"2026-11-17T02:00:00Z","size_in_bytes":2000000000},{"id":307,"key":"index-arm64-1-def#1","last_accessed_at":"2026-11-16T01:00:00Z","size_in_bytes":500000000},{"id":305,"key":"buildkit-blob-1-sha256:ccc","last_accessed_at":"2026-11-16T00:00:00Z","size_in_bytes":100}]}]\n'
			;;
	esac
	exit 0
fi
printf 'FAIL: unexpected mock gh args: %s\n' "$*" >&2
exit 97
EOF
chmod +x "$TMP_BIN/gh"

# Prune Case A (Positive): real jq keeps newest ccache (101, 201), preserves non-BuildKit caches (304, 306),
# keeps BuildKit entries within 5 GiB LRU budget (301, 303), and deletes older ccache (102, 103) and over-budget BuildKit entries (302, 307, 305)
: > "$GH_LOG"
PATH="$TMP_BIN:$PATH" GH_LOG="$GH_LOG" REPO="kidthales/docker-aseprite-headless" bash -c "$PRUNE_SNIPPET"
for expected_del in \
	"api -X DELETE /repos/kidthales/docker-aseprite-headless/actions/caches/102" \
	"api -X DELETE /repos/kidthales/docker-aseprite-headless/actions/caches/103" \
	"api -X DELETE /repos/kidthales/docker-aseprite-headless/actions/caches/302" \
	"api -X DELETE /repos/kidthales/docker-aseprite-headless/actions/caches/307" \
	"api -X DELETE /repos/kidthales/docker-aseprite-headless/actions/caches/305"; do
	if ! grep -Fq -- "$expected_del" "$GH_LOG"; then
		printf 'FAIL: prune-ccache missing expected delete: %s\n' "$expected_del" >&2
		exit 1
	fi
done
for kept_id in 101 201 301 303 304 306; do
	if grep -Fq -- "/actions/caches/${kept_id}" "$GH_LOG"; then
		printf 'FAIL: prune-ccache must not delete newest, in-budget, or non-BuildKit cache id %s\n' "$kept_id" >&2
		exit 1
	fi
done

# Prune Case B (Negative): gh api list failure emits ::warning:: and fails non-zero
: > "$GH_LOG"
set +e
warn_out=$(PATH="$TMP_BIN:$PATH" GH_LOG="$GH_LOG" REPO="kidthales/docker-aseprite-headless" MOCK_GH_LIST_FAIL=1 bash -c "$PRUNE_SNIPPET" 2>&1)
rc=$?
set -e
if [ "$rc" -eq 0 ] || ! printf '%s\n' "$warn_out" | grep -q '::warning::'; then
	printf 'FAIL: prune-ccache must emit ::warning:: and exit non-zero on list failure (rc=%s)\n' "$rc" >&2
	exit 1
fi

# Prune Case C (Negative): jq failure emits ::warning::, continues remaining prune loops, and fails non-zero
TMP_FAIL_JQ_BIN="$TMP_BIN/jq-fail"
mkdir -p "$TMP_FAIL_JQ_BIN"
cat > "$TMP_FAIL_JQ_BIN/jq" <<'EOF'
#!/bin/sh
cat > /dev/null
exit 1
EOF
chmod +x "$TMP_FAIL_JQ_BIN/jq"
: > "$GH_LOG"
set +e
warn_out=$(PATH="$TMP_FAIL_JQ_BIN:$TMP_BIN:$PATH" GH_LOG="$GH_LOG" REPO="kidthales/docker-aseprite-headless" bash -c "$PRUNE_SNIPPET" 2>&1)
rc=$?
set -e
if [ "$rc" -eq 0 ] || ! printf '%s\n' "$warn_out" | grep -q '::warning::Failed to parse'; then
	printf 'FAIL: prune-ccache must emit ::warning:: and exit non-zero when jq fails (rc=%s)\n' "$rc" >&2
	exit 1
fi
if ! grep -Fq 'key=ccache-arm64-main-' "$GH_LOG" || ! grep -Fq 'sort=last_accessed_at' "$GH_LOG"; then
	printf 'FAIL: prune-ccache must continue remaining loops after a jq parse failure\n' >&2
	exit 1
fi

# Prune Case D (Negative): gh api DELETE failure emits ::warning:: and fails non-zero
: > "$GH_LOG"
set +e
warn_out=$(PATH="$TMP_BIN:$PATH" GH_LOG="$GH_LOG" REPO="kidthales/docker-aseprite-headless" MOCK_GH_DELETE_FAIL=1 bash -c "$PRUNE_SNIPPET" 2>&1)
rc=$?
set -e
if [ "$rc" -eq 0 ] || ! printf '%s\n' "$warn_out" | grep -q '::warning::'; then
	printf 'FAIL: prune-ccache must emit ::warning:: and exit non-zero on delete failure (rc=%s)\n' "$rc" >&2
	exit 1
fi

if ! grep -Fq 'reproducible-containers/buildkit-cache-dance@' "$LINT_YML" || ! grep -Fq 'reproducible-containers/buildkit-cache-dance@' "$BASE_YML"; then
	printf 'FAIL: lint.yml and base.yml must persist BuildKit ccache mounts via buildkit-cache-dance\n' >&2
	exit 1
fi

assert_trivy_jobs_have_checkout() {
	wf="$1"
	awk '
		function strip_yaml_scalar(val) {
			sub(/[ \t]+#.*$/, "", val)
			gsub(/^[ \t]+|[ \t]+$/, "", val)
			if ((val ~ /^".*"$/) || (val ~ /^'\''.*'\''$/)) {
				val = substr(val, 2, length(val) - 2)
			}
			return val
		}
		function finish_checkout_step() {
			if (!in_checkout) {
				return
			}
			if (sparse_checkout == ".trivyignore" && sparse_cone_mode != "false") {
				printf "FAIL: %s job \"%s\" actions/checkout at line %d with sparse-checkout: .trivyignore must set sparse-checkout-cone-mode: false (got: \"%s\")\n", FILENAME, job, checkout_line, sparse_cone_mode > "/dev/stderr"
				failed = 1
			}
			in_checkout = 0
			in_with = 0
		}
		function check_job() {
			finish_checkout_step()
			if (job != "" && has_trivyignores) {
				trivy_jobs++
				if (missing_checkout) {
					printf "FAIL: %s job \"%s\" configures trivyignores without a preceding actions/checkout step\n", FILENAME, job > "/dev/stderr"
					failed = 1
				}
			}
		}
		/^[ \t]*#/ || /^[ \t]*$/ { next }
		/^jobs:[ \t]*(#.*)?$/ { in_jobs = 1; next }
		/^[A-Za-z0-9_-]+:/ {
			if (in_jobs) {
				check_job()
				job = ""
				in_jobs = 0
			}
			next
		}
		in_jobs && /^  [A-Za-z0-9_-]+:[ \t]*(#.*)?$/ {
			check_job()
			job = $1
			sub(/:.*/, "", job)
			has_checkout = 0
			has_trivyignores = 0
			missing_checkout = 0
			next
		}
		in_jobs && job != "" {
			if (in_checkout && $0 ~ /^[ \t]*-[ \t]+/) {
				finish_checkout_step()
			}
			if ($0 ~ /^[ \t]*(-[ \t]+)?uses:[ \t]*['\''"]?actions\/checkout@/) {
				has_checkout = 1
				in_checkout = 1
				in_with = 0
				checkout_line = NR
				sparse_checkout = ""
				sparse_cone_mode = ""
				next
			}
			if (in_checkout) {
				if (in_with) {
					match($0, /^[ \t]*/)
					if (RLENGTH > with_indent) {
						if ($0 ~ /^[ \t]*sparse-checkout:[ \t]*/) {
							val = $0
							sub(/^[ \t]*sparse-checkout:[ \t]*/, "", val)
							sparse_checkout = strip_yaml_scalar(val)
						} else if ($0 ~ /^[ \t]*sparse-checkout-cone-mode:[ \t]*/) {
							val = $0
							sub(/^[ \t]*sparse-checkout-cone-mode:[ \t]*/, "", val)
							sparse_cone_mode = tolower(strip_yaml_scalar(val))
						}
						next
					}
					in_with = 0
				}
				if ($0 ~ /^[ \t]*with:[ \t]*(#.*)?$/) {
					match($0, /^[ \t]*/)
					with_indent = RLENGTH
					in_with = 1
					next
				}
			}
			if ($0 ~ /^[ \t]*trivyignores:[ \t]*/) {
				has_trivyignores = 1
				if (!has_checkout) {
					missing_checkout = 1
				}
			}
		}
		END {
			check_job()
			if (!failed && trivy_jobs == 0) {
				printf "FAIL: %s did not match any trivyignores job\n", FILENAME > "/dev/stderr"
				failed = 1
			}
			exit failed
		}
	' "$wf"
}

for wf in "$LINT_YML" "$BASE_YML"; do
	assert_trivy_jobs_have_checkout "$wf"
done

printf '%s\n' \
	'jobs:' \
	'  merge-manifests:' \
	'    steps:' \
	'      - uses: aquasecurity/trivy-action@ed142fd0673e97e23eac54620cfb913e5ce36c25' \
	'        with:' \
	"          trivyignores: '.trivyignore'" > "$TMP_BIN/missing-checkout.yml"
if assert_trivy_jobs_have_checkout "$TMP_BIN/missing-checkout.yml" 2>/dev/null; then
	printf 'FAIL: expected trivyignores guard to fail when actions/checkout is missing\n' >&2
	exit 1
fi

printf '%s\n' \
	'jobs:' \
	'  merge-manifests:' \
	'    steps:' \
	'      - uses: aquasecurity/trivy-action@ed142fd0673e97e23eac54620cfb913e5ce36c25' \
	'        with:' \
	"          trivyignores: '.trivyignore'" \
	'      - uses: actions/checkout@v7' > "$TMP_BIN/late-checkout.yml"
if assert_trivy_jobs_have_checkout "$TMP_BIN/late-checkout.yml" 2>/dev/null; then
	printf 'FAIL: expected trivyignores guard to fail when actions/checkout follows trivyignores\n' >&2
	exit 1
fi

printf '%s\n' \
	'jobs:' \
	'  merge-manifests:' \
	'    steps:' \
	'      - uses: actions/checkout@v7' \
	'        with:' \
	'          sparse-checkout: .trivyignore' \
	'      - uses: aquasecurity/trivy-action@ed142fd0673e97e23eac54620cfb913e5ce36c25' \
	'        with:' \
	"          trivyignores: '.trivyignore'" > "$TMP_BIN/missing-cone-mode.yml"
if assert_trivy_jobs_have_checkout "$TMP_BIN/missing-cone-mode.yml" 2>/dev/null; then
	printf 'FAIL: expected trivyignores guard to fail when sparse-checkout: .trivyignore omits sparse-checkout-cone-mode: false\n' >&2
	exit 1
fi

printf '%s\n' \
	'jobs:' \
	'  merge-manifests:' \
	'    steps:' \
	'      - uses: actions/checkout@v7' \
	'        with:' \
	'          sparse-checkout: .trivyignore' \
	'          sparse-checkout-cone-mode: true' \
	'      - uses: aquasecurity/trivy-action@ed142fd0673e97e23eac54620cfb913e5ce36c25' \
	'        with:' \
	"          trivyignores: '.trivyignore'" > "$TMP_BIN/enabled-cone-mode.yml"
if assert_trivy_jobs_have_checkout "$TMP_BIN/enabled-cone-mode.yml" 2>/dev/null; then
	printf 'FAIL: expected trivyignores guard to fail when sparse-checkout: .trivyignore sets sparse-checkout-cone-mode: true\n' >&2
	exit 1
fi

assert_mirror_and_base_trust_waiver() {
	wf="$1"
	awk '
		function strip_yaml_scalar(val) {
			sub(/[ \t]+#.*$/, "", val)
			gsub(/^[ \t]+|[ \t]+$/, "", val)
			if ((val ~ /^".*"$/) || (val ~ /^'\''.*'\''$/)) {
				val = substr(val, 2, length(val) - 2)
			}
			return val
		}
		function check_inline() {
			if (!has_docker_io || !has_mirror_gcr) {
				printf "FAIL: %s buildkitd-config-inline must configure mirror.gcr.io for docker.io\n", FILENAME > "/dev/stderr"
				failed = 1
			}
		}
		function finish_trivy_step(    valid_ref) {
			if (!in_trivy_step) {
				return
			}
			trivy_steps++
			valid_ref = 0
			if (trivy_image_ref == "${{ env.IMAGE_REF }}" && saw_bake_env_tag && saw_aseprite_env_ref) {
				valid_ref = 1
			} else if (trivy_image_ref ~ /^ghcr\.io\/\$\{\{[ \t]*github\.repository_owner[ \t]*\}\}\/aseprite:/ && saw_bake_ghcr_prefix) {
				valid_ref = 1
			} else if (trivy_image_ref ~ /^aseprite:/) {
				valid_ref = 1
			}
			if (!valid_ref) {
				printf "FAIL: %s trivy-action must scan the built ubuntu:26.04-based aseprite image (got image-ref: \"%s\")\n", FILENAME, trivy_image_ref > "/dev/stderr"
				failed = 1
			}
			if (trivy_exit_code != "1") {
				printf "FAIL: %s trivy-action must enforce exit-code: '\''1'\'' (got: \"%s\")\n", FILENAME, trivy_exit_code > "/dev/stderr"
				failed = 1
			}
			if (valid_ref && trivy_exit_code == "1") {
				valid_trivy_steps++
			}
			in_trivy_step = 0
			in_trivy_with = 0
		}
		{
			if (in_inline) {
				if ($0 ~ /^[ \t]*$/) {
					next
				}
				match($0, /^[ \t]*/)
				if (RLENGTH > inline_indent) {
					if (index($0, "[registry.\"docker.io\"]") > 0) {
						has_docker_io = 1
					}
					if (index($0, "mirrors = [\"mirror.gcr.io\"]") > 0) {
						has_mirror_gcr = 1
					}
					next
				}
				check_inline()
				in_inline = 0
			}
			if (in_trivy_step && ($0 ~ /^[ \t]*-[ \t]+/ || $0 ~ /^  [A-Za-z0-9_-]+:/ || $0 ~ /^[A-Za-z0-9_-]+:/)) {
				finish_trivy_step()
			}
			if (in_trivy_with) {
				if ($0 ~ /^[ \t]*$/ || $0 ~ /^[ \t]*#/) {
					next
				}
				match($0, /^[ \t]*/)
				if (RLENGTH > trivy_with_indent) {
					if ($0 ~ /^[ \t]*image-ref:[ \t]*/) {
						val = $0
						sub(/^[ \t]*image-ref:[ \t]*/, "", val)
						trivy_image_ref = strip_yaml_scalar(val)
					} else if ($0 ~ /^[ \t]*exit-code:[ \t]*/) {
						val = $0
						sub(/^[ \t]*exit-code:[ \t]*/, "", val)
						trivy_exit_code = strip_yaml_scalar(val)
					}
					next
				}
				in_trivy_with = 0
			}
			if ($0 ~ /^[ \t]*#/) {
				comment_buf = comment_buf "\n" $0
				next
			}
			if ($0 ~ /^[ \t]*buildkitd-config-inline:[ \t]*\|?[ \t]*(#.*)?$/) {
				found_inline++
				lc_buf = tolower(comment_buf)
				if (lc_buf !~ /trust[ \t]+(decision|waiver):/ ||
					index(lc_buf, "mirror.gcr.io") == 0 ||
					lc_buf !~ /pull[- ]through/ ||
					index(lc_buf, "docker.io") == 0 ||
					index(lc_buf, "ubuntu:26.04") == 0 ||
					index(lc_buf, "trivy") == 0) {
					printf "FAIL: %s buildkitd-config-inline requires explicit trust waiver comment for mirror.gcr.io pull-through and Trivy-scanned ubuntu:26.04 tag tracking\n", FILENAME > "/dev/stderr"
					failed = 1
				}
				match($0, /^[ \t]*/)
				inline_indent = RLENGTH
				in_inline = 1
				has_docker_io = 0
				has_mirror_gcr = 0
				comment_buf = ""
				next
			}
			comment_buf = ""
			if ($0 ~ /^[ \t]*IMAGE_REF:[ \t]*aseprite:/) {
				saw_aseprite_env_ref = 1
			}
			if ($0 ~ /\*\.tags=\$\{\{[ \t]*env\.IMAGE_REF[ \t]*\}\}/) {
				saw_bake_env_tag = 1
			}
			if ($0 ~ /^[ \t]*IMAGES_PREFIX:[ \t]*ghcr\.io\/\$\{\{[ \t]*github\.repository_owner[ \t]*\}\}\//) {
				saw_bake_ghcr_prefix = 1
			}
			if ($0 ~ /^[ \t]*(-[ \t]+)?uses:[ \t]*['\''"]?docker\/bake-action@/) {
				has_bake = 1
			}
			if ($0 ~ /^[ \t]*(-[ \t]+)?uses:[ \t]*['\''"]?aquasecurity\/trivy-action@/) {
				in_trivy_step = 1
				in_trivy_with = 0
				trivy_image_ref = ""
				trivy_exit_code = ""
				next
			}
			if (in_trivy_step && $0 ~ /^[ \t]*with:[ \t]*(#.*)?$/) {
				match($0, /^[ \t]*/)
				trivy_with_indent = RLENGTH
				in_trivy_with = 1
			}
		}
		END {
			if (in_inline) {
				check_inline()
			}
			finish_trivy_step()
			if (found_inline == 0) {
				printf "FAIL: %s must define buildkitd-config-inline with mirror.gcr.io trust waiver\n", FILENAME > "/dev/stderr"
				failed = 1
			}
			if (!has_bake) {
				printf "FAIL: %s must build the ubuntu:26.04-based image via docker/bake-action\n", FILENAME > "/dev/stderr"
				failed = 1
			}
			if (valid_trivy_steps == 0) {
				printf "FAIL: %s must run aquasecurity/trivy-action against the built aseprite image to satisfy the ubuntu:26.04 trust waiver\n", FILENAME > "/dev/stderr"
				failed = 1
			}
			exit failed
		}
	' "$wf"
}

for wf in "$LINT_YML" "$BASE_YML"; do
	assert_mirror_and_base_trust_waiver "$wf"
done

from_lines=$(grep -E '^FROM[[:space:]]+' "$DOCKERFILE" || true)
if [ -z "$from_lines" ]; then
	printf 'FAIL: no FROM instructions found in %s\n' "$DOCKERFILE" >&2
	exit 1
fi
non_waived_from=$(printf '%s\n' "$from_lines" | grep -Ev '^FROM[[:space:]]+ubuntu:26\.04([[:space:]]+AS[[:space:]]+[A-Za-z0-9_-]+)?$' || true)
if [ -n "$non_waived_from" ]; then
	printf 'FAIL: Dockerfile base images must match the ubuntu:26.04 trust waiver (found: %s)\n' "$non_waived_from" >&2
	exit 1
fi

write_waiver_fixture() {
	out="$1"
	waiver_mode="$2"
	trivy_mode="$3"
	{
		printf '%s\n' \
			'jobs:' \
			'  build:' \
			'    env:' \
			'      IMAGE_REF: aseprite:pr-amd64' \
			'    steps:' \
			'      - uses: docker/setup-buildx-action@v4' \
			'        with:'
		case "$waiver_mode" in
			valid)
				printf '%s\n' \
					'          # Trust decision: mirror.gcr.io is Google pull-through cache for docker.io.' \
					'          # Base images track ubuntu:26.04 by tag and are Trivy-scanned.'
				;;
			incomplete)
				printf '%s\n' \
					'          # Trust decision: mirror.gcr.io is a pull-through cache for docker.io.'
				;;
			reworded)
				printf '%s\n' \
					'          # trust decision: mirror.gcr.io pull through cache for docker.io; ubuntu:26.04 scanned by trivy.'
				;;
			none)
				;;
		esac
		# shellcheck disable=SC2016
		printf '%s\n' \
			'          buildkitd-config-inline: |' \
			'            [registry."docker.io"]' \
			'              mirrors = ["mirror.gcr.io"]' \
			'      - uses: docker/bake-action@v7' \
			'        with:' \
			'          set: |' \
			'            *.tags=${{ env.IMAGE_REF }}'
		case "$trivy_mode" in
			none)
				;;
			no-image-ref)
				printf '%s\n' \
					'      - uses: aquasecurity/trivy-action@ed142fd0673e97e23eac54620cfb913e5ce36c25' \
					'        with:' \
					"          exit-code: '1'"
				;;
			default)
				# shellcheck disable=SC2016
				printf '%s\n' \
					'      - uses: aquasecurity/trivy-action@ed142fd0673e97e23eac54620cfb913e5ce36c25' \
					'        with:' \
					'          image-ref: ${{ env.IMAGE_REF }}' \
					"          exit-code: '1'"
				;;
			*)
				printf '%s\n' \
					'      - uses: aquasecurity/trivy-action@ed142fd0673e97e23eac54620cfb913e5ce36c25' \
					'        with:' \
					"          image-ref: $trivy_mode" \
					"          exit-code: '1'"
				;;
		esac
	} > "$out"
}

write_waiver_fixture "$TMP_BIN/missing-trust-waiver.yml" "none" "default"
if assert_mirror_and_base_trust_waiver "$TMP_BIN/missing-trust-waiver.yml" 2>/dev/null; then
	printf 'FAIL: expected trust waiver guard to fail when waiver comment is missing\n' >&2
	exit 1
fi

write_waiver_fixture "$TMP_BIN/incomplete-trust-waiver.yml" "incomplete" "default"
if assert_mirror_and_base_trust_waiver "$TMP_BIN/incomplete-trust-waiver.yml" 2>/dev/null; then
	printf 'FAIL: expected trust waiver guard to fail when ubuntu:26.04 / Trivy waiver details are missing\n' >&2
	exit 1
fi

write_waiver_fixture "$TMP_BIN/missing-trivy-for-waiver.yml" "valid" "none"
if assert_mirror_and_base_trust_waiver "$TMP_BIN/missing-trivy-for-waiver.yml" 2>/dev/null; then
	printf 'FAIL: expected trust waiver guard to fail when aquasecurity/trivy-action is absent\n' >&2
	exit 1
fi

write_waiver_fixture "$TMP_BIN/unrelated-trivy-image.yml" "valid" "alpine:latest"
if assert_mirror_and_base_trust_waiver "$TMP_BIN/unrelated-trivy-image.yml" 2>/dev/null; then
	printf 'FAIL: expected trust waiver guard to fail when trivy-action scans an unrelated image\n' >&2
	exit 1
fi

write_waiver_fixture "$TMP_BIN/missing-trivy-image-ref.yml" "valid" "no-image-ref"
if assert_mirror_and_base_trust_waiver "$TMP_BIN/missing-trivy-image-ref.yml" 2>/dev/null; then
	printf 'FAIL: expected trust waiver guard to fail when trivy-action omits image-ref\n' >&2
	exit 1
fi

write_waiver_fixture "$TMP_BIN/reworded-trust-waiver.yml" "reworded" "default"
assert_mirror_and_base_trust_waiver "$TMP_BIN/reworded-trust-waiver.yml"

assert_prune_covers_matrix_arches() {
	wf="$1"
	awk '
		/^jobs:[ \t]*(#.*)?$/ { in_jobs = 1; next }
		/^[A-Za-z0-9_-]+:/ {
			if (in_jobs) {
				in_jobs = 0
				job = ""
				in_matrix = 0
			}
			next
		}
		in_jobs && /^  [A-Za-z0-9_-]+:[ \t]*(#.*)?$/ {
			job = $1
			sub(/:.*/, "", job)
			in_matrix = 0
			next
		}
		in_jobs && job == "build-and-push" {
			if ($0 ~ /^[ \t]*matrix:[ \t]*(#.*)?$/) {
				match($0, /^[ \t]*/)
				matrix_indent = RLENGTH
				in_matrix = 1
				next
			}
			if (in_matrix) {
				if ($0 ~ /^[ \t]*$/ || $0 ~ /^[ \t]*#/) {
					next
				}
				match($0, /^[ \t]*/)
				if (RLENGTH <= matrix_indent) {
					in_matrix = 0
				} else if ($0 ~ /^[ \t]*(-[ \t]+)?arch:[ \t]*[A-Za-z0-9_-]+/) {
					val = $0
					sub(/^[ \t]*(-[ \t]+)?arch:[ \t]*/, "", val)
					sub(/[ \t]+#.*$/, "", val)
					gsub(/^[ \t]+|[ \t]+$/, "", val)
					matrix_arches[val] = 1
					matrix_arch_count++
				}
			}
		}
		in_jobs && job == "prune-ccache" {
			if ($0 ~ /^[ \t]*arches="[^"]+"/) {
				val = $0
				sub(/^[ \t]*arches="/, "", val)
				sub(/".*$/, "", val)
				n = split(val, parts, /[ \t]+/)
				for (i = 1; i <= n; i++) {
					if (parts[i] != "") {
						prune_arches[parts[i]] = 1
					}
				}
			}
			if ($0 ~ /--arg arches "\$arches"/) {
				uses_dynamic_jq = 1
			}
		}
		END {
			if (matrix_arch_count == 0) {
				printf "FAIL: %s build-and-push matrix declared no arches\n", FILENAME > "/dev/stderr"
				failed = 1
			}
			if (!uses_dynamic_jq) {
				printf "FAIL: %s prune-ccache must pass --arg arches \"$arches\" dynamically to jq\n", FILENAME > "/dev/stderr"
				failed = 1
			}
			for (a in matrix_arches) {
				if (!(a in prune_arches)) {
					printf "FAIL: %s prune-ccache arches list is missing build-and-push matrix arch \"%s\"\n", FILENAME, a > "/dev/stderr"
					failed = 1
				}
			}
			exit failed
		}
	' "$wf"
}

assert_prune_covers_matrix_arches "$BASE_YML"

# shellcheck disable=SC2016
printf '%s\n' \
	'jobs:' \
	'  build-and-push:' \
	'    strategy:' \
	'      matrix:' \
	'        include:' \
	'          - arch: amd64' \
	'          - arch: arm64' \
	'          - arch: riscv64' \
	'  prune-ccache:' \
	'    steps:' \
	'      - run: |' \
	'          arches="amd64 arm64"' \
	'          jq -r --arg arches "$arches" "."' > "$TMP_BIN/missing-prune-arch.yml"
if assert_prune_covers_matrix_arches "$TMP_BIN/missing-prune-arch.yml" 2>/dev/null; then
	printf 'FAIL: expected prune arch parity check to fail when matrix adds an uncovered arch\n' >&2
	exit 1
fi

assert_checkout_persist_credentials_disabled() {
	wf="$1"
	awk '
		function strip_yaml_scalar(val) {
			sub(/[ \t]+#.*$/, "", val)
			gsub(/^[ \t]+|[ \t]+$/, "", val)
			if ((val ~ /^".*"$/) || (val ~ /^'\''.*'\''$/)) {
				val = substr(val, 2, length(val) - 2)
			}
			return val
		}
		function finish_checkout_step() {
			if (!in_checkout) {
				return
			}
			if (persist_creds != "false") {
				printf "FAIL: %s actions/checkout step at line %d must set persist-credentials: false (got: \"%s\")\n", FILENAME, checkout_line, persist_creds > "/dev/stderr"
				failed = 1
			}
			in_checkout = 0
			in_with = 0
		}
		/^[ \t]*#/ || /^[ \t]*$/ { next }
		{
			if (in_checkout) {
				if ($0 ~ /^[ \t]*-[ \t]+/ || $0 ~ /^  [A-Za-z0-9_-]+:/ || $0 ~ /^[A-Za-z0-9_-]+:/) {
					finish_checkout_step()
				}
			}
			if (in_checkout) {
				if (in_with) {
					match($0, /^[ \t]*/)
					if (RLENGTH > with_indent) {
						if ($0 ~ /^[ \t]*persist-credentials:[ \t]*/) {
							val = $0
							sub(/^[ \t]*persist-credentials:[ \t]*/, "", val)
							persist_creds = tolower(strip_yaml_scalar(val))
						}
						next
					}
					in_with = 0
				}
				if ($0 ~ /^[ \t]*with:[ \t]*(#.*)?$/) {
					match($0, /^[ \t]*/)
					with_indent = RLENGTH
					in_with = 1
					next
				}
				next
			}
			if ($0 ~ /^[ \t]*(-[ \t]+)?uses:[ \t]*['\''"]?actions\/checkout@/) {
				in_checkout = 1
				in_with = 0
				checkout_line = NR
				persist_creds = ""
			}
		}
		END {
			finish_checkout_step()
			exit failed
		}
	' "$wf"
}

for wf in "$REPO_ROOT"/.github/workflows/*.yml; do
	assert_checkout_persist_credentials_disabled "$wf"
done

printf '%s\n' \
	'jobs:' \
	'  build:' \
	'    steps:' \
	'      - uses: actions/checkout@v7' > "$TMP_BIN/checkout-missing-persist-creds.yml"
if assert_checkout_persist_credentials_disabled "$TMP_BIN/checkout-missing-persist-creds.yml" 2>/dev/null; then
	printf 'FAIL: expected checkout guard to fail when persist-credentials is omitted\n' >&2
	exit 1
fi

printf '%s\n' \
	'jobs:' \
	'  build:' \
	'    steps:' \
	'      - uses: actions/checkout@v7' \
	'        with:' \
	'          persist-credentials: true' > "$TMP_BIN/checkout-true-persist-creds.yml"
if assert_checkout_persist_credentials_disabled "$TMP_BIN/checkout-true-persist-creds.yml" 2>/dev/null; then
	printf 'FAIL: expected checkout guard to fail when persist-credentials is true\n' >&2
	exit 1
fi

printf '%s\n' \
	'jobs:' \
	'  first:' \
	'    steps:' \
	'      - uses: actions/checkout@v7' \
	'        with:' \
	'          persist-credentials: false' \
	'  second:' \
	'    steps:' \
	'      - uses: actions/checkout@v7' \
	'        with:' \
	'          sparse-checkout: .trivyignore' > "$TMP_BIN/checkout-second-missing-persist-creds.yml"
if assert_checkout_persist_credentials_disabled "$TMP_BIN/checkout-second-missing-persist-creds.yml" 2>/dev/null; then
	printf 'FAIL: expected checkout guard to fail when a subsequent checkout omits persist-credentials\n' >&2
	exit 1
fi

# Extract and test the live aseprite-git-ref OCI tag regex from base.yml
BASE_TAG_REGEX=$(sed -n 's/^[[:space:]]*if ! \[\[ "[$]ASEPRITE_GIT_REF" =~ \([^ ]*\) \]\]; then.*/\1/p' "$BASE_YML")
if [ -z "$BASE_TAG_REGEX" ]; then
	printf 'FAIL: could not extract aseprite-git-ref regex from %s\n' "$BASE_YML" >&2
	exit 1
fi

assert_base_ref_matches() {
	ref="$1"
	if ! printf '%s\n' "$ref" | grep -Eq "$BASE_TAG_REGEX"; then
		printf 'FAIL: expected base.yml aseprite-git-ref regex to match %s\n' "$ref" >&2
		exit 1
	fi
}

assert_base_ref_rejected() {
	ref="$1"
	if printf '%s\n' "$ref" | grep -Eq "$BASE_TAG_REGEX"; then
		printf 'FAIL: expected base.yml aseprite-git-ref regex to reject %s\n' "$ref" >&2
		exit 1
	fi
}

REF_113=$(awk 'BEGIN { for (i = 0; i < 113; i++) printf "a" }')
REF_114=$(awk 'BEGIN { for (i = 0; i < 114; i++) printf "a" }')

assert_base_ref_matches "main"
assert_base_ref_matches "v1.3.18.6"
assert_base_ref_matches "$SHA_REF"
assert_base_ref_matches "$REF_113"

assert_base_ref_rejected "-bad"
assert_base_ref_rejected ".bad"
assert_base_ref_rejected "_bad"
assert_base_ref_rejected "release/1.3"
assert_base_ref_rejected "$REF_114"
assert_base_ref_rejected ""

printf 'PASS: workflow retention regex, entrypoint, Dockerfile, and CI invariant tests passed\n'
