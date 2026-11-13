import Config

# Cupel reads no application environment at run time. This file configures only the
# test harness (Cupel.Test.Repo) and dev/test tooling.
if config_env() == :test do
  import_config "test.exs"
end
