defmodule Cupel.Web.AddToDataset do
  @moduledoc false

  # "Add to dataset" in the trace detail screen's span panel (US-1.16): a button that
  # toggles a server-rendered form (no modal JS), the form, and the link to the dataset the
  # span was last added to. Cupel.Web.TraceDetailLive owns the state and the events
  # "add-to-dataset", "add-to-dataset-change" and "add-to-dataset-submit".

  use Phoenix.Component

  alias Cupel.Web.Format

  @doc "The value of the select's \"New dataset\" option."
  @spec new_choice() :: String.t()
  def new_choice, do: "new"

  attr :form, :map,
    default: nil,
    doc: "nil when closed, else %{datasets: [%{id, name}], choice: String.t(), name, error}"

  attr :added, :map, default: nil, doc: "%{id, name} of the dataset the span went into"
  attr :cupel_path, :string, required: true

  @doc "The control, rendered inside `#cupel-span-panel` for the span the panel shows."
  @spec add_to_dataset(map()) :: Phoenix.LiveView.Rendered.t()
  def add_to_dataset(assigns) do
    assigns = assign(assigns, new: new_choice())

    ~H"""
    <div class="cupel-add-to-dataset">
      <div class="cupel-add-to-dataset-actions">
        <button
          id="add-to-dataset"
          type="button"
          class="cupel-button"
          phx-click="add-to-dataset"
          aria-expanded={to_string(@form != nil)}
          aria-controls="add-to-dataset-form"
        >
          Add to dataset
        </button>
        <.link
          :if={@added}
          id="added-to-dataset-link"
          navigate={Format.dataset_path(@cupel_path, @added.id)}
          class="cupel-added-link"
        >
          Open {@added.name}
        </.link>
      </div>

      <form
        :if={@form}
        id="add-to-dataset-form"
        class="cupel-add-form"
        phx-change="add-to-dataset-change"
        phx-submit="add-to-dataset-submit"
      >
        <label class="cupel-field">
          <span>Dataset</span>
          <select id="add-to-dataset-select" name="add[dataset]">
            <option
              :for={dataset <- @form.datasets}
              value={dataset.id}
              selected={@form.choice == to_string(dataset.id)}
            >
              {dataset.name}
            </option>
            <option value={@new} selected={@form.choice == @new}>New dataset</option>
          </select>
        </label>
        <label :if={@form.choice == @new} class="cupel-field">
          <span>Name</span>
          <input
            id="add-to-dataset-name"
            type="text"
            name="add[name]"
            value={@form.name}
            maxlength="200"
            autocomplete="off"
            aria-invalid={if @form.error, do: "true"}
            aria-describedby={if @form.error, do: "add-to-dataset-name-error"}
          />
          <span :if={@form.error} id="add-to-dataset-name-error" class="cupel-field-error">
            {@form.error}
          </span>
        </label>
        <button id="add-to-dataset-submit" type="submit" class="cupel-button cupel-button-primary">
          Add
        </button>
      </form>
    </div>
    """
  end
end
