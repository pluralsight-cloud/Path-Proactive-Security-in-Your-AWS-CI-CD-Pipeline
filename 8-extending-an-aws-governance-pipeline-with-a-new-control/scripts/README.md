# Scripts Directory

This directory contains helper scripts used by the lab workflow.

- `run_me.sh` - Creates fresh IAM access keys on every run (replacing any existing `access-keys.txt`), parses them, injects them into `infra/template.yml` placeholders, and removes the temporary keys file after updating.
