defmodule Hayata.Agent.StreamError do
  defexception [:reason]

  @impl true
  def message(%__MODULE__{reason: :inactivity_timeout}) do
    "Hayata agent stream timed out due to inactivity"
  end

  def message(%__MODULE__{reason: reason}) do
    "Hayata agent stream failed: #{inspect(reason)}"
  end
end
