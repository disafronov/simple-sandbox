#!/usr/bin/env bats
# Test suite for simple-sandbox.
#
# Category 1: pure bash logic that must fail with die() BEFORE `exec bwrap`.
#             These tests do not need a real bubblewrap.
# Category 2: real sandbox integration (requires bubblewrap).
#
# NOTE: scratch directories live under $HOME, NOT under /tmp — the sandbox
# remounts /tmp as tmpfs, which would hide a workdir placed there.

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"

setup() {
    export PATH="$REPO_ROOT:$PATH"
    scratch="$(mktemp -d "$HOME/.simple-sandbox-bats.XXXXXX")"
    # Always pass an explicit config so a real user config is never picked up.
    printf '{"paths": {}}\n' > "$scratch/config.json"
}

teardown() {
    # Multi-process sandboxes deliberately outlive their client invocation, so
    # every supervisor still running for this test must be stopped (SIGTERM)
    # BEFORE the state directory is wiped; otherwise rm -rf orphans live
    # mounts and state files.
    if [[ -n "${XDG_RUNTIME_DIR:-}" && -d "${XDG_RUNTIME_DIR:-}" ]]; then
        local pidf pid deadline
        for pidf in "$XDG_RUNTIME_DIR"/sb/*/pid; do
            [[ -f "$pidf" ]] || continue
            pid="$(cat "$pidf" 2>/dev/null)" || continue
            [[ "$pid" =~ ^[0-9]+$ ]] && kill "$pid" 2>/dev/null
        done
        deadline=$((SECONDS + 10))
        while (( SECONDS < deadline )); do
            local alive=0
            for pidf in "$XDG_RUNTIME_DIR"/sb/*/pid; do
                [[ -f "$pidf" ]] || continue
                pid="$(cat "$pidf" 2>/dev/null)" || continue
                [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null && alive=1
            done
            (( alive == 0 )) && break
            sleep 0.2
        done
    fi
    rm -rf -- "$scratch" "${extra_cleanup[@]}"
}

# die() writes to stderr; bats >= 1.8 keeps stderr separate from $output,
# so match against either stream.
assert_die() {
    local needle="$1"
    if [[ "$output" != *"$needle"* && "$stderr" != *"$needle"* ]]; then
        fail "expected die message containing '$needle'; stdout=[$output] stderr=[$stderr]"
    fi
}

# ---------- Category 1: pre-exec validation (no real bwrap needed) ----------

@test "refuses a tool planted in the working directory" {
    command -v bwrap >/dev/null || skip "bwrap not installed"
    mkdir -p "$scratch/fake-project"
    cp "$(command -v bwrap)" "$scratch/fake-project/bwrap"
    cd "$scratch/fake-project"
    PATH="$PWD:$PATH" run env SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -ne 0 ]
    assert_die "refusing to use bwrap from the working directory"
}

@test "refuses setuid bubblewrap" {
    command -v bwrap >/dev/null || skip "bwrap not installed"
    mkdir -p "$scratch/bin"
    cp "$(command -v bwrap)" "$scratch/bin/bwrap"
    chmod u+s "$scratch/bin/bwrap"
    PATH="$scratch/bin:$PATH" run env SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -ne 0 ]
    assert_die "refusing setuid bubblewrap"
}

@test "refuses unset XDG_RUNTIME_DIR" {
    run env -u XDG_RUNTIME_DIR SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -ne 0 ]
    assert_die "XDG_RUNTIME_DIR is not set"
}

@test "refuses nonexistent XDG_RUNTIME_DIR" {
    run env XDG_RUNTIME_DIR="$scratch/nope" SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -ne 0 ]
    assert_die "does not exist"
}

@test "refuses non-writable XDG_RUNTIME_DIR" {
    mkdir -p "$scratch/ro-runtime"
    chmod 0555 "$scratch/ro-runtime"
    run env XDG_RUNTIME_DIR="$scratch/ro-runtime" SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -ne 0 ]
    assert_die "is not writable"
}

@test "refuses symlinked XDG_RUNTIME_DIR" {
    mkdir -p "$scratch/real-runtime"
    ln -s "$scratch/real-runtime" "$scratch/runtime-link"
    run env XDG_RUNTIME_DIR="$scratch/runtime-link" SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -ne 0 ]
    assert_die "must not be a symlink"
}

@test "refuses XDG_RUNTIME_DIR owned by another user" {
    [[ -O /tmp ]] && skip "/tmp is owned by the current user here"
    run env XDG_RUNTIME_DIR=/tmp SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -ne 0 ]
    assert_die "not owned by the current user"
}

@test "refuses group- or world-writable XDG_RUNTIME_DIR" {
    mkdir -p "$scratch/shared-runtime"
    chmod 770 "$scratch/shared-runtime"
    run env XDG_RUNTIME_DIR="$scratch/shared-runtime" SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -ne 0 ]
    assert_die "must not be group or world writable"
}

@test "refuses XDG_STATE_HOME inside the working directory" {
    run env XDG_STATE_HOME="$PWD/state" SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -ne 0 ]
    assert_die "XDG_STATE_HOME must not be inside the working directory"
}

# ---------- Category 2: real sandbox behavior (requires bwrap) ----------

integration_setup() {
    command -v bwrap >/dev/null || skip "bwrap not installed"
    # Runtime state belongs under /run/user/<uid>, while persistent private
    # homes live in a test-specific XDG_STATE_HOME on disk.
    local rt
    rt="/run/user/$(id -u)"
    [[ -d "$rt" && -O "$rt" ]] || skip "no suitable runtime dir outside \$HOME: $rt"
    # Probe that a private-home bind can actually be mounted here: the whole
    # base suite depends on binding a fresh directory over $HOME, so bail out
    # early if the kernel refuses it.
    local probe_home probe_dest
    probe_home="$(mktemp -d /tmp/ss-probe-home.XXXXXX)"
    probe_dest="$HOME/.ss-probe"
    if ! bwrap --unshare-all --ro-bind / / --proc /proc --dev /dev \
        --bind "$probe_home" "$HOME" \
        sh -c "echo probe > '$probe_dest'" 2>/dev/null \
        || [[ ! -f "$probe_home/.ss-probe" ]]; then
        rm -rf -- "$probe_home"
        skip "private-home bind unavailable in this environment"
    fi
    rm -rf -- "$probe_home"
    export XDG_RUNTIME_DIR="$rt/b$$"
    mkdir -p "$XDG_RUNTIME_DIR"
    chmod 700 "$XDG_RUNTIME_DIR"
    export XDG_STATE_HOME="$scratch/state"
    mkdir -p "$XDG_STATE_HOME"
    chmod 700 "$XDG_STATE_HOME"
    export SIMPLE_SANDBOX_CONFIG="$scratch/config.json"
    extra_cleanup+=("$XDG_RUNTIME_DIR")
}

run_sandbox() {
    run env SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox "$@"
}

# Run with an explicit idle-grace override (fast lifecycle tests).
run_sandbox_idle() {
    local idle="$1"
    shift
    run env SIMPLE_SANDBOX_IDLE_GRACE="$idle" \
        SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox "$@"
}

# Runtime dir of the sandbox keyed by the current PWD (same hashing as the
# wrapper). Keep it SHORT: the supervisor socket must fit in AF_UNIX sun_path.
ss_runtime_dir() {
    local state_id
    state_id="$(printf '%s' "$PWD" | sha256sum | cut -d' ' -f1)"
    printf '%s\n' "$XDG_RUNTIME_DIR/sb/$state_id"
}

# Wait until the supervisor pidfile disappears (sandbox closed).
ss_wait_gone() {
    local rt="$1" limit="$2" deadline=$((SECONDS + $2))
    while [[ -e "$rt/pid" ]] && (( SECONDS < deadline )); do sleep 0.3; done
    [ ! -e "$rt/pid" ]
}

@test "cwd is writable, real home stays hidden" {
    integration_setup
    # A sentinel in the real home must be invisible inside the sandbox.
    echo real-home > "$HOME/.simple-sandbox-bats-sentinel"
    extra_cleanup+=("$HOME/.simple-sandbox-bats-sentinel")
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    run_sandbox bash -c "test ! -e '$HOME/.simple-sandbox-bats-sentinel' && echo inside > '$HOME/.simple-sandbox-bats-marker' && touch ./project-file"
    [ "$status" -eq 0 ]
    # The cwd is a read-write bind of the real project dir by design,
    # even when it lives inside $HOME.
    [ -f "$scratch/project/project-file" ]
    # Writes to $HOME land in the private home, never in the real one.
    [ ! -e "$HOME/.simple-sandbox-bats-marker" ]
}

@test "private home survives later invocations without exposing real-home files" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    echo host-only > "$HOME/.simple-sandbox-bats-host-marker"
    extra_cleanup+=("$HOME/.simple-sandbox-bats-host-marker")

    run_sandbox bash -c 'touch "$HOME/.simple-sandbox-bats-private-marker"'
    [ "$status" -eq 0 ]

    run_sandbox bash -c 'test -e "$HOME/.simple-sandbox-bats-private-marker" && test ! -e "$HOME/.simple-sandbox-bats-host-marker"'
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/.simple-sandbox-bats-private-marker" ]

    local state_id
    state_id="$(printf '%s' "$PWD" | sha256sum | cut -d' ' -f1)"
    [ -e "$XDG_STATE_HOME/simple-sandbox/$state_id/home/.simple-sandbox-bats-private-marker" ]
}

@test "refuses a policy that would expose HOME itself" {
    integration_setup
    printf '{"paths": {"%s": "readonly"}}\n' "$HOME" > "$scratch/config.json"
    run_sandbox true
    [ "$status" -ne 0 ]
    assert_die "refusing to apply a path policy to HOME itself"
}

@test "refuses a policy that overlaps sandbox state" {
    integration_setup
    printf '{"paths": {"%s": "expose"}}\n' "$XDG_STATE_HOME/simple-sandbox" > "$scratch/config.json"
    run_sandbox true
    [ "$status" -ne 0 ]
    assert_die "refusing a path policy that overlaps sandbox state"
}

@test "hide policy blocks read of a path" {
    integration_setup
    mkdir -p "$scratch/secret-dir"
    echo secret > "$scratch/secret-dir/file"
    printf '{"paths": {"%s": "hide"}}\n' "$scratch/secret-dir" > "$scratch/config.json"
    run_sandbox cat "$scratch/secret-dir/file"
    [ "$status" -ne 0 ]
}

@test "hide policy fails closed when its variable is unset" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    printf '{"paths": {"${SS_BATS_UNSET}": "hide"}}\n' > "$scratch/config.json"
    run env -u SS_BATS_UNSET SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
        simple-sandbox true
    [ "$status" -ne 0 ]
    assert_die "SS_BATS_UNSET"
}

@test "hide policy treats an empty variable as unset" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    printf '{"paths": {"${SS_BATS_EMPTY}": "hide"}}\n' > "$scratch/config.json"
    run env SS_BATS_EMPTY= SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
        simple-sandbox true
    [ "$status" -ne 0 ]
    assert_die "SS_BATS_EMPTY"
}

@test "optional hide variables are skipped with one aggregated warning" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    printf '{"paths": {"${SS_BATS_UNSET?}": "hide", "${SS_BATS_UNSET2:-}": "hide"}}\n' \
        > "$scratch/config.json"
    run env -u SS_BATS_UNSET -u SS_BATS_UNSET2 SIMPLE_SANDBOX_IDLE_GRACE=120 \
        SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -eq 0 ]
    [[ "$output$stderr" == *"skipped 2 path policies"* ]]
}

@test "policy warning is not repeated on attach" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    printf '{"paths": {"${SS_BATS_UNSET?}": "hide"}}\n' > "$scratch/config.json"
    run env -u SS_BATS_UNSET SIMPLE_SANDBOX_IDLE_GRACE=120 \
        SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -eq 0 ]
    [[ "$output$stderr" == *"skipped 1 path policy"* ]]
    # Attaching to the existing sandbox must not repeat the creation warning.
    run env -u SS_BATS_UNSET SIMPLE_SANDBOX_IDLE_GRACE=120 \
        SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -eq 0 ]
    [[ "$output$stderr" != *"skipped 1 path policy"* ]]
}

@test "attach does not re-resolve path policies" {
    integration_setup
    mkdir -p "$scratch/project" "$scratch/secret"
    cd "$scratch/project"
    printf '{"paths": {"${SS_BATS_HIDE}": "hide"}}\n' > "$scratch/config.json"
    run env SIMPLE_SANDBOX_IDLE_GRACE=120 SS_BATS_HIDE="$scratch/secret" \
        SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -eq 0 ]
    # The variable is absent in the attaching shell, but the policy was
    # already applied at creation; attach must not parse it and die.
    run env -u SS_BATS_HIDE SIMPLE_SANDBOX_IDLE_GRACE=120 \
        SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -eq 0 ]
}

@test "attach does not require bwrap" {
    integration_setup
    mkdir -p "$scratch/project" "$scratch/empty-path"
    cd "$scratch/project"
    run env SIMPLE_SANDBOX_IDLE_GRACE=120 \
        SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -eq 0 ]
    # The live sandbox is already up; attach must work even when bwrap cannot
    # be resolved from PATH any more.
    run env PATH="$scratch/empty-path" \
        "$REPO_ROOT/simple-sandbox" true
    [ "$status" -eq 0 ]
}

@test "non-hide policy with an unset variable is skipped, not fatal" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    printf '{"paths": {"${SS_BATS_UNSET}": "readonly"}}\n' > "$scratch/config.json"
    run env -u SS_BATS_UNSET SIMPLE_SANDBOX_IDLE_GRACE=120 \
        SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -eq 0 ]
    [[ "$output$stderr" == *"skipped 1 path policy"* ]]
}

@test "readonly policy blocks writes" {
    integration_setup
    mkdir -p "$scratch/ro"
    echo before > "$scratch/ro/file.txt"
    printf '{"paths": {"%s": "readonly"}}\n' "$scratch/ro" > "$scratch/config.json"
    run_sandbox bash -c "echo after >> '$scratch/ro/file.txt'"
    [ "$status" -ne 0 ]
    [ "$(cat "$scratch/ro/file.txt")" = "before" ]
}

@test "readonly policy preserves executable mode" {
    integration_setup
    mkdir -p "$scratch/ro"
    printf '#!/bin/sh\nprintf executable\n' > "$scratch/ro/command"
    chmod 755 "$scratch/ro/command"
    printf '{"paths": {"%s": "readonly"}}\n' "$scratch/ro/command" > "$scratch/config.json"

    run_sandbox "$scratch/ro/command"
    [ "$status" -eq 0 ]
    [ "$output" = "executable" ]
}

@test "expose policy binds the real dir read-write" {
    integration_setup
    mkdir -p "$scratch/expose"
    echo before > "$scratch/expose/file.txt"
    printf '{"paths": {"%s": "expose"}}\n' "$scratch/expose" > "$scratch/config.json"
    run_sandbox bash -c "echo after > '$scratch/expose/file.txt'"
    [ "$status" -eq 0 ]
    [ "$(cat "$scratch/expose/file.txt")" = "after" ]
}

@test "overlay policy gives a writable view without leaking" {
    integration_setup
    # The overlay path policy is the only feature that needs bwrap overlay
    # support; probe it locally and skip just this test when unavailable.
    local probe_base probe_upper probe_work
    probe_base="$(mktemp -d /tmp/ss-overlay-base.XXXXXX)"
    probe_upper="$(mktemp -d /tmp/ss-overlay-upper.XXXXXX)"
    probe_work="$(mktemp -d /tmp/ss-overlay-work.XXXXXX)"
    echo before > "$probe_base/file.txt"
    if ! bwrap --unshare-all --ro-bind / / --proc /proc --dev /dev \
        --overlay-src "$probe_base" --overlay "$probe_upper" "$probe_work" "$probe_base" \
        sh -c "echo after > '$probe_base/file.txt'" 2>/dev/null \
        || [[ "$(cat "$probe_base/file.txt")" != "before" ]]; then
        rm -rf -- "$probe_base" "$probe_upper" "$probe_work"
        skip "overlay not supported by bubblewrap"
    fi
    rm -rf -- "$probe_base" "$probe_upper" "$probe_work"
    mkdir -p "$scratch/overlay"
    echo before > "$scratch/overlay/file.txt"
    printf '{"paths": {"%s": "overlay"}}\n' "$scratch/overlay" > "$scratch/config.json"
    run_sandbox bash -c "echo after > '$scratch/overlay/file.txt'; touch '$scratch/overlay/new.txt'"
    [ "$status" -eq 0 ]
    [ "$(cat "$scratch/overlay/file.txt")" = "before" ]
    [ ! -e "$scratch/overlay/new.txt" ]
}

# ---------- Category 3: multi-process lifecycle (requires bwrap + python3) ----------

@test "wrapper returns after its own command while the sandbox stays alive" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    run_sandbox_idle 120 true
    [ "$status" -eq 0 ]
    rt="$(ss_runtime_dir)"
    [ -f "$rt/pid" ]
    [ -S "$rt/s" ]
}

@test "later invocations attach to the same running sandbox" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    run_sandbox_idle 120 bash -c 'echo attached > "$HOME/.ss-bats-shared"'
    [ "$status" -eq 0 ]
    rt="$(ss_runtime_dir)"
    pid_before="$(cat "$rt/pid")"
    run_sandbox_idle 120 bash -c 'test "$(cat "$HOME/.ss-bats-shared")" = attached'
    [ "$status" -eq 0 ]
    [ "$(cat "$rt/pid")" = "$pid_before" ]
    # The marker lives in the private home, never in the real one.
    [ ! -e "$HOME/.ss-bats-shared" ]
}

@test "sandbox closes after the last job plus the idle grace" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    run_sandbox_idle 5 sleep 1
    [ "$status" -eq 0 ]
    # The supervisor must exist after its creator returned...
    [ -f "$(ss_runtime_dir)/pid" ]
    # ...and close itself within the grace window afterwards.
    ss_wait_gone "$(ss_runtime_dir)" 15
}

@test "normal and signaled exit codes propagate through attach" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    run_sandbox_idle 120 sh -c 'exit 42'
    [ "$status" -eq 42 ]
    run_sandbox_idle 120 bash -c 'kill -TERM $$'
    [ "$status" -eq 143 ]
}

@test "killing a pipe-mode client leaves its job running in the sandbox" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    local state_id marker
    state_id="$(printf '%s' "$PWD" | sha256sum | cut -d' ' -f1)"
    marker="$XDG_STATE_HOME/simple-sandbox/$state_id/home/.ss-bats-late"
    env SIMPLE_SANDBOX_IDLE_GRACE=120 SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
        simple-sandbox bash -c 'sleep 2; echo done > "$HOME/.ss-bats-late"' \
        </dev/null >/dev/null 2>&1 &
    local client=$!
    sleep 1
    kill -9 "$client"
    wait "$client" 2>/dev/null || true
    local deadline=$((SECONDS + 15))
    while [ ! -e "$marker" ] && (( SECONDS < deadline )); do sleep 0.3; done
    [ -e "$marker" ]
    [ -f "$(ss_runtime_dir)/pid" ]
}

@test "concurrent clients share the single sandbox" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    local i pids=()
    for i in 1 2 3; do
        env SIMPLE_SANDBOX_IDLE_GRACE=120 SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
            simple-sandbox sh -c "echo job-$i >> conc.txt" </dev/null >/dev/null 2>&1 &
        pids+=("$!")
    done
    for i in "${pids[@]}"; do wait "$i"; done
    [ "$(sort "$scratch/project/conc.txt" | tr '\n' ' ')" = "job-1 job-2 job-3 " ]
}

@test "jobs see the creator env snapshot; late client env does not leak" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    # The allowlist drops unknown variables, so this test opts SS_BATS_MARK in
    # explicitly instead of relying on the launcher environment leaking.
    printf '{"paths": {}, "keep": ["SS_BATS_MARK"]}\n' > "$scratch/config.json"
    run env SIMPLE_SANDBOX_IDLE_GRACE=120 SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
        SS_BATS_MARK=orig simple-sandbox true
    [ "$status" -eq 0 ]
    run env SIMPLE_SANDBOX_IDLE_GRACE=120 SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
        SS_BATS_MARK=leak simple-sandbox sh -c 'test "${SS_BATS_MARK:-unset}" = orig'
    [ "$status" -eq 0 ]
}

@test "environment is reduced to an allowlist" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    run env SIMPLE_SANDBOX_IDLE_GRACE=120 TERM=xterm LANG=C.UTF-8 LC_TIME=C \
        GH_TOKEN=leak AWS_SECRET_ACCESS_KEY=leak NPM_TOKEN=leak \
        GITLAB_TOKEN=leak SS_BATS_DROP=leak \
        SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
        simple-sandbox sh -c '
            test -n "$PATH" || exit 1
            test -n "$HOME" || exit 2
            test "$TERM" = xterm || exit 3
            test "$LANG" = C.UTF-8 || exit 4
            test "$LC_TIME" = C || exit 5
            test -z "${GH_TOKEN+x}" || exit 6
            test -z "${AWS_SECRET_ACCESS_KEY+x}" || exit 7
            test -z "${NPM_TOKEN+x}" || exit 8
            test -z "${GITLAB_TOKEN+x}" || exit 9
            test -z "${SS_BATS_DROP+x}" || exit 10
        '
    [ "$status" -eq 0 ]
}

@test "keep extends the environment allowlist" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    printf '{"paths": {}, "keep": ["SS_BATS_KEEP"]}\n' > "$scratch/config.json"
    run env SIMPLE_SANDBOX_IDLE_GRACE=120 \
        SS_BATS_KEEP=kept SS_BATS_DROP=leak \
        SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
        simple-sandbox sh -c 'test "$SS_BATS_KEEP" = kept && test -z "${SS_BATS_DROP+x}"'
    [ "$status" -eq 0 ]
}

@test "unset still strips a variable allowed by keep" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    printf '{"paths": {}, "keep": ["SS_BATS_KEEP"], "unset": ["SS_BATS_KEEP"]}\n' \
        > "$scratch/config.json"
    run env SIMPLE_SANDBOX_IDLE_GRACE=120 SS_BATS_KEEP=leak \
        SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
        simple-sandbox sh -c 'test -z "${SS_BATS_KEEP+x}"'
    [ "$status" -eq 0 ]
}

@test "host runtime trees are masked but XDG_RUNTIME_DIR works" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    local host_run_dev
    host_run_dev="$(stat -Lc %d /run)"
    run_sandbox sh -c "
        test \"\$(stat -Lc %d /run)\" != '$host_run_dev' &&
        test \"\$(stat -Lc %d /var/run)\" != '$host_run_dev' &&
        test -d \"\$XDG_RUNTIME_DIR\" &&
        test -w \"\$XDG_RUNTIME_DIR\"
    "
    [ "$status" -eq 0 ]
}

@test "resolver configuration survives the runtime mask" {
    integration_setup
    [[ -s /etc/resolv.conf ]] || skip "host provides no /etc/resolv.conf"
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    run_sandbox sh -c 'test -s /etc/resolv.conf'
    [ "$status" -eq 0 ]
}

@test "host runtime sockets are hidden by default" {
    integration_setup
    local sock found=0
    for sock in /run/dbus/system_bus_socket /run/docker.sock \
        /run/podman/podman.sock; do
        if [[ -e "$sock" ]]; then found=1; fi
    done
    (( found )) || skip "no host runtime sockets to check"
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    for sock in /run/dbus/system_bus_socket /run/docker.sock \
        /run/podman/podman.sock; do
        [[ -e "$sock" ]] || continue
        run_sandbox sh -c "test ! -e '$sock'"
        [ "$status" -eq 0 ]
    done
}

@test "pipe stdin reaches the job" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    local out
    out="$(echo hi | env SIMPLE_SANDBOX_IDLE_GRACE=120 \
        SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox cat)"
    [ "$out" = "hi" ]
}

@test "dead supervisor is detected and the sandbox is recreated" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    run_sandbox_idle 120 true
    [ "$status" -eq 0 ]
    rt="$(ss_runtime_dir)"
    pid1="$(cat "$rt/pid")"
    kill -9 "$pid1" 2>/dev/null || true
    run_sandbox_idle 120 echo recovered
    [ "$status" -eq 0 ]
    [[ "$output" == *recovered* ]]
    pid2="$(cat "$rt/pid")"
    [ "$pid1" != "$pid2" ]
}

@test "attach allocates an in-sandbox pty for full-tty clients" {
    integration_setup
    command -v script >/dev/null || skip "script(1) not available"
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    local out
    out="$(script -qec "env SIMPLE_SANDBOX_IDLE_GRACE=120 SIMPLE_SANDBOX_CONFIG='$scratch/config.json' simple-sandbox sh -c tty" /dev/null 2>/dev/null | tr -d '\r')"
    [[ "$out" =~ /dev/pts/[0-9]+ ]]
}

@test "refuses a malformed idle grace" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    run env SIMPLE_SANDBOX_IDLE_GRACE=abc SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -ne 0 ]
    assert_die "SIMPLE_SANDBOX_IDLE_GRACE"
}

@test "default grace keeps the empty sandbox alive about one minute" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    run env SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox true
    [ "$status" -eq 0 ]
    rt="$(ss_runtime_dir)"
    [ -f "$rt/pid" ]
    sleep 5
    [ -f "$rt/pid" ]
    ss_wait_gone "$rt" 75
}

@test "pty attach pumps client stdin into the job" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    # Drive a full-tty attach through a real pty so the client selects pty
    # mode, then feed stdin: the job (cat) must echo the line back. With a
    # broken data channel the client either dies on a closed fd or the
    # supervisor drops the job as invalid protocol traffic.
    out="$(SIMPLE_SANDBOX_IDLE_GRACE=60 SIMPLE_SANDBOX_CONFIG="$scratch/config.json" python3 - <<'PY'
import os, pty, select, sys, time
env = dict(os.environ)
pid, fd = pty.fork()
if pid == 0:
    os.execvpe("simple-sandbox", ["simple-sandbox", "cat"], env)
deadline = time.time() + 12
buf = b""
time.sleep(0.7)
os.write(fd, b"pty-stdin-marker\n")
while time.time() < deadline:
    r, _w, _x = select.select([fd], [], [], 0.5)
    if not r:
        continue
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    buf += chunk
    if b"pty-stdin-marker" in buf:
        break
sys.stdout.write(buf.decode(errors="replace"))
PY
)"
    [[ "$out" == *pty-stdin-marker* ]]
}

@test "pty client that goes away does not hang the supervisor" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    # A pty job whose client dies mid-run: the supervisor must tear the
    # job's terminal down, reap it, and stay responsive.
    SIMPLE_SANDBOX_IDLE_GRACE=120 SIMPLE_SANDBOX_CONFIG="$scratch/config.json" python3 - <<'PY'
import os, pty, time
env = dict(os.environ)
pid, fd = pty.fork()
if pid == 0:
    os.execvpe("simple-sandbox", ["simple-sandbox", "cat"], env)
os.close(fd)
os.kill(pid, 9)
os.waitpid(pid, 0)
time.sleep(1.5)
PY
    run_sandbox_idle 120 echo supervisor-still-healthy
    [ "$status" -eq 0 ]
    [[ "$output" == *supervisor-still-healthy* ]]
    # the orphaned cat must be gone (terminal loss)
    run_sandbox_idle 120 sh -c '! pgrep -x cat >/dev/null'
    [ "$status" -eq 0 ]
}

@test "SIGINT on a pipe-mode client cancels its job" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    env SIMPLE_SANDBOX_IDLE_GRACE=120 SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
        simple-sandbox sleep 300 </dev/null >/dev/null 2>/dev/null &
    local client rc
    client=$!
    sleep 1
    kill -INT "$client"
    if wait "$client" 2>/dev/null; then rc=0; else rc=$?; fi
    [ "$rc" -eq 130 ]
    # the job itself must be gone from inside the sandbox...
    run_sandbox_idle 120 sh -c '! pgrep -f "^sleep 300$" >/dev/null'
    [ "$status" -eq 0 ]
    # ...while the sandbox survives for the next attach
    run_sandbox_idle 120 echo still-alive
    [[ "$output" == *still-alive* ]]
}

@test "repeated SIGINT never abandons the job and no signal escalates" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    # bash traps INT and ignores it; the child sleep inherits the ignore.
    # Terminal semantics: each ^C is one forwarded SIGINT, the client
    # waits for the job's REAL status, and nothing auto-escalates.
    env SIMPLE_SANDBOX_IDLE_GRACE=120 SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
        simple-sandbox bash -c 'trap "" INT; sleep 300' \
        </dev/null >/dev/null 2>/dev/null &
    local client rc
    client=$!
    sleep 1
    kill -INT "$client"
    sleep 1
    kill -INT "$client"
    sleep 1
    # neither the client nor the job died from ignored INTs
    kill -0 "$client" 2>/dev/null
    run_sandbox_idle 120 sh -c 'pgrep -f "^sleep 300$" >/dev/null'
    [ "$status" -eq 0 ]
    # TERM is not trapped: it goes through, the client reports the status
    kill -TERM "$client"
    if wait "$client" 2>/dev/null; then rc=0; else rc=$?; fi
    [ "$rc" -eq 143 ]
    run_sandbox_idle 120 sh -c '! pgrep -f "^sleep 300$" >/dev/null'
    [ "$status" -eq 0 ]
}

# ---------- Category 4: process accounting and event-loop backpressure ----------

@test "orphaned descendants keep the sandbox alive until they finish" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    # The command daemonizes a child and exits immediately: its exit code is
    # what the client must return, while the sandbox has to survive until the
    # orphan (reparented to the in-namespace reaper) is gone.
    run_sandbox_idle 1 bash -c 'sleep 6 >/dev/null 2>&1 & exit 0'
    [ "$status" -eq 0 ]
    rt="$(ss_runtime_dir)"
    sleep 3
    # Well past the idle grace, the sandbox must still exist for the orphan.
    [ -f "$rt/pid" ]
    run_sandbox_idle 1 echo alive-after-orphan
    [ "$status" -eq 0 ]
    [[ "$output" == *alive-after-orphan* ]]
    # After the orphan finishes, the sandbox closes on its own after grace.
    ss_wait_gone "$rt" 20
}

@test "a client that stops reading pty output cannot stall other clients" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    # Full-tty client whose terminal consumer never reads: the job floods the
    # pty, the supervisor must apply backpressure without blocking its loop.
    SIMPLE_SANDBOX_IDLE_GRACE=120 SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
        python3 - <<'PY' >/dev/null 2>&1 &
import os, pty, time
env = dict(os.environ)
pid, fd = pty.fork()
if pid == 0:
    os.execvpe("simple-sandbox", ["simple-sandbox", "yes"], env)
time.sleep(15)
os.kill(pid, 9)
PY
    local hog=$!
    sleep 2
    rt="$(ss_runtime_dir)"
    local pid_before
    pid_before="$(cat "$rt/pid" 2>/dev/null)"
    [ -n "$pid_before" ]
    sleep 3
    local out rc
    out=$(timeout 10 env SIMPLE_SANDBOX_IDLE_GRACE=120 SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox echo second-client)
    rc=$?
    [ "$rc" -eq 0 ]
    [[ "$out" == *second-client* ]]
    # The same supervisor must have served it: a blocked loop would leave the
    # pings unanswered, the launcher would kill and respawn the sandbox, and
    # the first client's job would be gone.
    [ "$(cat "$rt/pid" 2>/dev/null)" = "$pid_before" ]
    run_sandbox_idle 120 sh -c 'pgrep -x yes >/dev/null'
    [ "$status" -eq 0 ]
    kill "$hog" 2>/dev/null || true
    wait "$hog" 2>/dev/null || true
}

@test "a flooding descendant cannot stall the supervisor after its job exits" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    # The foreground command exits at once, while its child ignores the
    # terminal hangup and keeps flooding the pty it still holds open. Draining
    # that tail must stay bounded: the client has to get the command's own
    # exit status, the supervisor has to keep its pid and answer pings, and a
    # parallel client has to be served normally.
    cat > flooder.py <<'PY'
import os, signal
signal.signal(signal.SIGHUP, signal.SIG_IGN)
signal.signal(signal.SIGPIPE, signal.SIG_IGN)
open("ready", "w").close()
block = b"x" * 65536
while True:
    try:
        os.write(1, block)
    except OSError:
        break
PY
    cat > driver.py <<'PY'
import os, pty, select, sys, time
report = sys.argv[1]
env = dict(os.environ)
pid, fd = pty.fork()
if pid == 0:
    os.execvpe("simple-sandbox",
               ["simple-sandbox", "sh", "-c",
                "python3 flooder.py & while [ ! -e ready ]; do sleep 0.01;"
                " done; sleep 0.2; exit 7"], env)
os.set_blocking(fd, False)
seen = 0
deadline = time.time() + 40
while time.time() < deadline:
    r, _w, _x = select.select([fd], [], [], 0.2)
    if not r:
        continue
    try:
        data = os.read(fd, 65536)
    except BlockingIOError:
        continue
    except OSError:
        break
    if not data:
        break
    seen += len(data)
# Never block here: a client stuck behind a stalled drain must turn into a
# failed assertion, not into a hung test.
code = -1
stop = time.time() + 10
while time.time() < stop:
    done, status = os.waitpid(pid, os.WNOHANG)
    if done:
        code = os.waitstatus_to_exitcode(status)
        break
    time.sleep(0.05)
else:
    os.kill(pid, 9)
    os.waitpid(pid, 0)
with open(report, "w") as fh:
    fh.write("%d %d\n" % (code, seen))
PY
    local report="$scratch/report" driver rt pid_before out rc exit_code bytes
    SIMPLE_SANDBOX_IDLE_GRACE=120 SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
        python3 driver.py "$report" >/dev/null 2>&1 &
    driver=$!
    rt="$(ss_runtime_dir)"
    local deadline=$((SECONDS + 15))
    while [[ ! -s "$rt/pid" ]] && (( SECONDS < deadline )); do sleep 0.1; done
    pid_before="$(cat "$rt/pid" 2>/dev/null)"
    [ -n "$pid_before" ]
    # Let the job exit and the drain run before probing the same supervisor.
    sleep 1
    out=$(timeout 10 env SIMPLE_SANDBOX_IDLE_GRACE=120 \
        SIMPLE_SANDBOX_CONFIG="$scratch/config.json" simple-sandbox echo second-client)
    rc=$?
    [ "$rc" -eq 0 ]
    [[ "$out" == *second-client* ]]
    # A stalled or recreated supervisor would have a different pid here.
    [ "$(cat "$rt/pid" 2>/dev/null)" = "$pid_before" ]
    wait "$driver"
    read -r exit_code bytes < "$report"
    [ "$exit_code" -eq 7 ]
    # The pty tail written before the exit must reach the client.
    [ "$bytes" -gt 0 ]
}

@test "pty input survives the pty buffer: every byte reaches the job" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    # 1 MiB of 'x' through a raw pty into cat: partial writes into the job's
    # pty must be completed, not silently truncated, or the echo comes back
    # short.
    local out
    out=$(SIMPLE_SANDBOX_IDLE_GRACE=120 SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
        python3 - <<'PY'
import os, pty, select, sys, time
env = dict(os.environ)
pid, fd = pty.fork()
if pid == 0:
    os.execvpe("simple-sandbox", ["simple-sandbox", "sh", "-c",
                                  "stty raw; printf READY; exec cat"], env)
# The driver both writes the input and reads the echo: a blocking write can
# deadlock against the very backpressure this test provokes, so the master
# is non-blocking and every op checks it after select.
os.set_blocking(fd, False)
deadline = time.time() + 45
# Wait for the job's raw mode marker: feeding earlier would be echoed by the
# terminal line discipline and inflate the count.
while True:
    r, _w, _x = select.select([fd], [], [], 0.2)
    if r:
        try:
            if b"READY" in os.read(fd, 65536):
                break
        except BlockingIOError:
            pass
        except OSError:
            break
    if time.time() >= deadline:
        break
target = 1000000
sent = 0
seen = 0
chunk = b"x" * 8192
deadline = time.time() + 45
while time.time() < deadline and (sent < target or seen < target):
    r, w, _x = select.select([fd], [fd] if sent < target else [], [], 0.2)
    if w:
        try:
            sent += os.write(fd, chunk[:min(len(chunk), target - sent)])
        except BlockingIOError:
            pass
        except OSError:
            pass
    if r:
        try:
            data = os.read(fd, 65536)
        except BlockingIOError:
            data = b""
        except OSError:
            break
        if not data:
            break
        seen += data.count(b"x")
sys.stdout.write(str(seen))
PY
)
    # Every fed byte must come back; the terminal may echo a few bytes while
    # modes are switching, so the count can exceed the target slightly.
    [ "$out" -ge 1000000 ]
}

@test "a slow terminal does not lose output (partial writes are completed)" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    # The consumer reads in 1 KiB slices: the client's writes to its terminal
    # are partial and must be completed instead of dropping the remainder.
    local out
    out=$(SIMPLE_SANDBOX_IDLE_GRACE=120 SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
        python3 - <<'PY'
import os, pty, select, sys, time
env = dict(os.environ)
pid, fd = pty.fork()
if pid == 0:
    os.execvpe("simple-sandbox", ["simple-sandbox", "sh", "-c",
                                  "yes x | head -c 2000000"], env)
os.set_blocking(fd, False)
seen = 0
deadline = time.time() + 90
while time.time() < deadline:
    r, _w, _x = select.select([fd], [], [], 0.2)
    if not r:
        continue
    try:
        data = os.read(fd, 1024)
    except BlockingIOError:
        continue
    except OSError:
        break
    if not data:
        break
    seen += data.count(b"x")
    time.sleep(0.005)
sys.stdout.write(str(seen))
PY
)
    [ "$out" = "1000000" ]
}

@test "terminal output is not lost when the command finishes" {
    integration_setup
    mkdir -p "$scratch/project"
    cd "$scratch/project"
    # 2,000,000 bytes of "x\n" through a real pty: the client must receive
    # every single x. A supervisor that closes the master before draining the
    # pty buffer drops the tail.
    local out
    out=$(SIMPLE_SANDBOX_IDLE_GRACE=120 SIMPLE_SANDBOX_CONFIG="$scratch/config.json" \
        python3 - <<'PY'
import os, pty, select, sys, time
env = dict(os.environ)
pid, fd = pty.fork()
if pid == 0:
    os.execvpe("simple-sandbox", ["simple-sandbox", "sh", "-c",
                                  "yes x | head -c 2000000"], env)
buf = bytearray()
deadline = time.time() + 60
while time.time() < deadline:
    r, _w, _x = select.select([fd], [], [], 0.5)
    if not r:
        continue
    try:
        chunk = os.read(fd, 65536)
    except OSError:
        break
    if not chunk:
        break
    buf += chunk
sys.stdout.write(str(buf.count(b"x")))
PY
)
    [ "$out" = "1000000" ]
}
