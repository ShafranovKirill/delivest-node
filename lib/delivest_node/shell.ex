defmodule DelivestNode.Shell do
  def cmd(command, args, opts \\ []) do
    {seconds, opts} = Keyword.pop(opts, :timeout_seconds, if(command == "df", do: 2, else: 300))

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
  end
end
