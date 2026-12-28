defmodule PhoenixKitAutomation.Pr4ReviewTest do
  # What the review of PR #4 fixed.
  use PhoenixKitAutomation.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKitAutomation.{Crash, Engine}
  alias PhoenixKitAutomation.Schemas.{Run, Step}
  alias PhoenixKitAutomation.Test.Repo
  alias PhoenixKitAutomation.Web.Helpers

  @leak "sk-leak-77f"

  setup do
    on_exit(fn -> Application.delete_env(:phoenix_kit_automation, :refusal) end)
  end

  defp refused_with(reason) do
    Application.put_env(:phoenix_kit_automation, :refusal, reason)

    wf =
      workflow(
        graph([{"start", "automation.manual", %{}}, {"x", "test.refusing", %{}}], [
          {"start", "out", "x"}
        ])
      )

    capture_log(fn ->
      {:ok, run} = Engine.start_run(wf, %{})
      drain()
      send(self(), {:run, run.uuid})
    end)

    assert_received {:run, uuid}
    assert Repo.get!(Run, uuid).status == "failed"
    Repo.get_by!(Step, run_uuid: uuid, node_id: "x")
  end

  test "a reason the database cannot hold still fails the step" do
    for {reason, message} <- [
          {{:raised, "** (RuntimeError) a\0b"}, "** (RuntimeError) ab"},
          {{:raised, "** (RuntimeError) a" <> <<255>>}, "** (RuntimeError) a\uFFFD"},
          {{:http_error, "a\0b"}, "The call failed: ab"},
          {{:fatal, {:stopped, "a" <> <<255>>}}, "a\uFFFD"},
          {{:unknown_port, "a\0b"}, "The node answered on an output it does not have: ab"},
          {{:not_a_list, "a" <> <<255>>}, "Not a list: a\uFFFD"},
          {{:unknown_port, {:a, 1}}, Engine.unexplained()},
          {{:http_status, {:a, 1}}, Engine.unexplained()},
          {{:raised, {:a, 1}}, Engine.unexplained()}
        ] do
      step = refused_with(reason)
      assert step.status == "failed"
      assert step.error["message"] == message
    end
  end

  test "an exception's own text is made text before it is kept" do
    assert Crash.banner(%RuntimeError{message: <<255>>}) == "** (RuntimeError) \uFFFD"
  end

  test "a crash without words points to the log, where it is" do
    for reason <- [{:exit, 1}, {:throw, %{}}, {:raised, :x}] do
      assert Helpers.error_words(Engine.describe_error(reason)) == Engine.unexplained()
    end
  end

  test "an address cut off with its text does not reach the log" do
    for filler <- 455..495 do
      reason = String.duplicate("y", filler) <> " https://user:#{@leak}@h.test/"
      refute Engine.log_words(reason) =~ "sk-"
    end

    assert Engine.log_words("no answer from https://h.test") == "no answer from https://h.test"
  end

  test "a reason stays on one line of the log" do
    assert Engine.log_words("closed\r\n[error] forged") == "closed [error] forged"
  end
end
