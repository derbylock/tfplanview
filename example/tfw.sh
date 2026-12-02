#!/usr/bin/env bash
# Fake wrapper script that lets you demo tfplanview without a real terraform
# setup (use it with --tf ./tfw.sh):
#   tfw.sh plan -out=FILE     copies the bundled sample plan into FILE
#   tfw.sh show -json FILE    prints FILE back
#   tfw.sh apply ... FILE     simulates applying the saved plan
#
# Put tfplanview and this script in a folder (or run from it) and start:
#   tfplanview --tf ./tfw.sh            # or add --apply
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
cmd="${1:-}"; shift || true

case "$cmd" in
  plan)
    out=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -out=*) out="${1#-out=}" ;;
      esac
      shift
    done
    [ -n "$out" ] && cp "$HERE/sample-plan.json" "$out"
    ;;
  show)
    file=""
    for a in "$@"; do [ "$a" != "-json" ] && file="$a"; done
    [ -n "$file" ] && cat "$file"
    ;;
  apply)
    file=""
    for a in "$@"; do case "$a" in -*) ;; *) file="$a" ;; esac; done
    echo "Applying the saved plan ($file)..."
    echo "aws_instance.app: Modifying ... instance_type: \"t3.small\" => \"t3.medium\""
    sleep 1
    echo "aws_instance.app: Modifications complete after 1s [id=i-00000000000000001]"
    echo "aws_security_group.web: Creating..."
    sleep 1
    echo "aws_security_group.web: Creation complete after 1s [id=sg-00000000000000001]"
    echo "Apply complete! Resources: 1 added, 1 changed, 0 destroyed."
    ;;
  *)
    echo "fake wrapper: unsupported command: $cmd" >&2
    exit 1
    ;;
esac
