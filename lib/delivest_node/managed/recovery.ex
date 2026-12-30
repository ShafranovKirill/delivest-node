defmodule DelivestNode.Managed.Recovery do
  @moduledoc "Decides whether managed installation can safely replay after interruption."

  def replay_decision("ready"), do: :complete

  def replay_decision(stage)
      when stage in ~w(starting initializing initialized routes_prepared cleaned),
      do: :unknown

  def replay_decision(stage) when stage in ~w(absent reserved package_verified started),
    do: :resume

  def replay_decision(_), do: :unknown
end
