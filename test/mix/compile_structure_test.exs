defmodule Mix.Tasks.Compile.StructureTest do
  use ExUnit.Case, async: false

  alias Mix.Tasks.Compile.Structure, as: Recorder

  @table Recorder

  setup do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:named_table, :public, :duplicate_bag])

    on_exit(fn -> if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table) end)
  end

  test "keeps a call, a struct expansion and a named alias, each with its file and line" do
    env = %{__ENV__ | module: App.Billing, file: "/app/lib/app/billing.ex", line: 1}

    Recorder.trace({:remote_function, [line: 7], App.Accounts, :get, 1}, env)
    Recorder.trace({:struct_expansion, [line: 9], App.Accounts.User, []}, env)
    Recorder.trace({:alias_reference, [line: 3], App.Repo}, env)

    assert Enum.sort(for {App.Billing, ref} <- :ets.tab2list(@table), do: ref) == [
             {App.Accounts, "/app/lib/app/billing.ex", 7, :call},
             {App.Accounts.User, "/app/lib/app/billing.ex", 9, :struct},
             {App.Repo, "/app/lib/app/billing.ex", 3, :alias}
           ]
  end

  test "leaves out a module's use of itself and code outside any module" do
    Recorder.trace({:remote_function, [line: 1], App.Billing, :x, 0}, %{
      __ENV__
      | module: App.Billing
    })

    Recorder.trace({:remote_function, [line: 1], App.Billing, :x, 0}, %{__ENV__ | module: nil})

    assert :ets.tab2list(@table) == []
  end

  test "code compiled when nothing is kept, as a running app reloading it, compiles all the same" do
    :ets.delete(@table)
    env = %{__ENV__ | module: App.Billing}
    assert Recorder.trace({:remote_function, [line: 7], App.Accounts, :get, 1}, env) == :ok
    assert Recorder.trace({:on_module, <<>>, :none}, env) == :ok
  end
end
