#!/bin/bash
# Installer ownership hardening: every installer shell suite must be run, and ShellChecked, by the move-aside workflow,
# on push and pull_request. Parses the workflow YAML (system Ruby) instead of grepping the text.
#
#   scripts/test-ci-wiring.sh     exit 0 = pass, 1 = fail
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
WF="$HERE/../.github/workflows/move-aside.yml"
# System Ruby ships with macOS and the GitHub macOS runners, and parses YAML with no extra install.
/usr/bin/ruby -ryaml - "$WF" <<'RB'
wf = YAML.safe_load(File.read(ARGV[0]))
$fail = 0
def ok(m)
  puts "ok: #{m}"
end
def bad(m)
  $fail = 1
  warn "FAIL: #{m}"
end
on = wf.key?("on") ? wf["on"] : wf[true] # Psych reads the bare key `on` as boolean true
%w[push pull_request].each { |t| on.is_a?(Hash) && on.key?(t) ? ok("trigger #{t}") : bad("missing trigger #{t}") }
lines = wf["jobs"].values.flat_map { |j| j["steps"].map { |s| s["run"].to_s } }.join("\n").lines.map(&:split)
tests = %w[test-move-aside.sh test-postinstall.sh test-rollback.sh test-config-aside-warning.sh]
tests.each { |t| lines.any? { |l| l.first(2) == ["bash", "scripts/#{t}"] } ? ok("runs #{t}") : bad("does not run #{t}") }
sc = lines.select { |l| l.first == "shellcheck" }
bad("no shellcheck step") if sc.empty?
(%w[install-prebuilt.sh pkg/postinstall] + tests).each do |f|
  sc.any? { |l| l.include?("scripts/#{f}") } ? ok("shellcheck covers #{f}") : bad("shellcheck does not cover #{f}")
end
exit $fail
RB
