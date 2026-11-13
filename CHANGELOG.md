# Changelog

All notable changes to this project are documented in this file. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## Unreleased

### Added

- `{Cupel, repo: MyApp.Repo}` child spec and `Cupel.Config`, which validates every option at
  start and names the bad one (US-1.1).
- `Cupel.Redactor` behaviour, the `:redactors` option and the built-in redactors
  `Cupel.Redactor.DropKeys`, `Cupel.Redactor.Mask` and `Cupel.Redactor.HashContent`; a
  failing redactor fails the span instead of letting it through unredacted, and an instance
  started with no redactor logs one warning (US-1.4).
