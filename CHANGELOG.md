# Changelog

All notable changes to this project are documented in this file. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## Unreleased

### Added

- `{Cupel, repo: MyApp.Repo}` child spec and `Cupel.Config`, which validates every option at
  start and names the bad one (US-1.1).
- `cupel_dashboard "/cupel", resolver: MyApp.CupelResolver` mounts the dashboard in the
  host router; the `Cupel.Resolver` behaviour decides who may view and which scopes they
  see, failing closed (`[:cupel, :resolver, :error]`) when it raises or answers outside its
  contract. Refused viewers get a 403 page. The dashboard ships its own prebuilt CSS and JS,
  and `mix dev` runs a demo host on port 4040 (US-1.10).
