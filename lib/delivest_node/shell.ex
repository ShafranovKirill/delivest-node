defmodule DelivestNode.Shell do
  def cmd(command, args, opts \\ []) do
    started = System.monotonic_time(:microsecond)
    {seconds, opts} = Keyword.pop(opts, :timeout_seconds, if(command == "df", do: 2, else: 300))

    result =
      case System.find_executable(command) do
        nil ->
          {"command unavailable", 127}

        path ->
          case System.find_executable("timeout") do
            nil ->
              {"timeout command unavailable", 127}

            timeout ->
              System.cmd(
                timeout,
                ["--signal=TERM", "--kill-after=5s", "#{seconds}s", path | args],
                Keyword.merge([stderr_to_stdout: true], opts)
              )
          end
      end

    DelivestNode.Shell.Stats.record(
      command,
      args,
      elem(result, 1),
      System.monotonic_time(:microsecond) - started
    )

    result
  end
end
