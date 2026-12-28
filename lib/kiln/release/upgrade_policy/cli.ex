defmodule Kiln.Release.UpgradePolicy.CLI do
  @moduledoc """
  The command line of `Kiln.Release.UpgradePolicy`: what `bin/upgrade-policy`
  runs. Internal; its JSON is the contract, Experimental until an updater
  ships (`docs/releasing.md`, "The policy command").

      bin/upgrade-policy decide < input.json
      bin/upgrade-policy reach < input.json

  One JSON object on standard input, exactly one JSON object and a line
  break on standard output, and nothing else there. Diagnostics go to
  standard error.

  | Exit | Meaning |
  | --- | --- |
  | `0` | `decide` answered `apply`, or `reach` answered |
  | `2` | The input could not be used: not JSON, not an object, an input `version` this release does not know, an unknown command, a missing or mistyped key, more than `max_input_bytes/0` of input or a list past `Kiln.Release.UpgradePolicy.limits/0`. The object has `error` and `detail` |
  | `3` | `decide` answered `refuse`, or `reach` could not identify the running image |
  | `4` | `decide` answered `wait` |
  | `70` | The command failed: it crashed (the object has `error` `crash`), the answer could not be written, or the script is not in a release. A caller treats it as a refusal |
  | any other | The VM or the shell failed. A caller treats it as a refusal |

  Exit 0 means `apply` only together with an object that parses and says so:
  a caller that reads exit 0 and no such object treats it as a refusal.

  The script starts it with the release's own `erl` and no Kiln runtime
  configuration, so nothing here may touch the application environment, the
  Repo or a file.

  The VM's own standard output is not clean: the socket NIF prints a
  warning there at boot on a host without libsctp. So the script points the
  VM's standard output at standard error and passes the caller's standard
  output as file descriptor 3, which is where `main/0` writes the answer.
  """

  alias Kiln.Release.UpgradePolicy

  @exit_ok 0
  @exit_usage 2
  @exit_refuse 3
  @exit_wait 4
  @exit_crash 70

  # Where the script puts the caller's standard output.
  @answer_fd 3

  # A real input is a few certificates and manifests: tens of kilobytes.
  @max_input_bytes 4 * 1024 * 1024
  @read_bytes 65_536

  # How long the answer may take to leave: the reader is a script that reads
  # at once, so this is only ever reached by one that does not read at all.
  @flush_tries 3000
  @flush_pause_ms 10

  @doc "The most bytes of standard input a command reads. More is exit 2."
  @spec max_input_bytes() :: pos_integer()
  def max_input_bytes, do: @max_input_bytes

  @doc """
  Runs one command on `input`, the text of standard input, and returns
  `{exit_code, output}`: the text for standard output. Pure, so a test calls
  it directly.
  """
  @spec run([String.t()], binary()) :: {non_neg_integer(), String.t()}
  def run([command], input)
      when command in ["decide", "reach"] and byte_size(input) > @max_input_bytes do
    usage("input_too_large", "standard input is larger than #{@max_input_bytes} bytes")
  end

  def run([command], input) when command in ["decide", "reach"] and is_binary(input) do
    case Jason.decode(input) do
      {:ok, decoded} -> answer(command, decoded)
      {:error, _error} -> usage("invalid_json", "standard input is not one JSON value")
    end
  end

  def run(_args, _input), do: usage("unknown_command", "usage: upgrade-policy decide|reach")

  defp answer("decide", input) do
    case UpgradePolicy.decide(input) do
      {:ok, %{"decision" => "apply"} = output} -> {@exit_ok, encode(output)}
      {:ok, %{"decision" => "wait"} = output} -> {@exit_wait, encode(output)}
      {:ok, output} -> {@exit_refuse, encode(output)}
      {:error, error} -> usage(error)
    end
  end

  defp answer("reach", input) do
    case UpgradePolicy.reach(input) do
      {:ok, %{"reason" => nil} = output} -> {@exit_ok, encode(output)}
      {:ok, output} -> {@exit_refuse, encode(output)}
      {:error, error} -> usage(error)
    end
  end

  defp usage({code, detail}), do: usage(Atom.to_string(code), detail)

  defp usage(code, detail) do
    {@exit_usage,
     encode(%{
       "version" => UpgradePolicy.version(),
       "policy_level" => UpgradePolicy.policy_level(),
       "error" => code,
       "detail" => detail
     })}
  end

  defp encode(output), do: Jason.encode!(output) <> "\n"

  @doc """
  The entry point `bin/upgrade-policy` evaluates: the command from the
  arguments after `-extra`, standard input, the answer on file descriptor 3
  (the caller's standard output; see the moduledoc), and the VM halted with
  the exit code.

  A crash is caught at the process boundary (`attempt/1`), so that it
  becomes an exit code a script can tell from an answer and a line on
  standard error, never a half-written object on standard output. An answer
  that cannot be written is the same exit code: never exit 0 with nothing on
  standard output.
  """
  @spec main() :: no_return()
  def main do
    args = Enum.map(:init.get_plain_arguments(), &List.to_string/1)
    {code, output} = attempt(fn -> run(args, read_input()) end)

    if write(output) do
      # Halting flushes what is left before the VM exits.
      System.halt(code)
    else
      IO.binwrite(:stderr, "upgrade-policy: the answer could not be written\n")
      System.halt(@exit_crash)
    end
  end

  @doc false
  # What `main/0` wraps a command in: `fun`'s `{exit_code, output}`, or the
  # crash code and its object when `fun` raises, exits or throws. Public for
  # the test: nothing a command reads can make `run/2` crash.
  @spec attempt((-> {non_neg_integer(), String.t()})) :: {non_neg_integer(), String.t()}
  def attempt(fun) when is_function(fun, 0) do
    fun.()
  rescue
    error -> crash(Exception.format(:error, error, __STACKTRACE__))
  catch
    kind, reason -> crash(Exception.format(kind, reason, __STACKTRACE__))
  end

  # Reads no further than one chunk past the limit: `run/2` refuses the rest.
  defp read_input(read \\ []) do
    if IO.iodata_length(read) > @max_input_bytes do
      IO.iodata_to_binary(read)
    else
      case IO.binread(:stdio, @read_bytes) do
        data when is_binary(data) -> read_input([read, data])
        _eof_or_error -> IO.iodata_to_binary(read)
      end
    end
  end

  # Whether the answer left. A descriptor that is closed, or whose reader is
  # gone, closes the port, and that is the only way a failed write shows.
  defp write(output) do
    answer = :erlang.open_port({:fd, @answer_fd, @answer_fd}, [:out, :binary])
    true = :erlang.port_command(answer, output)
    flushed?(answer, @flush_tries)
  rescue
    ArgumentError -> false
  end

  defp flushed?(port, tries) do
    case :erlang.port_info(port, :queue_size) do
      {:queue_size, 0} ->
        true

      {:queue_size, _waiting} when tries > 0 ->
        Process.sleep(@flush_pause_ms)
        flushed?(port, tries - 1)

      _closed_or_stuck ->
        false
    end
  end

  defp crash(message) do
    IO.binwrite(:stderr, ["upgrade-policy crashed: ", message, "\n"])

    {@exit_crash,
     encode(%{
       "version" => UpgradePolicy.version(),
       "policy_level" => UpgradePolicy.policy_level(),
       "error" => "crash",
       "detail" => "the policy command crashed; see standard error"
     })}
  end
end
