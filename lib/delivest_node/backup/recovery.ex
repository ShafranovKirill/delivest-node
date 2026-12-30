defmodule DelivestNode.Backup.Recovery do
  @moduledoc "Read-only decision for a snapshot replay. Host recovery runs separately."

  alias DelivestNode.Compose

  def reconcile(_instance, id, %{"stage" => "uploaded", "metadata" => metadata}) do
    {:complete, Map.merge(metadata, %{"backup_id" => id, "status" => "uploaded"})}
  end

  def reconcile(instance, _id, %{"stage" => stage, "before_state" => "running"})
      when stage in ~w(stop_pending stopped) do
    case Compose.status(instance) do
      {:ok, %{"status" => "running"}} -> :resume
      _ -> {:error, "interrupted snapshot requires project state inspection"}
    end
  end

  def reconcile(_instance, _id, _checkpoint), do: :resume
end
