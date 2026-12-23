# MeterBar

This file is the agent entry point.

## Start here

Read [`.agents/memory/MEMORY.md`](.agents/memory/MEMORY.md), then only the topic file for the task.

## Commands

- Tests: `xcodebuild test -project MeterBar.xcodeproj -scheme MeterBar` (requires full Xcode — Command Line Tools lack XCTest). One class: add `-only-testing:MeterBarTests/<Class>`
- App: `xcodebuild -project MeterBar.xcodeproj -scheme MeterBar build`
- CLI: `xcodebuild -project MeterBar.xcodeproj -scheme MeterBarCLI build`

## Sessions

`.agents/sessions/YYYY-MM-DD.md` — local-only, gitignored. This repo is public. Durable decisions go in `.agents/memory/decisions.md`. Delivery state goes on the GitHub issue or PR. Never `git add -f` a session file.
