defmodule Cupel.MCP.Tools.Guide do
  @moduledoc false

  # load_guide (US-1.21 AC-1.21.6): the markdown guides in priv/cupel/guides, on every
  # mount; the sql guide only on a dev mount. The files are read when Cupel compiles
  # (@external_resource), so a request never touches the file system and a missing file
  # fails the build instead of a call. `mix cupel.gen.skill` writes the same text.

  alias Cupel.MCP.Tools

  @dir Path.expand("../../../../priv/cupel/guides", __DIR__)
  @topics ~w(traces evals sql)

  for topic <- @topics do
    @external_resource Path.join(@dir, "#{topic}.md")
  end

  @guides Map.new(@topics, &{&1, File.read!(Path.join(@dir, "#{&1}.md"))})

  @doc "The topics in the order the skill file lists them."
  @spec all_topics() :: [String.t()]
  def all_topics, do: @topics

  @doc "The markdown of guide `topic`, one of all_topics/0."
  @spec text(String.t()) :: String.t()
  def text(topic), do: Map.fetch!(@guides, topic)

  @doc "The topics a mount offers: sql only on a dev mount."
  @spec topics(map()) :: [String.t()]
  def topics(mount) do
    if Tools.dev_mount?(mount), do: @topics, else: @topics -- ["sql"]
  end

  @doc "The load_guide tool of a mount."
  @spec tools(map()) :: [Tools.tool()]
  def tools(mount) do
    [
      %{
        name: "load_guide",
        description:
          "Markdown guide to Cupel: which tool answers which question, what a span " <>
            "holds, and (sql, dev server only) the tables with example queries. Read it " <>
            "before a first question about this app's LLM calls.",
        inputSchema:
          Tools.object(%{"topic" => %{type: "string", enum: topics(mount)}}, ["topic"]),
        handler: {__MODULE__, :load_guide},
        list_key: nil
      }
    ]
  end

  @doc false
  @spec load_guide(map(), Tools.context()) :: {:ok, {:text, String.t()}}
  def load_guide(%{"topic" => topic}, _context), do: {:ok, {:text, text(topic)}}
end
