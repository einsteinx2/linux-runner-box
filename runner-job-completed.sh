#!/bin/bash
# runner-job-completed.sh
#
# The job-completed hook (ACTIONS_RUNNER_HOOK_JOB_COMPLETED in each runner's
# .env). It runs as the runner user after each job and writes a marker. If the
# marker is absent when the next job starts, the last job did not end cleanly,
# and the job-started hook does the full ownership fix. It never fails the job.
#
# Installed by setup-runner-linux.sh as /usr/local/bin/github-runner-job-completed.sh.

# RUNNER_TEMP is <runner folder>/_work/_temp.
work=$(dirname "${RUNNER_TEMP:-/nonexistent/x}")
if [ "${work##*/}" = _work ] && [ -d "$work" ]; then
  # The runner starts a hook with bash -e: without || true, a failed touch fails the job.
  touch "$work/.github-runner-job-completed" 2>/dev/null || true
fi
exit 0
