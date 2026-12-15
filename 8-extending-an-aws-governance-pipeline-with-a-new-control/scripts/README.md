# Scripts Directory

This directory contains helper scripts used by the lab workflow.

- `run_me.sh` - Deletes `cloud_user`'s old IAM access keys (except the one the current AWS CLI session uses), creates a fresh pair on every run (replacing any existing `access-keys.txt`), parses them, injects them into `infra/template.yml` placeholders, and removes the temporary keys file after updating.
