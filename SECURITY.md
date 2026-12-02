# Security

## Report a vulnerability

Use **Report a vulnerability** on the repository's **Security and quality** tab to contact the maintainers privately. If the form is unavailable, ask the maintainers for a private reporting channel. Keep vulnerability details in that private channel. [GitHub's private reporting guide](https://docs.github.com/en/code-security/how-tos/report-and-fix-vulnerabilities/report-privately)

Include the Hats version or commit, the operating system, the harness, what happened, and a minimal reproduction using dummy credentials. Redact tokens, account archives, and identifiable account or deployment information from anything you share.

## Account data

The operating-system user is the trust boundary. Code running under that user can read the account directories, follow shared links, inspect environment variables, and change configuration. Use separate OS users or an equivalent isolation boundary for mutually untrusted workloads.

- Claude Code and Codex use per-account configuration roots. Hats uses file-backed Codex credentials. OpenCode profiles isolate configuration and use the harness's native credential store.
- Microsoft Foundry accounts have their own Azure CLI session cache. Harnesses receive credentials through their supported configuration, environment, or login flows. Provider commands and live checks can contact the provider or an endpoint you configured.
- Shared settings, skills, hooks, and agent instructions can affect multiple accounts. Review them before use. Use `hats <provider> unlink <account> <resource>` when a resource belongs to a single account.
- Hats preserves harness approval controls by default. An explicit approval bypass gives the harness the access described by its own permission mode and your OS user's privileges.

Keep the Hats state root and CLI homes private. Keep archives, credential caches, diagnostic output, and audit logs out of public reports and version control. Prefer encrypted archives for transferring accounts and treat an imported archive as trusted input. If credentials are exposed, revoke or rotate them through the issuing provider and sign in again.

Hats records local operational information and can write an audit log when `HATS_AUDIT=1`. Review logs and `--json` output for account names, local paths, and provider messages before sharing them.
