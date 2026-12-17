#!/bin/sh
# Configure current host with ansible
# Expects as arguments:
# - a GitHub OAUTH_TOKEN to update the PR
# - the COMMIT_SHA
# - a locker for fedcloud secret to obtain the secrets
# - tags for the ansible configuration
# - the SHORT_SHA used for pulling the docker image to use
# - a SLACK_WEBHOOK_URL to report on the status
# - the NSUPDATE host to update the IP of the VM
#
# The result is reported to GitHub as a commit status (context taken from
# the DEPLOY_CONTEXT environment variable) so that the workflow that
# triggered the deployment can wait for it instead of polling for a status
# file in an object store. DEPLOY_RUN_URL, if set, is used as the target
# URL of the status.
set -e

OAUTH_TOKEN="$1"
COMMIT_SHA="$2"
FEDCLOUD_SECRET_LOCKER="$3"
TAGS="$4"
SHORT_SHA="$5"
SLACK_WEBHOOK_URL="$6"
NSUPDATE_HOST="$7"

DEPLOY_CONTEXT="${DEPLOY_CONTEXT:-deploy}"
DEPLOY_RUN_URL="${DEPLOY_RUN_URL:-}"

# Report the deployment status to GitHub as a commit status. The workflow
# that triggered the deployment waits for it to decide whether the
# deployment succeeded.
STATUS_POSTED=0
post_status() {
	# $1: success or failure; $2: short description
	STATUS_BODY="$(jq -n --arg state "$1" \
		--arg context "$DEPLOY_CONTEXT" \
		--arg description "$2" \
		--arg target_url "$DEPLOY_RUN_URL" \
		'{state: $state, context: $context, description: $description}
			+ (if $target_url == "" then {} else {target_url: $target_url} end)')"
	# keep the response body around: GitHub's error messages (e.g. missing
	# token permissions) explain why a status could not be posted
	STATUS_RESPONSE="$(mktemp)"
	HTTP_CODE="$(curl -s -o "$STATUS_RESPONSE" -w '%{http_code}' -X POST \
		-H "Authorization: token $OAUTH_TOKEN" \
		-H "Accept: application/vnd.github.v3+json" \
		"https://api.github.com/repos/EGI-Federation/fedcloud-catchall-operations/statuses/$COMMIT_SHA" \
		-d "$STATUS_BODY" || true)"
	case "$HTTP_CODE" in
	2*)
		STATUS_POSTED=1
		;;
	*)
		echo "WARNING: could not report deployment status to GitHub (HTTP $HTTP_CODE):" >&2
		cat "$STATUS_RESPONSE" >&2
		;;
	esac
	rm -f "$STATUS_RESPONSE"
}

# Make sure GitHub learns about early exits of this script: the workflow
# would otherwise only fail on its timeout.
trap 'if [ "$STATUS_POSTED" -eq 0 ]; then
	post_status failure "deployment script exited unexpectedly"
fi' EXIT

# create a virtual env for fedcloudclient
python3 -m venv "$PWD/.venv"
"$PWD/.venv/bin/python" -m pip install fedcloudclient==1.4.7

OIDC_TOKEN=$("$PWD/.venv/bin/fedcloud" secret get --locker-token "$FEDCLOUD_SECRET_LOCKER" deploy token)

if [ -n "$OIDC_TOKEN" ]; then
	TMP_SECRETS="$(mktemp)"
	"$PWD/.venv/bin/fedcloud" secret get --oidc-access-token "$OIDC_TOKEN" \
		fedcloud-catchall -f YAML >"$TMP_SECRETS" && mv "$TMP_SECRETS" secrets.yaml
fi

if [ ! -f secrets.yaml ]; then
	echo "Can't continue without secrets"
	exit 1
fi

cat >>extra-vars.yaml <<EOF
cloud_info_image: "ghcr.io/egi-federation/fedcloud-catchall:sha-$SHORT_SHA"
image_sync_image: "ghcr.io/egi-federation/fedcloud-catchall:sha-$SHORT_SHA"
accounting_image: "ghcr.io/egi-federation/fedcloud-catchall:sha-$SHORT_SHA"
site_config_dir: "$(readlink -f ../sites)"
EOF

# Update our IP at nsupdate.fedcloud.eu
NET_MAC=$(curl http://169.254.169.254/openstack/latest/network_data.json |
	jq -r '.links[0].ethernet_mac_address')
IP=$(ip -j addr | jq -r '.[]
	| select(.address=="'"$NET_MAC"'")
	| .addr_info[]
	| select(.family=="inet")
	| .local')
NSUPDATE_SECRET=$(yq -r '.nsupdate."'"$NSUPDATE_HOST"'"' <secrets.yaml)
curl "https://$NSUPDATE_HOST:$NSUPDATE_SECRET@nsupdate.fedcloud.eu/nic/update?myip=$IP"

# get access token for motley-cue
CLIENT_ID=$(yq -r '.checkin.client_id' <secrets.yaml)
CLIENT_SECRET=$(yq -r '.checkin.client_secret' <secrets.yaml)
SCOPE="openid%20email%20profile%20voperson_id"
SCOPE="$SCOPE%20eduperson_entitlement:urn:mace:egi.eu:group:cloud.egi.eu:role=vm_operator#aai.egi.eu"
SCOPE="$SCOPE%20eduperson_entitlement:urn:mace:egi.eu:group:cloud.egi.eu:role=member#aai.egi.eu"
SCOPE="$SCOPE%20entitlements:urn:mace:egi.eu:group:cloud.egi.eu:role=vm_operator#aai.egi.eu"
SCOPE="$SCOPE%20entitlements:urn:mace:egi.eu:group:cloud.egi.eu:role=member#aai.egi.eu"
ACCESS_TOKEN=$(curl --request POST "https://aai.egi.eu/auth/realms/egi/protocol/openid-connect/token" \
	--data "grant_type=client_credentials&client_id=$CLIENT_ID&client_secret=$CLIENT_SECRET&scope=$SCOPE" |
	jq -r ".access_token")

# use pip-installed Ansible (apt version is too old)
# in a separate venv and set PATH for it
python3 -m venv "$PWD/.ansible"
"$PWD/.ansible/bin/python" -m pip install ansible
export PATH="$PWD/.ansible/bin:$PATH"

# install Ansible dependencies
ansible-galaxy role install -r galaxy-requirements.yaml

# Configure!
if ansible-playbook -i inventory.yaml \
	--extra-vars @secrets.yaml \
	--extra-vars @extra-vars.yaml \
	--extra-vars ACCESS_TOKEN="$ACCESS_TOKEN" \
	--tags "$TAGS" \
	playbook.yaml >ansible.log 2>&1; then
	status_summary="success"
	color="#6DBF59"
	header="Successful deployment :rocket:"
	post_status success "deployment succeeded"
else
	status_summary="fail"
	color="#EA4F47"
	header="Failed deployment :boom:"
	post_status failure "deployment failed, see PR comment for the log"
fi

# make sure the container user (1999) can access the files
chown -R 1999:1999 /etc/egi/

GITHUB_COMMIT_URL="https://api.github.com/repos/EGI-Federation/fedcloud-catchall-operations/commits/$COMMIT_SHA/pulls"

# Find out PR we need to update
ISSUE_NUMBER=$(curl \
	-H "Accept: application/vnd.github.groot-preview+json" \
	"$GITHUB_COMMIT_URL" | jq .[0].number)

GITHUB_ISSUE_URL="https://api.github.com/repos/EGI-Federation/fedcloud-catchall-operations/issues/$ISSUE_NUMBER/comments"

{
	echo "### Ansible deployment: \`$status_summary\`"
	echo '<details><summary>Deployment log</summary>'
	echo
	echo '```'
	cat ansible.log
	echo '```'
	echo
	echo '</details>'
} >github_body.txt
echo "{}" | jq --arg b "$(cat github_body.txt)" '{body: $b}' >github_body.json

# Let GitHub know
comment_url=$(curl -X POST \
	-H "Authorization: token $OAUTH_TOKEN" \
	-H "Accept: application/vnd.github.v3+json" \
	"$GITHUB_ISSUE_URL" \
	--data @github_body.json |
	jq -r .html_url)

cat >slack_body.json <<EOF
{
  "attachments": [
    {
      "color": "$color",
      "blocks": [
        {
          "type": "header",
          "text": {
            "type": "plain_text",
            "text": "$header",
            "emoji": true
          }
        },
        {
          "type": "section",
          "text": {
            "type": "mrkdwn",
            "text": "fedcloud-catchall deployment was completed for $DEPLOY-CONTEXT <$comment_url| PR \`#$ISSUE_NUMBER\`>"
          }
        }
      ]
    }
  ]
}
EOF

# Let Slack know
curl -X POST -H 'Content-type: application/json' \
	--data @slack_body.json \
	"$SLACK_WEBHOOK_URL"
