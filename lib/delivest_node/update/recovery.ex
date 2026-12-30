defmodule DelivestNode.Update.Recovery do
  @moduledoc "Classifies durable update stages before any replayed effect."

  def replay_decision("prepared"), do: :resume
  def replay_decision("switched"), do: :resume
  def replay_decision("migrated"), do: :resume

  def replay_decision("switching"),
    do:
      {:unknown,
       %{"reason" => "release files may have changed; inspect project", "stage" => "switching"}}

  def replay_decision("migrating"),
    do: {:unknown, %{"reason" => "migration outcome needs inspection", "stage" => "migrating"}}
end
