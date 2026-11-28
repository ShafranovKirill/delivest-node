defmodule DelivestNode.Config do
  def get(key, default \\ nil), do: Application.get_env(:delivest_node, key, default)
  def state_dir, do: get(:state_dir, "/var/lib/delivest-node")
  def version, do: Application.spec(:delivest_node, :vsn) |> to_string()
end
