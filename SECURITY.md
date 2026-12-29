# Reporting a security or privacy issue

Do **not** put sensitive details in a public issue, pull request, screenshot or discussion.

On GitHub, open the repository's security section and choose **Report a vulnerability** if private reporting is available. If it is not available, open a public issue asking only for a private reporting channel. Do not post the issue details until a private channel has been established. [GitHub's private-reporting guide](https://docs.github.com/en/code-security/how-tos/report-and-fix-vulnerabilities/report-privately).

Include the Donet version/build, macOS version, which mode was selected, the expected privacy or permission boundary, and what you observed using **synthetic data**. Never send a real API key, credentials file, private conversation, full home path or unredacted system log. If a credential has already been exposed, revoke it with its issuing provider; removing the saved copy from Donet alone does not revoke it.

Donet 0.2.0 build 9 is a preview. The preview DMG is ad-hoc signed, not notarized by Apple. Checksums detect a mismatch with a known artifact but do not establish the publisher's identity. Do not turn off Gatekeeper to test a downloaded build. See [privacy boundaries](Docs/Privacy.md) and [distribution checks](Docs/Distribution.md).
