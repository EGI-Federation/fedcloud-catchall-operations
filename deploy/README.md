# EGI Cloud Catch-all operations deployment

This directory manages the deployment automatically on selected providers of
the infrastructure

## Deployment

Deployment is performed in 2 phases:

1. Terraforming the VM where the cloud-info-provider is run
1. Configuring the VM with Ansible to run the cloud-info-provider

Everything is managed automatically via GitHub Actions, on pull-requests
the terraform plan is updated and when merging, it's applied and
Ansible is run on the resulting infrastructure.

The VMs have no inbound connectivity from GitHub Actions (no SSH access
for the CI), so the deployment works as follows:

1. Terraform creates the VM with a cloud-init user data that runs
   `deploy.sh` on boot (the workflow fills in the placeholders of
   `cloud-init.yaml`).
1. `deploy.sh` fetches the repository at the deployed commit, obtains
   the secrets from the fedcloud secret locker, and runs the Ansible
   playbook locally.
1. The VM reports the outcome as a
   [commit status](https://docs.github.com/en/rest/commits/statuses) on
   the deployed commit, with a per-deployment context
   (`deploy-cloud-info` or `deploy-image-sync`). It also comments on the
   PR with the full Ansible log and notifies Slack.
1. The workflow waits (up to 30 minutes) for that commit status and
   fails if the VM reports a failure or if no status arrives in time.

### Secrets

Secrets are stored in GitHub. These include:

- `ANSIBLE_SECRETS`: `yaml` file with robot account credentials and AMS token
  for pushing messages
- `CLIENT_ID` and `CLIENT_SECRET`: credentials for a Check-in service
  account used to access the providers and the secret locker
- `SLACK_WEBHOOK_URL`: to report on the status of the deployment
- `AWS_ACCESS_KEY` and `AWS_SECRET_KEY`: credentials for the S3 terraform
  state backend
