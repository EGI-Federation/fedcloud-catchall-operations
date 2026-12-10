# 4. Report deployment status via GitHub commit statuses

Date: 2026-11-26

## Status

Accepted

## Context

The deployment VMs are created by Terraform and configured by Ansible run
locally on the VM through cloud-init. GitHub Actions has no inbound access
to the VMs (inbound SSH is not an option), so the workflow cannot run
Ansible itself nor directly observe the result of the deployment.

Previously the VM uploaded a status file (named after the instance ID) to
an OpenStack Swift container once cloud-init finished, and the workflow
polled the container with retries until the file appeared, then grepped it
for the string `error`. This had several drawbacks:

- OpenStack credentials for the backend cloud were needed both on the VM
  (via `clouds.yaml`) and in the workflow to download the file.
- Failure detection was a fragile `grep` over the cloud-init log rather
  than the actual result of the Ansible run.
- The deployment log was only visible after the fact, never in the
  workflow run itself.

## Decision

The VM will report the outcome of the deployment to the GitHub API as a
[commit status](https://docs.github.com/en/rest/commits/statuses) on the
deployed commit, with a per-deployment context (`deploy-cloud-info`,
`deploy-image-sync`), using the token it already has for commenting on PRs.
The deploying workflow waits for that status and fails if the VM reports
failure or if no status arrives within the timeout (30 minutes).

If `deploy.sh` exits before the Ansible run (for example, when fetching the
secrets from the fedcloud locker fails), an `EXIT` trap reports a failure
status so that the workflow fails quickly instead of timing out.

## Consequences

- The Swift container used as a mailbox, the `notify` systemd unit, and the
  OpenStack backend credentials on the VM and in the workflow are gone.
- Deployment failures make the workflow run fail, and the status shows up
  on the commit and in the PR where it can also be required in branch
  protection.
- The VM needs a GitHub token able to create commit statuses; the workflow
  token is reused. The job token is scoped by the `permissions` of the
  called reusable workflow (`deploy.yml`) rather than by the caller
  workflows', so `deploy.yml` itself must also grant `statuses: write` for
  this to work. The token only lives for the duration of the workflow run,
  which matches the 30 minutes the workflow waits for the status.
- If the VM dies before reporting anything, the workflow fails on
  timeout. The full Ansible log remains available in the PR comment and
  the Slack notification.
