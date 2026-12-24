setup() {
  cd "$BATS_TEST_DIRNAME/.."
  source src/cmd_docker_runtime.sh
  source src/cmd_docker.sh
  _warn() { :; }
  _info() { :; }
  _err() { :; }
}

@test "timeouts use decimal and fall back for invalid input" {
  [ "$(_dk_timeout_seconds 08 90)" = 8 ]
  [ "$(_dk_timeout_seconds 010 60)" = 10 ]
  [ "$(_dk_timeout_seconds 0 60)" = 60 ]
  [ "$(_dk_timeout_seconds nope 90)" = 90 ]
}

@test "both exit probes reject malformed IPv4" {
  eval "$(sed -n '/^_valid_exit_ipv4() {/,/^}/p' docker/cac-check)"
  for probe in _valid_exit_ipv4 _dk_valid_exit_ipv4; do
    "$probe" 192.0.2.1
    for value in dead 10.00.0.1 256.0.0.1 1.2.3 1.2.3.4.5; do
      run "$probe" "$value"
      [ "$status" -ne 0 ]
    done
  done
}

@test "recovery only uses healthy image IDs and preserves spaces in workspace" {
  _dk_service=cac _dk_net_service=net
  mkdir "$BATS_TEST_TMPDIR/my work"
  _dk_workspace_host_mounted() { echo "$BATS_TEST_TMPDIR/my work"; }
  _dk_dind_enabled() { return 1; }
  _dk_compose() { echo abcdef123456; }
  _dk_host_docker() { printf 'cac sha256:%064d %s false\nnet sha256:%064d healthy false\n' 1 "$health_test" 2; }
  health_test=unhealthy
  run _dk_recovery_snapshot
  [ "$status" -ne 0 ]
  health_test=healthy
  snapshot=$(_dk_recovery_snapshot)
  _dk_compose() {
    [[ "$*" == "up -d --no-build --pull never --force-recreate" &&
       "$_dk_restore_main" == "$(printf 'sha256:%064d' 1)" &&
       "$_dk_restore_net" == "$(printf 'sha256:%064d' 2)" &&
       "$CAC_WORKSPACE_HOST" == "$BATS_TEST_TMPDIR/my work" ]]
  }
  _dk_wait_runtime_ready() { return 0; }
  _dk_clip_autostart_if_supported() { :; }
  _dk_recover_stack "$snapshot"
}

@test "startup detects three new restarts, ignoring historical count" {
  _dk_service=cac _dk_net_service=net CAC_RUNTIME_READY_TIMEOUT=10 CAC_FAKE_HOME=/tmp
  _dk_runtime_user_name() { echo user; }
  _dk_compose_prepare_context() { :; }
  _dk_compose() {
    if [ "$2" = -aq ]; then echo abcdef123456
    else printf 'net running\ncac restarting\n'; fi
  }
  echo 40 > "$BATS_TEST_TMPDIR/count"
  _dk_host_docker() {
    n=$(cat "$BATS_TEST_TMPDIR/count")
    echo "id $n"
    echo "$((n+1))" > "$BATS_TEST_TMPDIR/count"
  }
  sleep() { :; }
  run _dk_wait_runtime_ready
  [ "$status" -ne 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/count")" = 44 ]
}

@test "failed migration verification blocks explicit cleanup" {
  source src/cmd_docker_migrate.sh
  _dk_cleanup_project_images_now() { echo removed; }
  run _dk_migrate_cleanup_after_check 1 1 0 1 1
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run _dk_migrate_cleanup_after_check 0 1 0 1 1
  [ "$output" = removed ]
}

@test "existing unhealthy services cannot pass runtime readiness" {
  _dk_service=cac _dk_net_service=net CAC_FAKE_HOME=/tmp
  _dk_runtime_user_name() { echo user; }
  _dk_compose_prepare_context() { :; }
  _dk_dind_enabled() { return 0; }
  _dk_compose() {
    if [ "$1" = exec ]; then echo 0; return; fi
    for svc in net cac dind; do
      if [ "$svc" = "$bad" ]; then echo "$svc running unhealthy"
      else echo "$svc running healthy"; fi
    done
  }
  for bad in net cac dind; do
    run _dk_wait_runtime_ready
    [ "$status" -eq 1 ]
  done
  bad=none
  run _dk_wait_runtime_ready
  [ "$status" -eq 0 ]
}

@test "release resume fills a missing mirror even with the primary tag present" {
  eval "$(sed -n '/^sync_release_refs() {/,/^}/p' scripts/release.sh)"
  cd "$BATS_TEST_TMPDIR"
  git init -q --bare primary
  git init -q --bare mirror
  git init -q work
  cd work
  git -c user.name=test -c user.email=test@example.org commit -qm initial --allow-empty
  head=$(git rev-parse HEAD)
  tag=v1.2.3
  git tag "$tag"
  git remote add origin ../primary
  git push -q origin HEAD:main "$tag"
  git remote set-url --add --push origin ../primary
  git remote set-url --add --push origin ../mirror
  sync_release_refs
  [ "$(git --git-dir=../mirror rev-parse refs/heads/main)" = "$head" ]
  [ "$(git --git-dir=../mirror rev-parse refs/tags/$tag)" = "$head" ]
}
