# Claude Code Plugins

Plugins are managed via `.claude/settings.json` under `enabledPlugins`.

## context7 - Documentation Retrieval

Provides up-to-date, version-specific library documentation. Activates automatically when working with libraries/frameworks.

- **Plugin**: `context7@claude-plugins-official`
- **Docs**: [context7.io](https://context7.io/docs)
- **Usage**: Activates automatically. Can also prompt: "use context7 to look up Django QuerySet API"

## linear - Issue Tracking

Linear integration for reading and managing issues, projects, and cycles.

- **MCP Server**: `linear-server` (configured in `.mcp.json`)
- **Docs**: [linear.app](https://linear.app/docs)
- **Usage**: *look up `TaskID`* or *list open issues in `Project Name`*

## coderabbit - AI Code Review

Automated code review with security analysis, style checks, and fix suggestions.

- **Plugin**: `coderabbit@claude-plugins-official`
- **Docs**: [coderabbit.ai](https://docs.coderabbit.ai/)
- **Key Commands**

  ```
  /coderabbit:review                    # Review all changes
  /coderabbit:review committed          # Only committed changes
  /coderabbit:review uncommitted        # Only uncommitted changes
  /coderabbit:review --base main        # Compare against main branch
  ```

## slack - Team Communication

Read channels, search messages, and send messages in Slack.

- **Plugin**: `slack@claude-plugins-official`
- **Docs**: [claude.com/plugins/slack](https://claude.com/plugins/slack)
- **Requires**: Claude installed in the Slack workspace
- **Usage**: "search Slack for deployment issues" or "send a message to #engineering"

## codex - Delegate to OpenAI Codex

Delegate tasks, code reviews, and bug investigations to Codex from within Claude Code.

- **Plugin**: `codex@openai-codex`
- **Marketplace**: `openai/codex-plugin-cc` (GitHub)
- **Requires**: Codex CLI (`npm i -g @openai/codex` or `brew install codex`)
- **Key Commands**

  ```
  /codex:review                         # Code review via Codex
  /codex:adversarial-review             # Challenge-focused review
  /codex:rescue                         # Hand off task to Codex
  /codex:status                         # Check background job status
  /codex:setup                          # Verify Codex readiness
  ```

## astral - Ruff & UV Tools

Ruff and UV integration for linting, formatting, and package management.

- **Plugin**: `astral@astral-sh`
- **Marketplace**: `astral-sh/claude-code-plugins` (GitHub)
- **Key Commands**

  ```
  /astral:ruff                          # Linting and formatting guidance
  /astral:uv                            # Package management guidance
  ```

## pyright-lsp - Python Language Server

Real-time type error detection via pyright's language server. Note: this uses standard `pyright-langserver`, not the `basedpyright` used for CI/pre-commit.

- **Plugin**: `pyright-lsp@claude-plugins-official`
- **Requires**: `pyright-langserver` on `$PATH` (e.g. `brew install pyright`)
- **Usage**: Runs automatically in the background. Type errors surface in Claude's context as it edits.
