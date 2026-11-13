%{
  configs: [
    %{
      name: "default",
      files: %{
        included: ["lib/", "test/", "config/"],
        excluded: [~r"/_build/", ~r"/deps/"]
      },
      strict: true,
      checks: %{
        extra: [
          {Credo.Check.Readability.Specs, []},
          # A library cannot add keys to the host's Logger config; `cupel:` names the
          # instance on Cupel's two configuration warnings.
          {Credo.Check.Warning.MissedMetadataKeyInLoggerConfig, [metadata_keys: [:cupel]]}
        ]
      }
    }
  ]
}
