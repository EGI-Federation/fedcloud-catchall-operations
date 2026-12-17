#!/bin/sh

# make sure we stop if there is any failing command
set -e

# We deal with OpenStack, no need to have anything else
CLOUD_INFO_MIDDLEWARE=openstack

# use service account for everyone
ACCESS_TOKEN_FILE="$(mktemp)"
token-generator --config-dir "$EGI_CONFIG_DIR" "$ACCESS_TOKEN_FILE"
OS_ACCESS_TOKEN="$(cat "$ACCESS_TOKEN_FILE")"
export OS_ACCESS_TOKEN

# Default auth
SITE_AUTH_TYPE="v3oidcaccesstoken"
AUTH_TYPE=$(yq -r .auth_type <"$SITE_CONFIG")

# Reconfigure if needed for application credentials
if test "$AUTH_TYPE" != "null"; then
	SITE_AUTH_TYPE="$AUTH_TYPE"
fi

NEW_SITE_CONFIG=$(mktemp)
cloud-info-config --config-dir "$EGI_CONFIG_DIR" "$SITE_CONFIG" >"$NEW_SITE_CONFIG"
SITE_CONFIG="$NEW_SITE_CONFIG"

OS_AUTH_TYPE="$SITE_AUTH_TYPE" cloud-info-provider-service \
	--middleware "$CLOUD_INFO_MIDDLEWARE" \
	--auditor-role-cloud auditor \
	--format glue21json "$SITE_CONFIG" >"$SITE_INFO_FILE"

# Publish to object
if test -s "$SITE_INFO_FILE"; then
	if test "$S3_BUCKET" != ""; then
		# expects some vars to be there already:
		# - RCLONE_S3_PROVIDER=Other
		# - RCLONE_S3_ENDPOINT=<s3 host name>
		# - AWS_ACCESS_KEY and AWS_SECRET_KEY
		export RCLONE_CONFIG_REMOTE_TYPE=s3
		export RCLONE_CONFIG_REMOTE_ENV_AUTH=true
		rclone mkdir "remote:$S3_BUCKET"
		rclone copy "$SITE_INFO_FILE" "remote:$S3_BUCKET"
		echo "Upload completed!"
	fi
fi
