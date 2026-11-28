defmodule DelivestNode.PublicSite do
  @moduledoc "Runtime canonical URL and origin changes on a managed installation."

  alias DelivestNode.Compose

  def current(instance) do
    with {:ok, output} <- Compose.rpc(instance, "Delivest.PublicSite.current_json()"),
         {:ok, %{"primary_url" => primary, "origins" => origins} = config} <- decode(output),
         true <- is_binary(primary) and is_list(origins) do
      {:ok, config}
    else
      _ -> {:error, %{"reason" => "runtime public-site configuration unavailable"}}
    end
  end

  def apply(instance, config) do
    encoded = Base.encode64(Jason.encode!(config))

    with {:ok, output} <-
           Compose.rpc(instance, "Delivest.PublicSite.apply_encoded(\"#{encoded}\")"),
         {:ok, %{"primary_url" => _, "origins" => _} = result} <- decode(output) do
      {:ok, result}
    else
      _ -> {:error, %{"reason" => "runtime public-site configuration update failed"}}
    end
  end

  defp decode(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.reverse()
    |> Enum.find_value({:error, :invalid_rpc_output}, fn line ->
      case Jason.decode(String.trim(line)) do
        {:ok, value} when is_map(value) -> {:ok, value}
        _ -> nil
      end
    end)
  end
end
