locals_without_parens = [cupel_dashboard: 1, cupel_dashboard: 2, cupel_mcp: 1, cupel_mcp: 2]

[
  import_deps: [:ecto, :ecto_sql, :phoenix],
  inputs: ["{mix,.formatter,dev}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  locals_without_parens: locals_without_parens,
  export: [locals_without_parens: locals_without_parens]
]
