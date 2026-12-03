defmodule DelivestNode.MixProject do
  use Mix.Project

  def project do
    [
      app: :delivest_node,
      version: "0.4.1",
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: [{:slipstream, "~> 1.2"}, {:jason, "~> 1.4"}],
      releases: [delivest_node: [include_executables_for: [:unix]]]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :inets, :ssl],
      mod: {DelivestNode.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]
end
