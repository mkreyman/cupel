# Security policy

## Supported versions

| version | supported |
|---|---|
| 0.1.x | yes |

Security fixes go into the newest 0.1.x release.

## Reporting a vulnerability

Report a vulnerability privately through GitHub's private vulnerability reporting: open the
repository's **Security** tab and choose **Report a vulnerability**. Do not open a public
issue, pull request or discussion for it.

Please include what an attacker can do, the Cupel version, and the steps or code that show
it. Cupel stores LLM prompts and completions, which can hold personal or health data, so a
report that redaction can be bypassed, that one viewer can read another scope's traces, or
that the MCP endpoint answers a caller the host's resolver refused is in scope.

Once a fix is released, the advisory is published on the repository with credit to the
reporter, unless you ask to stay anonymous.
