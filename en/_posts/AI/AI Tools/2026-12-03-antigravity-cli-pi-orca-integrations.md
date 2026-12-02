---
title: "Using Google Antigravity CLI from Pi and Orca"
description: "Google clarified when other tools can call Antigravity CLI. See how Pi and Orca use agy, where headless mode fits, and what Section 6 says about suspensions."
date: 2026-12-03 00:00:00 +0900
tags: [ai, ai-agent, tool-calling, dx]
alt_url: /posts/antigravity-cli-pi-orca-integrations/
---

> Google clarified on December 1, 2026 how other tools can call its official Antigravity harness. You can keep working in Pi or an Orca worktree and hand a task to `agy` through a supported interface. [Google Antigravity Additional Terms of Service](https://antigravity.google/terms) · [Announcement timeline](https://github.com/stablyai/orca/issues/53895)

## What other tools can delegate to Antigravity

Section 6 permits using the unmodified Antigravity harness through interfaces Google supports. It names third-party user interfaces over the Agent Client Protocol (ACP), tool or subagent calls from another harness, and headless runs of the CLI. It also permits supported customization through features such as custom agents, skills, and MCP servers. [Section 6](https://antigravity.google/terms)

The CLI introduced its ACP server in version 1.5.0. The December update documents which supported interfaces you can use from outside Antigravity, including an existing ACP client and a headless call from another agent. [Antigravity changelog](https://antigravity.google/docs/changelog)

The FAQ explicitly covers another agent calling `agy -p`. For example, a coding agent can prepare a change plan, then call the official CLI to ask Antigravity to review it once. The calling tool can supply the task and collect the result. Antigravity executes the review through its own harness. Whether a tool can do this depends on the integration it offers, so the first detail to look for is the command it actually starts. [Antigravity FAQ](https://antigravity.google/docs/faq)

## Pick an interface for the work you need

ACP lets a client exchange prompts and progress events with a coding agent. Google's setup starts the official `agy acp` command in the project directory. The process speaks ACP over standard input and output. The client can display tool calls, streamed edits, and requests that wait for a user's approval. This fits an interactive review where you want to see the work unfold and respond to the agent. [ACP connection guide](https://antigravity.google/docs/ide/extensions/acp/)

A script can use headless `agy -p` to run a prompt without opening a terminal UI. That fits a single handoff, such as asking for a review of an implementation plan and collecting the response. You can also start `agy` directly in a terminal and drive the session yourself. [Headless mode guide](https://antigravity.google/docs/cli/headless/)

| What you want to do | Entry point | What comes back |
| --- | --- | --- |
| Talk to Antigravity in an editor or other client | Official `agy acp` | Conversation, tool progress, and edits |
| Delegate a single review from another agent | Official `agy -p` | The result of the delegated task |
| Work directly in a worktree terminal | Official `agy` | Antigravity's interactive terminal session |

On macOS, these commands showed the available interfaces in Antigravity CLI 1.5.21. The ACP help describes a server that uses standard input and output. The top-level help lists `-p` as an alias for `--print`. The check reads the version and help output.

```bash
agy --version
agy acp --help
agy --help
```

## Check which process a Pi extension launches

The community package `pi-antigravity-thin-client` v0.6.0 starts the official executable as a child process and talks to it over ACP. Pi displays the session and forwards prompts. The package documents signing in through the official `agy acp --login` command. The extension's documentation requires Pi 1.6 or newer, Node.js 22.19 or newer, and Antigravity CLI 1.5.10 or newer. Those requirements matter when comparing an extension with the versions already on your machine. [v0.6.0 README](https://github.com/patlux/pi-antigravity-thin-client/blob/v0.6.0/README.md) · [ACP process launcher](https://github.com/patlux/pi-antigravity-thin-client/blob/v0.6.0/src/acp/process-manager.ts#L479-L507)

A menu entry named “Antigravity” can tell you which agent you selected. The extension's docs and source tell you where the sign-in happens and which program gets the prompt. For the path described here, look for the official `agy` executable and its ACP session.

## Check the terminal and Chat paths in Orca

You can open `agy` yourself in an Orca worktree terminal and use Antigravity there. Orca also has a dedicated Antigravity Chat. The launch configuration in Orca v1.4.287 uses the `agy` command with `acp` as its first argument. If you're keeping a feature and a review in separate worktrees, check which directory the agent starts in and which account it uses. Check both when switching between a terminal and Chat. [Orca repository](https://github.com/stablyai/orca) · [v1.4.287 launch configuration](https://github.com/stablyai/orca/blob/v1.4.287/src/main/antigravity/antigravity-acp-launch-spec.ts#L93-L103)

Quota checking has a separate status. Orca v1.4.287 lists usage checking as off by default. Issue #53895 asks for direct confirmation of the support status of both user-initiated refreshes and periodic background polling. [Orca v1.4.287 release notes](https://github.com/stablyai/orca/releases/tag/v1.4.287) · [Orca issue #53895](https://github.com/stablyai/orca/issues/53895)

## Read the suspension language in context

Section 6 prohibits using Antigravity credentials or entitlements directly in third-party software outside the official runtime. It also prohibits modifying or bypassing the runtime, turning the harness into a raw model proxy, and sharing, pooling, or reselling individual entitlements across users. Google describes a possible suspension of Antigravity access under that clause and an appeal process. It says the broader Google account is unaffected by that action. [Google Antigravity Additional Terms of Service](https://antigravity.google/terms)

The practical choice now starts with how you work. Use an ACP client when you want to follow a multi-turn review and handle its approval prompts. Look for headless CLI support when you want to hand off a single check and take its result back into your main task. For either route, the launch command tells you which implementation your tool uses.
